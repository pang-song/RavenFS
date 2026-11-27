# rfs_admin Windows 版（草案）

> 状态：**draft — 已实现并在 wine 下自测（2026-11-27），待真实 Windows 机验 + 冷却**
> 实现：`tools/rfs_win/`（独立 CMake 工程）、`cmake/toolchain-mingw64.cmake`
> 回归：无脚本化回归（见 §5 手工清单）；`tools/rfs_win/README.md` 是操作手册
> 前置：`01_base_draft.md`（基础功能契约）——Windows 版**不新增任何命令**
>
> **一句话：同一份 `rfs_admin.cpp`，用 MinGW-w64 静态交叉编成 1.5 MB 单文件
> exe，在 Windows 上只读直读 RavenFS 物理盘/镜像；写能力显式解锁。**

---

## 1. 动机（设计方口径）

多系统实体机：NVMe 上是 Windows + RavenFS。Windows 侧永远不会有
RavenFS 驱动，但"紧急需要数据"是真实存在的场景。预期不是日常运维，
而是**盘还在机器里、系统起不来或懒得重启时，把数据捞出来**。

## 2. 设计决策

### 2.1 为什么是"原生 exe"而不是"静态 musl + WSL2"

两条路都可行，取舍：

| 方案 | 成本 | 依赖 | 适用 |
|---|---|---|---|
| **原生 exe**（本方案） | 1 个 shim 头 + 4 个小函数，核心零改动 | 管理员权限 | 双击即用；WinPE 也能跑 |
| 静态 musl + `wsl --mount` | 零移植 | Win11 22000+、WSL2、重启 | 要写/修时更干净 |
| live USB | 零 | 重启、U 盘 | 最兜底 |

设计方选定**只做 Windows exe**（2026-11-27）。musl 静态版留作后续。

### 2.2 写命令默认锁死，需 `--unsafe-write` 解锁

理由不是"保守"，是物理事实：同一个盘上还有 Windows 自己挂载的卷，
Windows 会拒绝对这些扇区的整盘写（`ERROR_ACCESS_DENIED`）。绕过尝试
只会毁数据。所以 Windows 版的定位是**只读救援工具**：

- 读命令：普通用户即可（物理盘需管理员）；
- 写命令：必须 `--unsafe-write`，且错误信息直接指向 WinPE / WSL2；- `script` 同样受闸门约束（当前脚本白名单里全是写命令，所以脚本一律要解锁）。

### 2.3 只读挂载不做直写回退

物理盘句柄上 `CreateFileMapping` 可能被驱动拒绝。非只读挂载失败时回退
`is_device_direct=true`（`pread/pwrite` 直写）；但核心契约
`readonly + is_device_direct` 是明确禁止的（审计后端的 MAP_PRIVATE 前提），
所以只读时**宁可明确报错也不拿可写句柄假装只读**。

### 2.4 核心零改动

全部差异集中在 `tools/rfs_win/`：
`-include win_compat.h` 补齐 mingw 缺失符号；`winposix/sys/*.h` 补三个
根本不存在的系统头；`win_platform.cpp` 用 Win32 实现 `pread/pwrite/
mmap/munmap/msync`。`rfs_admin.cpp` 仅 3 处 `#ifdef _WIN32`
（打开入口 / 直写回退 / 写闸门），Linux 路径逐字节不变。

## 3. 两个实测踩出来的坑（纪律级）

1. **CRT 文本模式会静默改数据**。不加 `_set_fmode(_O_BINARY)`，
   `get` 导出的文件把 `0x0A` 翻成 `0x0D 0x0A`：实测 300000 → 301186 字节，
   自第 29 字节起整体错位。`ls` 看着一切正常，数据是坏的。
   → 已在 `win_platform.cpp` 构造函数里全局堵死；**任何新增的宿主侧
   写文件路径都必须确认走的是二进制模式**。
2. **`/usr/include` 不能整个进 include 路径**。会影子掉 mingw 的
   `stdint.h`，`uintptr_t` 类型冲突、`static_assert` 连锁失败。
   → CMake 建只含 `boost/` 软链的 stage 目录。

## 4. 已知边界

- NTFS reparse point（符号链接）在宿主侧按普通文件处理；
- `st_rdev` 恒 0，`/proc` 反查内核挂载的防呆在 Windows 上自然失效
  （Windows 不会"挂载" RavenFS 分区，该防呆本无对象）；
- 卷级 `\\.\C:` 句柄未测，只按 `\\.\PhysicalDriveN` 设计。

## 5. 验收清单

已完成（wine + 512MB 镜像，2026-11-27）：

- [x] 核心 21 个 cpp 零改动编译通过，产物 1.5 MB / 仅 KERNEL32+UCRT
- [x] `ls / info / audit / hash / get / cpout` 正常
- [x] `get` 导出 sha256 与源逐字节一致（修 CRLF 前后各验一次）
- [x] `put` 未加 `--unsafe-write` 被拒；加了正常
- [x] Windows 侧写入的镜像，Linux 侧 `audit` → PASS

待设计方在真实机器上验：

- [ ] 真实 Windows + `\\.\PhysicalDriveN`（管理员、mmap 是否被拒、
      直写回退是否触发）
- [ ] >4GB 偏移（`_FILE_OFFSET_BITS=64` 已开，仍需实测一次）
- [ ] WinPE 环境（UCRT 组件是否齐、无 `api-ms-win-crt-*` 缺失）
