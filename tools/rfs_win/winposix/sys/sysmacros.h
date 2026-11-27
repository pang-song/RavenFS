/* winposix/sys/sysmacros.h — core 用 major()/minor() 从 st_rdev 拆设备号，
 * 只为与 /proc/self/mountinfo 比对「是否已被内核挂载」。
 * Windows 上 st_rdev 恒为 0、该防呆也自然失效，但符号必须存在才能过编译。 */
#ifndef RFS_WIN_SYS_SYSMACROS_H
#define RFS_WIN_SYS_SYSMACROS_H

#include <sys/types.h>

static inline unsigned int major(dev_t d) { return (unsigned int)((d >> 8) & 0xfffu); }
static inline unsigned int minor(dev_t d)
{
    return (unsigned int)((d & 0xffu) | ((d >> 12) & 0xfff00u));
}

#endif /* RFS_WIN_SYS_SYSMACROS_H */
