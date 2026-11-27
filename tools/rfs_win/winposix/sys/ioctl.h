/* winposix/sys/ioctl.h — rfs_admin 用 BLKSSZGET 探测逻辑块大小。
 * Windows 上没有对应语义（物理盘扇区由 IOCTL_STORAGE_QUERY_PROPERTY 取，
 * 而 rfs_admin 默认 4096 已足够），这里让 ioctl 恒失败，
 * 上层自然退回 4096 —— 不做假成功。 */
#ifndef RFS_WIN_SYS_IOCTL_H
#define RFS_WIN_SYS_IOCTL_H

#include <sys/types.h>

#define BLKSSZGET 0

#ifdef __cplusplus
extern "C" {
#endif
static inline int ioctl(int fd, unsigned long req, ...)
{
    (void)fd; (void)req;
    return -1;
}
#ifdef __cplusplus
}
#endif

#endif /* RFS_WIN_SYS_IOCTL_H */
