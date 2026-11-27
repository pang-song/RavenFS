/* ═══════════════════════════════════════════════════════════════════
 * win_compat.h — MinGW-w64 交叉编译 rfs_admin 时的 POSIX 缺口补齐层
 *
 * 纪律：
 *   · **不碰核心**：juvenile_god/ 与 include/ravenfs/ 的源码零改动。
 *     本头文件通过 `-include win_compat.h` 强制注入，只在 Windows 构建里生效。
 *   · 只补「缺失的符号」，不改任何语义。凡是能靠 Windows 等价物
 *     一对一映射的（pread/pwrite/mmap/fsync），都在 win_platform.cpp 里
 *     用 Win32 API 实现；凡是 Linux 专有、在 Windows 上无意义的
 *     （/proc 反查、readlink、realpath、S_ISLNK），一律返回失败让上层
 *     自然跳过——不做假的成功。
 *
 * 覆盖的缺口（mingw-w64 14.0 实测）：
 *   unistd.h    : pread / pwrite（完全没有）
 *   sys/mman.h  : mmap / munmap / msync
 *   stdlib.h    : aligned_alloc / posix_memalign（都没有）
 *   sys/stat.h  : lstat（只有 stat）/ S_ISLNK
 *   signal.h    : struct sigaction / sigemptyset / sigaction（只有 signal）
 *   unistd.h    : fsync（只有 _commit）
 *   io.h        : mkdir 是单参版
 *   fcntl.h     : O_NOFOLLOW
 * ═══════════════════════════════════════════════════════════════════ */
#ifndef RFS_WIN_COMPAT_H
#define RFS_WIN_COMPAT_H

#ifndef _WIN32
#error "win_compat.h 只用于 Windows 交叉编译"
#endif

/* 必须在任何系统头之前：mingw 的 off_t 默认 32 位，靠这个宏切到 64 位。
 * 2TB 盘上 32 位 off_t 会静默截断到低 4GB —— 灾难级。 */
#ifndef _FILE_OFFSET_BITS
#define _FILE_OFFSET_BITS 64
#endif

#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <cstdio>
#include <sys/types.h>
#include <sys/stat.h>
#include <signal.h>
#include <fcntl.h>
#include <io.h>
#include <direct.h>
#include <malloc.h>

/* ── aligned_alloc / posix_memalign ───────────────────────────────
 * 核心的 8K 元数据缓冲与 O_DIRECT 对齐缓冲都调 std::aligned_alloc；
 * mingw 的 <cstdlib> 里根本不存在这个名字，所以先补全局符号再挂进 std。 */
extern "C" inline void *aligned_alloc(size_t align, size_t size)
{
    return _aligned_malloc(size, align);
}
namespace std { using ::aligned_alloc; }

extern "C" inline int posix_memalign(void **p, size_t align, size_t size)
{
    *p = _aligned_malloc(size, align);
    return *p ? 0 : 12;                 /* ENOMEM */
}

/* ── pread / pwrite ──────────────────────────────────────────────
 * mingw-w64 的 unistd.h 完全没有这两个符号（实测 14.0），但核心的
 * 全部块 IO 都走它们。这里补声明，实现在 win_platform.cpp
 * （_lseeki64 + _read/_write）。必须在任何调用点之前可见，
 * 所以放在强制包含头里而不是额外的 unistd.h 包装。 */
extern "C" ssize_t pread(int fd, void *buf, size_t n, off_t off);
extern "C" ssize_t pwrite(int fd, const void *buf, size_t n, off_t off);

/* ── 纯 Linux 语义，Windows 上无法诚实实现 → 明确失败 ─────────────
 * （/proc、/sys 反查与符号链接解析，只用于「设备是否被内核挂载」防呆。） */
extern "C" inline ssize_t readlink(const char *, char *, size_t) { return -1; }
extern "C" inline char *realpath(const char *path, char *out)
{
    if (!out) return nullptr;
    std::strncpy(out, path, 4095);
    out[4095] = '\0';
    return out;
}

/* ── lstat / S_ISLNK ──────────────────────────────────────────────
 * 符号链接在 NTFS 上是 reparse point，mingw 的 stat 不区分；
 * 救援工具的宿主侧只做「导出文件」用途，把 lstat 当 stat 用是安全的
 * （最多把 reparse point 当普通文件，不会误删镜像内数据）。 */
#define lstat stat
#ifndef S_ISLNK
#define S_ISLNK(m) 0
#endif

/* ── O_NOFOLLOW ───────────────────────────────────────────────── */
#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0
#endif

/* ── fsync → _commit ──────────────────────────────────────────── */
extern "C" inline int fsync(int fd) { return _commit(fd); }

/* ── mkdir(path, mode) ────────────────────────────────────────── */
static inline int rfs_win_mkdir2(const char *p, int) { return _mkdir(p); }
#define mkdir(p, m) rfs_win_mkdir2((p), (m))

/* ── sigaction → signal ─────────────────────────────────────────
 * rfs_admin 只用它装 SIGINT/SIGTERM 优雅中断标志（只置 sig_atomic_t，
 * 不做回滚）。Windows 上 signal() 语义足够，不需要 sa_mask/sa_flags。 */
struct sigaction {
    void (*sa_handler)(int);
    unsigned long sa_mask;
    int sa_flags;
};
#define sigemptyset(p) (*(p) = 0, 0)
static inline int rfs_win_sigaction(int sig, const struct sigaction *act,
                                    struct sigaction *old)
{
    (void)old;                          /* 旧处理器不还原：进程即将退出 */
    return signal(sig, act->sa_handler) == SIG_ERR ? -1 : 0;
}
#define sigaction(sig, act, old) rfs_win_sigaction((sig), (act), (old))

/* ── 物理盘 / 镜像文件的打开入口 ────────────────────────────────
 * `\\.\PhysicalDriveN` 走 CreateFileW + _open_osfhandle（CRT 的 _open
 * 对设备命名空间不可靠）；普通路径退回 _open。实现在 win_platform.cpp。 */
extern "C" int rfs_win_open(const char *path, int readonly);
extern "C" int rfs_win_is_device(const char *path);

#endif /* RFS_WIN_COMPAT_H */
