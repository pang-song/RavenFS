/* ═══════════════════════════════════════════════════════════════════════════
 * test_idp_wring.cpp — inode 数据面拧水（尾收缩）镜像集成（v2.0，2026-11-10）
 *
 * 靶场：mkfs --v2.0 镜像——初始 32 片 direct 面 / 1024 inodes，仅 root 占用
 * ⇒ 尾部 31 片全是水（fr=[1,1024) 触逻辑末端）。覆盖：
 *   1. dry_run 只报不改；apply 拧出 31 片 = 62 块（block_free 对账）
 *   2. 内部空闲保留 + 尾巴落在末片内 → 收不动（no-op，洞不丢）
 *   3. 幂等：再拧 = 0
 *   4. 析构 all_sycn 落盘 → 重挂：pieces / fr / 位图块数持久化
 *   5. 拧出的块被文件数据复用 → 内容跨重挂一致（防缓存陈旧写回）
 *   6. 重挂后 grow 回补可用；god audit bad=0
 *
 * 用法：ravenfs_juv_idp_wring <image>
 * ═══════════════════════════════════════════════════════════════════════════ */
#define private public
#include "../include/ravenfs/ravenfs_juvenile.hpp"
#undef private
#include "inode_compat.hpp"
#include "../include/ravenfs/mdata_piece_caches.hpp"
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

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s <image>\n", argv[0]); return 2; }

    uint64_t b_after_wring = 0;      /* 会话1 拧完的位图空闲块 */
    uint64_t b_session1_end = 0;     /* 会话1 文件写完后的位图空闲块（会话2 对账） */
    uint64_t free_session2 = 0;
    std::vector<uint8_t> pat(32 * 4096);            /* 文件内容模式（跨会话比对） */
    for (size_t b = 0; b < 32; b++)
        memset(pat.data() + b * 4096, (int)((b * 7 + 3) & 0xFF), 4096);

    /* ── 会话 1：dry → apply → 内部空闲/末片 no-op → 幂等 → 落盘 ── */
    {
        uint64_t rc = 0;
        linux_userspace_mount_t mnt = make_mount(argv[1]);
        if (mnt.dev.fd < 0) { perror(argv[1]); return 2; }
        RavenFS_juvenile fs(mnt, &rc);
        if (!fs.is_mounted()) { fprintf(stderr, "mount1 failed rc=%llu\n", (unsigned long long)rc); return 2; }
        inode_data_plane_t &pl = fs.allocator->inode_plane();
        const uint64_t b0 = fs.allocator->block_free_total();

        CHECK(pl.pieces() == 32, "mkfs plane 32 pieces (got %llu)", (unsigned long long)pl.pieces());
        CHECK(pl.free_total() == 1023, "mkfs fr=1023 (got %llu)", (unsigned long long)pl.free_total());

        /* 1. dry 只报不改 */
        uint64_t rel = 99;
        CHECK(fs.inode_plane_wring_tail(&rel, true) == RC_OK && rel == 31,
              "dry released=31 (got %llu)", (unsigned long long)rel);
        CHECK(pl.pieces() == 32 && pl.free_total() == 1023, "dry untouched");
        CHECK(fs.allocator->block_free_total() == b0, "dry blocks untouched");

        /* 2. apply：31 片 = 62 块 */
        CHECK(fs.inode_plane_wring_tail(&rel, false) == RC_OK && rel == 31,
              "wring released=31 (got %llu)", (unsigned long long)rel);
        CHECK(pl.pieces() == 1, "pieces 32->1 (got %llu)", (unsigned long long)pl.pieces());
        CHECK(pl.free_total() == 31, "free=31 (got %llu)", (unsigned long long)pl.free_total());
        b_after_wring = fs.allocator->block_free_total();
        CHECK(b_after_wring == b0 + 62, "62 blocks back (%llu -> %llu)",
              (unsigned long long)b0, (unsigned long long)b_after_wring);

        /* 3. 内部空闲 + 尾在末片内 → 收不动 */
        uint64_t m = 0;
        CHECK(pl.alloc(m) == RC_OK && m == 1, "alloc 1");
        CHECK(pl.alloc(m) == RC_OK && m == 2, "alloc 2");
        CHECK(pl.alloc(m) == RC_OK && m == 3, "alloc 3");
        pl.free_inode(2);                            /* 中间洞 */
        rel = 99;
        CHECK(fs.inode_plane_wring_tail(&rel, false) == RC_OK && rel == 0,
              "internal/tail-in-last-piece no-op (got %llu)", (unsigned long long)rel);
        CHECK(pl.test_inode(2) == false, "internal hole kept");
        CHECK(pl.test_inode(1) == true && pl.test_inode(3) == true, "allocated kept");
        CHECK(pl.free_total() == 29, "free=29 unchanged (got %llu)", (unsigned long long)pl.free_total());

        /* 4. 幂等 */
        rel = 99;
        CHECK(fs.inode_plane_wring_tail(&rel, false) == RC_OK && rel == 0, "idempotent -> 0");

        /* 归还 1/3（避免 allocated-unreachable），fr 收拢回 [1,32) */
        pl.free_inode(1);
        pl.free_inode(3);
        CHECK(pl.free_total() == 31, "freed back to 31");

        /* 5. 文件复用被拧出的尾块（128KB = 32 块，落在刚释放的 62 块里） */
        const char *FN = "wringf";
        CHECK(fs.root_dir_insert_dentry(FN, INODE_TYPE_REGULAR) == RC_OK, "create file");
        uint64_t iF = 0;
        CHECK(fs.dir_lookup(fs.root_inum, FN, &iF) == RC_OK, "lookup file");
        CHECK(fs.direct_file_pwrite(iF, 0, pat.size(), pat.data()) == RC_OK, "write 128KB");
        free_session2 = pl.free_total();
        CHECK(free_session2 == 30, "file inode took inum 1 -> free=30 (got %llu)",
              (unsigned long long)free_session2);
        juv_flush(fs);
        b_session1_end = fs.allocator->block_free_total();   /* 位图账 = 拧出62 − 文件32 */
        CHECK(b_session1_end == b_after_wring - 32, "file took 32 blocks (%llu -> %llu)",
              (unsigned long long)b_after_wring, (unsigned long long)b_session1_end);
        CHECK(pl.pieces() == 1, "session1 pieces=1");
    }   /* dtor → all_sycn：extent/fr 快照 + SB pieces + 位图落盘 */

    /* ── 会话 2：重挂验证持久化 + 内容 + grow 回补 + audit ── */
    {
        uint64_t rc = 0;
        linux_userspace_mount_t mnt = make_mount(argv[1]);
        if (mnt.dev.fd < 0) { perror(argv[1]); return 2; }
        RavenFS_juvenile fs(mnt, &rc);
        if (!fs.is_mounted()) { fprintf(stderr, "mount2 failed rc=%llu\n", (unsigned long long)rc); return 2; }
        inode_data_plane_t &pl = fs.allocator->inode_plane();

        /* 4. 持久化对账 */
        CHECK(pl.pieces() == 1, "persisted pieces=1 (got %llu)", (unsigned long long)pl.pieces());
        CHECK(pl.free_total() == free_session2, "persisted free=%llu (got %llu)",
              (unsigned long long)free_session2, (unsigned long long)pl.free_total());
        CHECK(fs.allocator->block_free_total() == b_session1_end,
              "persisted blocks=%llu (got %llu)", (unsigned long long)b_session1_end,
              (unsigned long long)fs.allocator->block_free_total());

        /* 5. 文件内容跨重挂一致（尾块已易主） */
        uint64_t iF = 0;
        CHECK(fs.dir_lookup(fs.root_inum, "wringf", &iF) == RC_OK, "re-lookup");
        std::vector<uint8_t> got(32 * 4096, 0);
        uint64_t got_n = 0;
        CHECK(fs.direct_file_pread(iF, 0, got.size(), got.data(), &got_n) == RC_OK, "pread");
        CHECK(got_n == got.size(), "pread full %zu (got %llu)", got.size(), (unsigned long long)got_n);
        CHECK(got == pat, "content intact after block reuse");

        /* 6. grow 回补：耗尽 fr（30 个）→ 第 31 个触发增片 → 再全部归还 */
        for (int i = 0; i < 30; i++) { uint64_t x = 0; CHECK(pl.alloc(x) == RC_OK, "drain"); }
        uint64_t n = 0;
        CHECK(pl.alloc(n) == RC_OK, "grow alloc");
        CHECK(pl.pieces() == 2, "regrown to 2 pieces (got %llu)", (unsigned long long)pl.pieces());
        for (uint64_t x = 2; x <= n; x++) pl.free_inode(x);
        CHECK(pl.free_total() == 62, "freed back 62 (got %llu)", (unsigned long long)pl.free_total());

        /* god audit（内存+盘面） */
        juv_flush(fs);
        audit_walk_report_t rep{};
        fs.audit_dfs_root(&rep, nullptr);
        CHECK(rep.total_bad() == 0,
              "audit bad=0 (btree=%llu inode=%llu namedata=%llu inodeplane=%llu)",
              (unsigned long long)rep.btree_bad, (unsigned long long)rep.inode_bad,
              (unsigned long long)rep.namedata_bad, (unsigned long long)rep.inodeplane_bad);
    }

    printf("\n==== test_idp_wring: PASS %llu, FAIL %llu ====\n",
           (unsigned long long)g_pass, (unsigned long long)g_fail);
    return g_fail ? 1 : 0;
}
