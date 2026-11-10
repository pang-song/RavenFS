/* ═══════════════════════════════════════════════════════════════════
 * rfs_fsck.cpp — RavenFS v2.0 离线泄漏回收器（fsck 的「修复」半边）
 *
 * 与 audit 的分工（audit 顶替 fsck 的「判定」生态位）：
 *   · audit  = 只读裁判：DFS 重画影子图 → XOR 位图 → 判「没有被保护 / 疑似泄露」；
 *   · rfs_fsck = 修复执行：复用同一份 DFS 结论（audit_dfs_root 的回收靶子出参），
 *     把「位图亮 ∧ 不可达」的块真正在块位图里置空闲，并把「已分配 ∧ 不可达」
 *     的孤儿 inode 槽归还 inode 数据面 fr。
 *
 * 流水（两阶段挂载 = 判定零写盘）：
 *   ① 判定（**只读挂载**）：审计 → 列出泄露块区间（升序合并）+ 孤儿 inode；
 *   ② 结构面守门：DFS 漫游有盲区时会把活块误判为泄露，故**只有**结构面全净
 *      （btree / inode / namedata / inodeplane / xattr / multi_ref / multi_claim
 *      / unprotected 全 0）才允许回收；否则拒绝（--force 才越门）。
 *      拒绝与 dry-run 都在只读会话内返回 → 盘面一个字节都不动。
 *   ③ 回收（**rw 挂载**）：block_free(区间) + inode_free(槽) → all_sycn 落盘；
 *   ④ 复验（同一 rw 会话）：再跑一遍审计，要求 leaked=0 且 unprotected=0
 *      （--no-verify 可关）。
 *
 * 语义：泄露块 = 崩溃窗口遗留（位图先亮 → 数据落盘 → inode 翻转，翻转前
 *   崩溃 = 孤儿块，disk_layout_v2.0 §9 明确「崩溃窗口 = 孤儿块，fsck 回收」）；
 *   没有任何元数据引用它们，置空闲是安全的。**不搬迁、不改任何存活结构**
 *   （与 rfs_compact 职责正交）。
 *
 * 用法：
 *   rfs_fsck <device|image>                    # dry-run（只读挂载，只报告）
 *   rfs_fsck <device|image> --apply            # 回收 + 落盘 + 复验
 *   rfs_fsck <device|image> --apply --no-verify        # 不复验
 *   rfs_fsck <device|image> --apply --no-inodes        # 只回收块，不动孤儿 inode
 *   rfs_fsck <device|image> --apply --force            # 结构面有坏也回收（危险）
 *   rfs_fsck <device|image> --verbose                  # 逐 inode 打 WALK（日志巨大）
 *
 * ⚠️ 安全：--apply 就地改写盘面。务必先 umount（内核不可见）；ctor 内有
 *    device_is_kernel_mounted 防呆（已挂载 → RC_ERR_BUSY 拒挂）。
 * ═══════════════════════════════════════════════════════════════════ */
#define private public
#include "ravenfs/ravenfs_juvenile.hpp"
#undef private
#include "ravenfs/mdata_piece_caches.hpp"   /* mdata_piece_session 完整类型 */
#include "ravenfs/inode_cache_radix.hpp"    /* InodeSession */
#include "ravenfs/fs_allocator.hpp"         /* fs_allocator_t（block_free / free_total） */
#include "ravenfs/ravenfs_audit.hpp"        /* audit_walk_report_t */

#include <cstdio>
#include <cstring>
#include <cstdint>
#include <cstdlib>
#include <utility>
#include <vector>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <linux/fs.h>

static const char *rc_name(result_code_t rc) {
    switch (rc) {
    case RC_OK:               return "RC_OK";
    case RC_ERR_NO_BLOCK:     return "RC_ERR_NO_BLOCK";
    case RC_ERR_STATE:        return "RC_ERR_STATE";
    case RC_ERR_IO:           return "RC_ERR_IO";
    case RC_ERR_NOT_FOUND:    return "RC_ERR_NOT_FOUND";
    case RC_ERR_BITMAP_SELF:  return "RC_ERR_BITMAP_SELF";
    case RC_ERR_VERSION:      return "RC_ERR_VERSION";
    case RC_ERR_BUSY:         return "RC_ERR_BUSY";
    default:                  return "RC_???";
    }
}

/* 与 rfs_compact 同挂载姿态：mmap 后端 + 缓存（audit 前提 = is_device_direct=false）；
 * DEFRAG = block 单分片 + longest-first——只在 all_sycn 重写 fr 快照时取块。 */
static linux_userspace_mount_t make_mount(const char *path, bool readonly) {
    linux_userspace_mount_t m{};
    m.dev.fd = ::open(path, readonly ? O_RDONLY : O_RDWR);
    int lba = 4096;
    if (m.dev.fd >= 0 && ::ioctl(m.dev.fd, BLKSSZGET, &lba) != 0) lba = 4096;
    if (lba <= 0) lba = 4096;
    m.dev.lba_size_log2 = (uint8_t)__builtin_ctz((unsigned)lba);
    m.dev.type = DEV_NVME;
    m.dev.is_device_direct = false;
    m.param.if_will_use_inode_cache = true;
    m.param.if_will_use_mdata_piece_cache = true;
    m.param.is_readonly = readonly;
    m.param.slices_mode = SLICES_MODE_DEFRAG;
    m.logical_processor_count = 1;
    return m;
}

/* 结构面守门：泄露判定建立在「DFS 漫游把所有存活引用都认领了」之上。
 * 任何结构面违例都意味着漫游可能有盲区 → 误回收会摧毁活数据，故默认拒绝。 */
struct gate_t { bool ok; char why[256]; };

static gate_t structural_gate(const audit_walk_report_t &r) {
    gate_t g{true, {0}};
    struct { uint64_t v; const char *name; } checks[] = {
        { r.btree_bad,       "btree_bad"       },
        { r.inode_bad,       "inode_bad"       },
        { r.namedata_bad,    "namedata_bad"    },
        { r.inodeplane_bad,  "inodeplane_bad"  },
        { r.xattr_bad,       "xattr_bad"       },
        { r.multi_ref_ino,   "multi_ref_ino"   },
        { r.multi_claim_blk, "multi_claim_blk" },
        { r.unprotected_blk, "unprotected_blk" },
        { r.unprotected_ino, "unprotected_ino" },
    };
    for (const auto &c : checks) {
        if (c.v == 0) continue;
        g.ok = false;
        size_t n = strlen(g.why);
        snprintf(g.why + n, sizeof(g.why) - n, "%s%s=%llu",
                 n ? " " : "", c.name, (unsigned long long)c.v);
    }
    return g;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr,
                "usage: %s <device|image> [--apply] [--no-verify] [--no-inodes] [--force] [--verbose]\n"
                "  (默认 dry-run：只读挂载，只报告泄露块区间 / 孤儿 inode)\n"
                "  流水：①只读审计 → ②结构面守门 → ③回收（--apply）→ ④复验\n", argv[0]);
        return 2;
    }
    bool apply = false, verify = true, do_inodes = true, force = false, verbose = false;
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "--apply")) apply = true;
        else if (!strcmp(argv[i], "--no-verify")) verify = false;
        else if (!strcmp(argv[i], "--no-inodes")) do_inodes = false;
        else if (!strcmp(argv[i], "--force")) force = true;
        else if (!strcmp(argv[i], "--verbose")) verbose = true;
        else { fprintf(stderr, "unknown arg: %s\n", argv[i]); return 2; }
    }

    printf("════════════════════════════════════════════════════════\n");
    printf(" RavenFS v2.0 离线泄漏回收器  ——  %s\n", apply ? "【APPLY 写盘】" : "【DRY-RUN 只读】");
    printf(" device: %s\n", argv[1]);
    printf(" 流水  : ①只读审计 → ②守门 → ③%s回收 → ④%s\n",
           apply ? "" : "（dry-run 不执行）",
           (apply && verify) ? "复验" : "-");
    printf("════════════════════════════════════════════════════════\n");

    std::vector<std::pair<uint64_t, uint64_t>> runs;   /* 回收靶子（判定阶段产出） */
    std::vector<uint64_t> inodes;
    uint64_t leak_blocks = 0;

    /* ══ 判定阶段：**只读挂载**——拒绝 / dry-run 均在此返回，盘面零写 ══ */
    {
        uint64_t rc = 0;
        linux_userspace_mount_t mnt = make_mount(argv[1], true);
        if (mnt.dev.fd < 0) { perror(argv[1]); return 1; }
        RavenFS_juvenile fs(mnt, &rc);
        if (!fs.is_mounted()) { fprintf(stderr, "mount failed rc=%s\n", rc_name(rc)); return 1; }
        printf(" mount OK（只读判定）. root_inode=%llu  inode_count=%llu  total_blocks=%llu\n",
               (unsigned long long)fs.root_inum, (unsigned long long)fs.inode_count,
               (unsigned long long)fs.total_blocks);
        if (!fs.allocator) { fprintf(stderr, "no allocator\n"); return 1; }

        /* ── ① 审计（拿回收靶子）── */
        audit_walk_report_t rep{};
        if (fs.audit_dfs_root(&rep, stdout, verbose) != RC_OK) {
            fprintf(stderr, "audit walk failed（mmap 后端不可用？）\n");
            return 1;
        }
        for (const auto &r : rep.leaked_blk_runs) leak_blocks += r.second;

        printf("\n── ① 审计结论 ──\n");
        printf(" 结构面：btree=%llu inode=%llu namedata=%llu inodeplane=%llu xattr=%llu "
               "multi_ref=%llu multi_claim=%llu link=%llu dotdot=%llu\n",
               (unsigned long long)rep.btree_bad, (unsigned long long)rep.inode_bad,
               (unsigned long long)rep.namedata_bad, (unsigned long long)rep.inodeplane_bad,
               (unsigned long long)rep.xattr_bad, (unsigned long long)rep.multi_ref_ino,
               (unsigned long long)rep.multi_claim_blk, (unsigned long long)rep.link_mismatch,
               (unsigned long long)rep.dotdot_mismatch);
        printf(" 收口：没有被保护 blk=%llu ino=%llu | 疑似泄露 blk=%llu ino=%llu\n",
               (unsigned long long)rep.unprotected_blk, (unsigned long long)rep.unprotected_ino,
               (unsigned long long)rep.leaked_blk, (unsigned long long)rep.leaked_ino);
        printf(" 泄露块区间 %zu 段，合计 %llu 块", rep.leaked_blk_runs.size(),
               (unsigned long long)leak_blocks);
        if (leak_blocks) printf("（%llu 字节）", (unsigned long long)leak_blocks * 4096);
        printf("\n");
        {
            size_t shown = 0;
            for (const auto &r : rep.leaked_blk_runs) {
                if (shown++ >= 64) {
                    printf("   ... 其余 %zu 段省略（共 %zu 段）\n",
                           rep.leaked_blk_runs.size() - 64, rep.leaked_blk_runs.size());
                    break;
                }
                printf("   [%llu, +%llu)\n",
                       (unsigned long long)r.first, (unsigned long long)r.second);
            }
        }
        if (rep.leaked_ino) {
            printf(" 孤儿 inode %llu 个：", (unsigned long long)rep.leaked_ino);
            size_t shown = 0;
            for (uint64_t ino : rep.leaked_inodes) {
                if (shown++ >= 64) { printf(" ..."); break; }
                printf(" %llu", (unsigned long long)ino);
            }
            printf("\n");
        }

        if (leak_blocks == 0 && rep.leaked_ino == 0) {
            printf("\n ✅ 无泄露：位图与可达集完全一致，无需修复。\n");
            return 0;
        }

        /* ── ② 结构面守门 ── */
        gate_t g = structural_gate(rep);
        printf("\n── ② 结构面守门 ──\n");
        if (!g.ok) {
            printf(" ❌ 结构面不净：%s\n", g.why);
            printf("    泄露判定依赖「DFS 已认领全部存活引用」；此时回收可能把活块判成泄露。\n");
            if (!force) {
                printf("    拒绝回收（只读判定会话直接退出，盘面零写）。\n");
                printf("    先跑 audit 修结构，或确认无误后加 --force 越门。\n");
                return 2;
            }
            printf("    --force：越门继续（后果自负）。\n");
        } else {
            printf(" ✅ 结构面全净（DFS 漫游可信），泄露即真孤儿。\n");
        }
        if (rep.link_mismatch || rep.dotdot_mismatch)
            printf(" ⚠ link/dotdot 偏差（不影响可达性，不阻挡块回收）：link=%llu dotdot=%llu\n",
                   (unsigned long long)rep.link_mismatch, (unsigned long long)rep.dotdot_mismatch);

        if (!apply) {
            printf("\n [dry-run] 将回收：%llu 块（%zu 段）", (unsigned long long)leak_blocks,
                   rep.leaked_blk_runs.size());
            if (do_inodes) printf(" + 孤儿 inode %llu 个", (unsigned long long)rep.leaked_ino);
            printf("。未写盘，确认无误后加 --apply。\n");
            return 0;
        }

        /* 靶子交给执行阶段（判定会话只读，盘面未动，靶子仍有效） */
        runs = std::move(rep.leaked_blk_runs);
        inodes = std::move(rep.leaked_inodes);
    }

    /* ══ 执行阶段：rw 挂载 ══ */
    uint64_t rc = 0;
    linux_userspace_mount_t mnt = make_mount(argv[1], false);
    if (mnt.dev.fd < 0) { perror(argv[1]); return 1; }
    RavenFS_juvenile fs(mnt, &rc);
    if (!fs.is_mounted()) { fprintf(stderr, "rw mount failed rc=%s\n", rc_name(rc)); return 1; }
    if (!fs.allocator) { fprintf(stderr, "no allocator\n"); return 1; }

    const uint64_t free_before = fs.allocator->block_free_total();
    const uint64_t inofree_before = fs.allocator->inode_free_total();

    /* ── ③ 回收 ── */
    printf("\n── ③ 回收（rw）──\n");
    uint64_t freed_blk = 0, fail_run = 0;
    for (const auto &r : runs) {
        result_code_t rcf = fs.allocator->block_free(r.first, r.second);
        if (rcf != RC_OK) {
            fail_run++;
            fprintf(stderr, "  [fail] 块区间 [%llu, +%llu) rc=%s\n",
                    (unsigned long long)r.first, (unsigned long long)r.second, rc_name(rcf));
        } else {
            freed_blk += r.second;
        }
    }
    uint64_t freed_ino = 0;
    if (do_inodes) {
        for (uint64_t ino : inodes) { fs.inode_free(ino); freed_ino++; }
    }
    printf(" 块：释放 %llu / %llu（失败段 %llu）；inode：释放 %llu / %llu\n",
           (unsigned long long)freed_blk, (unsigned long long)leak_blocks,
           (unsigned long long)fail_run, (unsigned long long)freed_ino,
           (unsigned long long)(do_inodes ? inodes.size() : 0));

    /* 落盘：inode 数据面快照 + fr + SB + 位图（全从内存态重建）。
     * 与 dtor 的 all_sycn 同一条路径；此处显式调用是为了「先落盘、后复验」。 */
    result_code_t rcs = fs.all_sycn(fs.allocator);
    if (rcs != RC_OK) {
        fprintf(stderr, " all_syn 落盘失败 rc=%s —— 改动未持久化，重挂后旧态（安全）\n",
                rc_name(rcs));
        return 1;
    }
    const uint64_t free_after = fs.allocator->block_free_total();
    const uint64_t inofree_after = fs.allocator->inode_free_total();
    printf(" 落盘 OK。位图空闲块 %llu → %llu（%+lld）；inode 空闲 %llu → %llu（%+lld）\n",
           (unsigned long long)free_before, (unsigned long long)free_after,
           (long long)(free_after - free_before),
           (unsigned long long)inofree_before, (unsigned long long)inofree_after,
           (long long)(inofree_after - inofree_before));

    if (fail_run) return 1;

    /* ── ④ 复验（重画影子图，比对新位图）── */
    if (!verify) return 0;
    printf("\n── ④ 复验 ──\n");
    audit_walk_report_t rep2{};
    if (fs.audit_dfs_root(&rep2, stdout, verbose) != RC_OK) {
        fprintf(stderr, " 复验 audit 失败\n");
        return 1;
    }
    printf(" 复验：没有被保护 blk=%llu ino=%llu | 疑似泄露 blk=%llu ino=%llu | bad_total=%llu\n",
           (unsigned long long)rep2.unprotected_blk, (unsigned long long)rep2.unprotected_ino,
           (unsigned long long)rep2.leaked_blk, (unsigned long long)rep2.leaked_ino,
           (unsigned long long)rep2.total_bad());
    if (rep2.total_bad() != 0) {
        printf(" ❌ 复验未净（bad_total=%llu）——请立刻用独立 audit 复核\n",
               (unsigned long long)rep2.total_bad());
        return 1;
    }
    printf(" ✅ 复验通过：泄露 0 / 没有被保护 0 / 结构面 0。\n");
    return 0;
}
