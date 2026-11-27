# tools/rfs_win —— rfs_admin 的 Windows 版（交叉静态编译）

> 目的：多系统实体机（NVMe 上是 Windows + RavenFS 双系统）在 Windows 侧
> **没有** RavenFS 驱动。紧急取数据时，双击一个 **1.5 MB 单文件 exe** 就能
> 直接读 RavenFS 的分区/镜像，不需要装驱动、不需要 Linux、不需要 WSL。

---

## 1. 怎么编

依赖（Arch，只需构建机装一次）：

```sh
pacman -S mingw-w64-gcc      # 含 binutils / crt / headers / winpthreads
# boost 用宿主 /usr/include/boost（Intrusive 是纯头文件），CMake 会自动软链
```

构建（**工具链文件必须给绝对路径**，相对路径是相对 build 目录解析的）：

```sh
cmake -G Ninja -S tools/rfs_win -B build_win \
      -DCMAKE_TOOLCHAIN_FILE=$PWD/cmake/toolchain-mingw64.cmake
cmake --build build_win -j
# → build_win/rfs_admin.exe
```

产物只依赖 `KERNEL32.dll` + UCRT（Win10 自带），
**不带** `libstdc++-6.dll` / `libgcc_s_seh-1.dll`：

```sh
x86_64-w64-mingw32-objdump -p build_win/rfs_admin.exe | grep "DLL Name"
```

## 2. 怎么用

```bat
:: 列目录（只读，普通用户即可）
rfs_admin.exe \\.\PhysicalDrive1 ls -l /

:: 把整个目录导出来
rfs_admin.exe \\.\PhysicalDrive1 cpout / D:\rescue

:: 整盘只读自检（推荐先跑这个）
rfs_admin.exe \\.\PhysicalDrive1 audit
```

镜像文件（比如别人拷来的 `.img`）用法与 Linux 版完全一致：
`rfs_admin.exe D:\dump.img ls /`。

**物理盘必须管理员权限**（`CreateFile` 打开 `\\.\PhysicalDriveN` 需要）。

## 3. 三条硬约束（都是真的会咬人）

1. **写命令默认锁死**，必须显式 `--unsafe-write` 解锁。
   原因：同一个盘上通常还有 Windows 自己的卷（C: / EFI / 恢复分区），
   Windows 会拒绝对这些扇区的整盘写（`ERROR_ACCESS_DENIED`）。
   写/修/削峰的**正确姿势是 WinPE 或 WSL2/live USB**，不是这个 exe。

2. **只读挂载不做直写后端回退**。
   物理盘句柄上 `CreateFileMapping` 可能被驱动拒绝，此时非只读挂载会
   自动回退到 `pread/pwrite` 直写后端；但核心契约禁止
   `readonly + is_device_direct`，所以只读失败就直接明确报错，
   绝不拿可写句柄假装只读。

3. **插上一个 Windows 不认识的分区时，可能弹「是否格式化」——千万别点。**
   那个提示是 Windows 想"帮忙"，点了就没了。

## 4. 为什么能"零改动核心"

`juvenile_god/` 与 `include/ravenfs/` **一行没改**。全部差异在：

| 文件 | 作用 |
|---|---|
| `win_compat.h` | `-include` 强制注入，补 mingw 缺的符号（pread/pwrite 声明、aligned_alloc、posix_memalign、lstat、sigaction、fsync、mkdir、O_NOFOLLOW…） |
| `winposix/sys/{mman,ioctl,sysmacros}.h` | mingw 完全没有这三个头，但核心直接 include |
| `win_platform.cpp` | Win32 实现：`pread/pwrite`、`mmap/munmap/msync`、`rfs_win_open` |
| `rfs_admin.cpp` 里 3 处 `#ifdef _WIN32` | 打开入口 / 直写回退 / 写闸门 —— Linux 路径逐字节不变 |

### 两个必须记住的坑（改之前先看）

- **CRT 文本模式**：不加 `_set_fmode(_O_BINARY)`，`get` 导出的文件会把
  `0x0A` 翻译成 `0x0D 0x0A` —— 实测 300000 字节变 301186 字节、从第 29 字节
  起整体错位。编译能过、`ls` 能跑，但导出的数据是坏的。
  现在在 `win_platform.cpp` 的构造函数里全局堵死。
- **boost 头不能直接把 `/usr/include` 塞进 include 路径**：
  会影子掉 mingw 的 `stdint.h`，`uintptr_t` 直接冲突。
  CMake 里建了个只含 `boost/` 软链的 stage 目录解决。

## 5. 已验证（2026-11-27，wine + 512MB 镜像）

- [x] 21 个核心 cpp 零改动编译通过
- [x] `ls / info / audit / hash` 正常
- [x] `get` 导出 sha256 与源逐字节一致
- [x] `cpout` 递归导出，含子目录
- [x] `put` 在 `--unsafe-write` 下正常；不加则被拒
- [x] Windows 侧写入的镜像，Linux 侧 `audit` → PASS
- [ ] **真实 Windows 实体机 / 物理盘句柄**（需设计方在有盘机器上验）
- [ ] **>4GB 偏移**（`_FILE_OFFSET_BITS=64` 已开，但仍建议用大镜像验一次）

## 6. 没有覆盖的

- 符号链接（NTFS reparse point）在宿主侧按普通文件对待，`cpout` 会跟着复制
- `st_rdev` 恒 0，`/proc` 反查内核挂载的防呆在 Windows 上自然失效
  （Windows 本来也不会"挂载" RavenFS 分区）
- 卷级 `\\.\C:` 句柄未测；目前只按物理盘 `\\.\PhysicalDriveN` 设计
