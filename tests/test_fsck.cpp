/* ═══════════════════════════════════════════════════════════════════════════
 * test_fsck.cpp — 泄露回收靶场（配合 tools/rfs_fsck 的镜像级 E2E）
 *
 * 三种模式：
 *   create  ：在镜像上造**真实泄露**——① block_alloc_hard 占块但不被任何 inode
 *             引用（模拟「位图先亮 → inode 翻转前崩溃」的孤儿块）；② inode 数据面
 *             分配一个槽但不建 inode（孤儿 inode）；同时写一个 128KB 真实文件作
 *             「活数据必须原样存活」的对照。随后同会话审计，断言泄露被看见。
 *   create-bad：在 create 基础上再**故意制造 unprotected**（把 keepfile 仍在
 *             引用的数据块从位图里放掉）——验证工具的结构面守门会拒绝回收。
 *   verify  ：工具回收后重挂——真实文件内容逐字节一致；审计 leaked=0 /
 *             unprotected=0 / total_bad=0。
 *   （无模式）：与旧测试无关，本文件只在 create/create-bad/verify 下工作。
 *
 * 用法：ravenfs_juv_fsck <image> create|create-bad|verify
 * 前置：mkfs.ravenfs --v2.0 -f <image>
 * ═══════════════════════════════════════════════════════════════════════════ */
#define private public
#include "../include/ravenfs/ravenfs_juvenile.hpp"
#undef private
#include "inode_compat.hpp"
#include "../include/ravenfs/mdata_piece_caches.hpp"
#include "../include/ravenfs/fs_allocator.hpp"
#include "../include/ravenfs/ravenfs_audit.hpp"

#include <cstdio>
#include <cstring>
#include <cstdint>
#include <vector>

#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <linux/fs.h>

static uint64_t g_pass = 0, g_fail = 0;
#define CHECK(cond, fmt, ...)                                                \
    do {                                                                     \
        if (cond) { g_pass++; }                                              \
        else { g_fail++; printf("  [FAIL] " fmt "\n", ##__VA_ARGS__); }      \
    } while (0)

static linux_userspace_mount_t make_mount(const char *path) {
    linux_userspace_mount_t mnt{};
    mnt.dev.fd = ::open(path, O_RDWR);
    int lba = 4096;
    if (::ioctl(mnt.dev.fd, BLKSSZGET, &lba) != 0 || lba <= 0) lba = 4096;
    mnt.dev.lba_size_log2 = (uint8_t)__builtin_ctz((unsigned)lba);
    mnt.dev.type = DEV_NVME;
    mnt.dev.is_device_direct = false;
    mnt.param.if_will_use_inode_cache = true;
    mnt.param.if_will_use_mdata_piece_cache = true;
    mnt.param.slices_mode = SLICES_MODE_DEFRAG;
    mnt.logical_processor_count = 1;
    return mnt;
}

static const char *KEEP_NAME = "keepfile";
static const uint64_t KEEP_BLKS = 32;          /* 128 KiB */
static const uint64_t LEAK_BLK_A = 2;          /* 连续 2 块一段 */
static const uint64_t LEAK_BLK_B = 1;          /* 另 1 块（可能相邻合并） */
static const uint64_t LEAK_BLKS = LEAK_BLK_A + LEAK_BLK_B;

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: %s <image> create|create-bad|verify\n", argv[0]);
        return 2;
    }
    const bool do_create = !strcmp(argv[2], "create");
    const bool do_create_bad = !strcmp(argv[2], "create-bad");
    const bool do_verify = !strcmp(argv[2], "verify");
    if (!do_create && !do_create_bad && !do_verify) {
        fprintf(stderr, "unknown mode %s\n", argv[2]); return 2;
    }

    /* 对照数据模式（跨会话比对） */
    std::vector<uint8_t> pat(KEEP_BLKS * 4096);
    for (size_t b = 0; b < KEEP_BLKS; b++)
        memset(pat.data() + b * 4096, (int)((b * 13 + 7) & 0xFF), 4096);

    uint64_t rc = 0;
    linux_userspace_mount_t mnt = make_mount(argv[1]);
    if (mnt.dev.fd < 0) { perror(argv[1]); return 2; }
    RavenFS_juvenile fs(mnt, &rc);
    if (!fs.is_mounted()) { fprintf(stderr, "mount failed rc=%llu\n", (unsigned long long)rc); return 2; }
    if (!fs.allocator) { fprintf(stderr, "no allocator\n"); return 2; }

    if (do_create || do_create_bad) {
        /* ── 活数据：128 KiB 真实文件 ── */
        CHECK(fs.root_dir_insert_dentry(KEEP_NAME, INODE_TYPE_REGULAR) == RC_OK, "create keepfile");
        uint64_t iF = 0;
        CHECK(fs.dir_lookup(fs.root_inum, KEEP_NAME, &iF) == RC_OK, "lookup keepfile");
        CHECK(fs.direct_file_pwrite(iF, 0, pat.size(), pat.data()) == RC_OK, "write 128KiB");

        /* ── 孤儿块：占块但不建任何引用（崩溃窗口遗留形态）── */
        const uint64_t a = fs.allocator->block_alloc_hard(LEAK_BLK_A, 0);
        const uint64_t b = fs.allocator->block_alloc_hard(LEAK_BLK_B, 0);
        CHECK(a != PTR_INVALID && b != PTR_INVALID, "leak blocks allocated (%llu, %llu)",
              (unsigned long long)a, (unsigned long long)b);

        /* ── 孤儿 inode：分配槽但不建 inode ── */
        uint64_t orphan = PTR_INVALID;
        CHECK(fs.allocator->inode_plane().alloc(orphan) == RC_OK, "orphan inode slot");

        if (do_create_bad) {
            /* ── 故意制造 unprotected：把 keepfile 仍在引用的数据块放回空闲 ──
             * （模拟「位图丢了一位」的活块失保护）→ 结构面守门必须拒绝回收。
             * 注意顺序：先取完孤儿块，再放活块，否则孤儿块会把活块吃掉。 */
            uint64_t data_root = PTR_INVALID;
            {
                InodeSession s(fs.inode_io, iF);
                CHECK((bool)s.inode, "read keepfile inode");
                if (s.inode) data_root = s.inode->data_root;
            }
            CHECK(data_root != PTR_INVALID, "keepfile data_root=%llu",
                  (unsigned long long)data_root);
            result_code_t rcf = fs.allocator->block_free(data_root, 1);
            CHECK(rcf == RC_OK, "free live block %llu", (unsigned long long)data_root);
        }

        juv_flush(fs);

        /* 同会话审计：块侧用分配器活值，故刚造的泄露应立刻可见 */
        audit_walk_report_t rep{};
        CHECK(fs.audit_dfs_root(&rep, nullptr, false) == RC_OK, "audit in create session");
        CHECK(rep.leaked_blk == LEAK_BLKS, "audit sees %llu leaked blocks (got %llu)",
              (unsigned long long)LEAK_BLKS, (unsigned long long)rep.leaked_blk);
        CHECK(rep.leaked_ino == 1, "audit sees 1 orphan inode (got %llu)",
              (unsigned long long)rep.leaked_ino);
        if (do_create_bad) {
            CHECK(rep.unprotected_blk == 1, "audit sees 1 unprotected block (got %llu)",
                  (unsigned long long)rep.unprotected_blk);
        } else {
            CHECK(rep.unprotected_blk == 0 && rep.unprotected_ino == 0,
                  "no unprotected (blk=%llu ino=%llu)",
                  (unsigned long long)rep.unprotected_blk,
                  (unsigned long long)rep.unprotected_ino);
        }
        CHECK(rep.btree_bad == 0 && rep.inode_bad == 0 && rep.namedata_bad == 0 &&
              rep.inodeplane_bad == 0 && rep.xattr_bad == 0,
              "structural clean in create session");

        printf("%s: keepfile ino=%llu, leaked blocks=[%llu,+%llu) [%llu,+%llu), "
               "orphan ino=%llu, unprotected=%llu\n",
               do_create_bad ? "create-bad" : "create",
               (unsigned long long)iF, (unsigned long long)a, (unsigned long long)LEAK_BLK_A,
               (unsigned long long)b, (unsigned long long)LEAK_BLK_B,
               (unsigned long long)orphan, (unsigned long long)rep.unprotected_blk);
        /* dtor → all_sycn：孤儿块进盘面位图（亮但不可达），孤儿 inode 不进 fr */
    } else {
        /* ── 工具回收后复验 ── */
        uint64_t iF = 0;
        CHECK(fs.dir_lookup(fs.root_inum, KEEP_NAME, &iF) == RC_OK, "re-lookup keepfile");
        std::vector<uint8_t> got(KEEP_BLKS * 4096, 0);
        uint64_t got_n = 0;
        CHECK(fs.direct_file_pread(iF, 0, got.size(), got.data(), &got_n) == RC_OK, "pread");
        CHECK(got_n == got.size(), "pread full %zu (got %llu)", got.size(),
              (unsigned long long)got_n);
        CHECK(got == pat, "keepfile content byte-identical after leak reclaim");

        audit_walk_report_t rep{};
        CHECK(fs.audit_dfs_root(&rep, nullptr, false) == RC_OK, "audit after reclaim");
        CHECK(rep.leaked_blk == 0, "leaked blocks 0 (got %llu)", (unsigned long long)rep.leaked_blk);
        CHECK(rep.leaked_ino == 0, "leaked inodes 0 (got %llu)", (unsigned long long)rep.leaked_ino);
        CHECK(rep.unprotected_blk == 0 && rep.unprotected_ino == 0,
              "unprotected 0 (blk=%llu ino=%llu)",
              (unsigned long long)rep.unprotected_blk,
              (unsigned long long)rep.unprotected_ino);
        CHECK(rep.total_bad() == 0, "audit total_bad 0 (got %llu)",
              (unsigned long long)rep.total_bad());
    }

    printf("\n==== test_fsck(%s): PASS %llu, FAIL %llu ====\n", argv[2],
           (unsigned long long)g_pass, (unsigned long long)g_fail);
    return g_fail ? 1 : 0;
}
