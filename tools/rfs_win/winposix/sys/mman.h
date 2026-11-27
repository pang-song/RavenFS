/* winposix/sys/mman.h — mingw-w64 没有这个头，但核心 ravenfs_juvenile.cpp
 * 直接 `#include <sys/mman.h>` 并调用 mmap/munmap/msync。
 * 这里只放声明，实现在 ../win_platform.cpp。 */
#ifndef RFS_WIN_SYS_MMAN_H
#define RFS_WIN_SYS_MMAN_H

#include <sys/types.h>
#include <cstddef>

#define PROT_NONE  0x0
#define PROT_READ  0x1
#define PROT_WRITE 0x2

#define MAP_SHARED  0x01
#define MAP_PRIVATE 0x02

#define MAP_FAILED ((void *)-1)

#ifdef __cplusplus
extern "C" {
#endif

void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off);
int   munmap(void *addr, size_t len);
int   msync(void *addr, size_t len, int flags);

#ifdef __cplusplus
}
#endif

#endif /* RFS_WIN_SYS_MMAN_H */
