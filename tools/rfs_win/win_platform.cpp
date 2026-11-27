/* ═══════════════════════════════════════════════════════════════════
 * win_platform.cpp — MinGW-w64 交叉编译的 Win32 后端实现
 *
 * 只实现 win_compat.h 里声明的东西：
 *   pread / pwrite   → _lseeki64 + _read/_write
 *   mmap / munmap / msync → CreateFileMapping + MapViewOfFile
 *   rfs_win_open     → CreateFileW(\\.\PhysicalDriveN) + _open_osfhandle
 *
 * 两条硬纪律（都是实测踩出来的，改之前先看 README）：
 *   1. **进程级强制二进制模式**：CRT 默认文本模式会把 0x0A 翻译成
 *      0x0D 0x0A，导出的数据静默变大、逐字节错位（实测 300000 →
 *      301186 字节）。构造函数里 _set_fmode(_O_BINARY) 一次性堵死。
 *   2. **mmap 必须显式给长度**：对 `\\.\PhysicalDriveN` 这类设备句柄
 *      GetFileSize 返回 0，CreateFileMapping 传 0 长度会得到空 section，
 *      随后 MapViewOfFile 必然失败。所以用调用者给的 len。
 * ═══════════════════════════════════════════════════════════════════ */
#include <windows.h>
#include <io.h>
#include <fcntl.h>
#include <sys/types.h>
#include <sys/mman.h>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cerrno>
#include <vector>

/* ── 1. 全局二进制模式（必须先于任何 open）──────────────────────── */
__attribute__((constructor)) static void rfs_win_init(void)
{
    _set_fmode(_O_BINARY);
}

/* ── 2. pread / pwrite ────────────────────────────────────────────
 * 语义按 POSIX：返回实际读/写字节数，失败 -1 且 errno 由 CRT 设置。
 * 单线程使用（rfs_admin 是单线程工具），所以「先 seek 再读写」没有竞态。
 * 注意不回退 fd 位置——POSIX pread 本来就不改 fd 偏移，但本工具的
 * 所有 IO 都走 pread/pwrite，没有混用顺序读写的调用点。 */
extern "C" ssize_t pread(int fd, void *buf, size_t n, off_t off)
{
    if (_lseeki64(fd, (__int64)off, SEEK_SET) < 0) return -1;
    return _read(fd, buf, (unsigned)n);
}

extern "C" ssize_t pwrite(int fd, const void *buf, size_t n, off_t off)
{
    if (_lseeki64(fd, (__int64)off, SEEK_SET) < 0) return -1;
    return _write(fd, buf, (unsigned)n);
}

/* ── 3. mmap / munmap / msync ────────────────────────────────────
 * section 句柄必须活到 unmap 之后，用一张小表挂着；工具是单线程，
 * 不需要锁。 */
namespace {
struct mapent {
    void  *base;
    HANDLE sec;
};
std::vector<mapent> g_maps;
}

extern "C" void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off)
{
    (void)addr;
    (void)flags;                        /* MAP_SHARED / MAP_PRIVATE 的差别
                                         * 由 prot 体现；readonly 用
                                         * PAGE_READONLY，写不落盘 */
    HANDLE h = (HANDLE)_get_osfhandle(fd);
    if (h == INVALID_HANDLE_VALUE) return MAP_FAILED;

    DWORD page = (prot & PROT_WRITE) ? PAGE_READWRITE : PAGE_READONLY;
    DWORD hi = (DWORD)(((uint64_t)off) >> 32);
    DWORD lo = (DWORD)(((uint64_t)off) & 0xffffffffull);

    /* 显式长度：设备句柄「文件大小」为 0，传 0 会建出空 section。 */
    HANDLE sec = CreateFileMappingA(h, nullptr, page,
                                    (DWORD)(((uint64_t)len) >> 32),
                                    (DWORD)(((uint64_t)len) & 0xffffffffull),
                                    nullptr);
    if (!sec) return MAP_FAILED;

    void *view = MapViewOfFile(sec,
                               (prot & PROT_WRITE) ? FILE_MAP_ALL_ACCESS : FILE_MAP_READ,
                               hi, lo, len);
    if (!view) {
        CloseHandle(sec);
        return MAP_FAILED;
    }
    g_maps.push_back({view, sec});
    return view;
}

extern "C" int munmap(void *addr, size_t len)
{
    (void)len;
    for (size_t i = 0; i < g_maps.size(); ++i) {
        if (g_maps[i].base != addr) continue;
        UnmapViewOfFile(addr);
        CloseHandle(g_maps[i].sec);
        g_maps.erase(g_maps.begin() + (std::ptrdiff_t)i);
        return 0;
    }
    return -1;
}

extern "C" int msync(void *addr, size_t len, int flags)
{
    (void)flags;
    return FlushViewOfFile(addr, len) ? 0 : -1;
}

/* ── 4. 打开入口：物理盘 / 镜像文件 ──────────────────────────────
 * `\\.\PhysicalDriveN` 与 `\\.\X:` 走 Win32；普通路径走 CRT _open。
 * 读写权限跟着 readonly 走：只读救援时**绝不**以可写句柄打开，
 * 万一上游逻辑走岔了，内核/驱动栈先挡住。 */
extern "C" int rfs_win_is_device(const char *path)
{
    return path && path[0] == '\\' && path[1] == '\\' && path[2] == '.' && path[3] == '\\';
}

extern "C" int rfs_win_open(const char *path, int readonly)
{
    if (!rfs_win_is_device(path))
        return _open(path, (readonly ? _O_RDONLY : _O_RDWR) | _O_BINARY);

    DWORD access = readonly ? GENERIC_READ : (GENERIC_READ | GENERIC_WRITE);
    HANDLE h = CreateFileA(path, access,
                           FILE_SHARE_READ | FILE_SHARE_WRITE,
                           nullptr, OPEN_EXISTING, 0, nullptr);
    if (h == INVALID_HANDLE_VALUE) {
        errno = EACCES;                 /* 最常见的两种：非管理员 / 卷被占用 */
        return -1;
    }
    int fd = _open_osfhandle((intptr_t)h, readonly ? _O_RDONLY : _O_RDWR);
    if (fd < 0) {
        CloseHandle(h);
        errno = EMFILE;
        return -1;
    }
    return fd;
}
