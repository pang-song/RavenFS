# mkfs.ravenfs — CLI 参数企划

> 草案 — 2026-07-19
> Linux 用户态命令行格式化工具设计。
> **2026-11-13 复核**：已按现行实现校正参数、样例、魔数识别与退出码；
> 现行实现 = `mkfs/main.cpp`（**v2.0 唯一写端**，v1.1/v1.2/v1.3 写出口已删）。

---

## 1. 命令形态

```
mkfs.ravenfs [options] <device>
```

`--v2.0` 是唯一盘面格式（默认，可省略）。

`<device>` 是必选位置参数，可以是块设备（`/dev/nvme0n1pX`）或普通文件（`/tmp/test.img`）。

---

## 2. 参数清单

| 参数 | 必选 | 默认值 | 说明 |
|------|------|--------|------|
| `--v2.0` | 否 | 开 | 写 v2.0 盘面（**唯一格式**；仅为显式声明保留） |
| `--backups=N` | 否 | 3 | Backup Superblock 散布数量 |
| `--label=NAME` | 否 | 空 | 卷标，最长 48 字节 |
| `--uuid=UUID` | 否 | 自动生成 | 显式指定 UUID，否则随机生成 |
| `--force` / `-f` | 否 | 无 | 不询问直接覆写已有文件系统 |
| `--verbose` / `-v` | 否 | 无 | 打印布局详情（元数据区间、块号等） |
| `--help` / `-h` | 否 | 无 | 打印帮助信息并退出 |

### 2.1 `--inode-ratio=N` — 已废弃（v2.0 忽略）

**v2.0 无固定 inode 数组、无 inode 位图**：inode 数由全局 inode 数据面片数派生——
`inode_count = pieces × 32`，mkfs v2.0 初始 32 片 = **1024 inode**
（`disk_layout_v2.0.md` §3 / §16）。

- 现行 `mkfs/main.cpp` **不解析**该参数（help 只有 backups / label / uuid / v2.0 / f / v / h）；
- v2.0 契约明言 `--inode-ratio / --inode-count` 在 v2.0 下**被忽略（警告）**（§16）；
- 原换算公式（`raw_count` / `inode_count` / `inode_blocks`）随 inode 数组退场一并作废。

`--inode-count` 同理。

### 2.2 `--backups=N` — Backup Superblock 数量

- N = 0 时 **不创建** Backup Superblock（分区不可容灾）
- N ≥ 1 时 mkfs 在 `[0, total_blocks)` 范围内选择 N 个 FS_block 散布
- 散布策略：hash-based 伪随机，确定性可重复（v1 不需要可重复性保证，但为后续调试留口）
- N 上限：不超过 `total_blocks / 1024`（粗略保护，不占太多元数据）

默认 3 的理由：v2.0 沿用单盘容灾假设（Backup SB 散布在块位图世界内、避让低块布局，
`disk_layout_v2.0.md` §2.3 / §6 / §16）。"v1 禁用 online expand" 是否仍为现行政
**待确认**（v2.0 未重述该条款）。

### 2.3 `--uuid=UUID` — 显式 UUID

不指定时自动生成（Linux `uuid_generate`）。
指定时格式：标准 UUID 字符串 `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`。

### 2.4 `--force` / `-f`

**行为：**

| 场景 | 无 `-f` | `-f` |
|------|---------|------|
| 已有有效 FS（ext4/btrfs/xfs/RavenFS 等） | ❌ 报错退出 | ✅ 覆写 |
| 设备已挂载 | ❌ 报错退出 | ❌ 仍然拒绝 |
| 魔数全空（未格式化） | ✅ 直接执行 | ✅ 直接执行 |

检测到挂载的设备无论如何不写——`-f` 不覆盖挂载保护。

### 2.5 `--verbose` / `-v`

默认输出一行摘要：
```
mkfs.ravenfs: done  device=/dev/nvme0n1p3  blocks=100000  inodes=1024  backups=3  uuid=...
```

`-v` 展开输出（v2.0 布局，`disk_layout_v2.0.md` §16）：

```
device:           /dev/nvme0n1p3
total_blocks:     100000
inode_count:      1024          (32 pieces × 32)

metadata layout (FS_block world):
  root dentry leaf: [0, 2)          (8K)
  inode data plane: [2, 66)         (64 blocks = 32 × 8K pieces = 1024 inodes)
  fr snapshot:      [66, 67)        (1 block)
  block bitmap:     [99996, 100000) (4 blocks)

backup locations (spread in [67, 99996)):
  backup #0:       block 70
  backup #1:       block 8731
  backup #2:       block 65535
```

---

## 3. 设备检测

### 3.1 块设备与普通文件

`stat()` 判断设备类型：

- **块设备（`S_ISBLK`）：** 检查 `partition_start_lba`（GPT/裸盘逻辑），检测是否已被系统挂载
- **普通文件（`S_ISREG`）：** 无条件接受，用于快速迭代测试

### 3.2 已有文件系统检测

检测到任何有效魔数 → **报错退出**，除非 `-f` 显式指定。

顺序检查：
1. **LBA 0** 的 Primary SB `magic[0] == RFS_SB_MAGIC_W0`（256-bit magic 的首 word，
   前缀 `"RAVENFS\0"`）→ 已有 RavenFS，报错退出
   （识别规则见 `disk_layout_v2.0.md` §4 / §14；v1 单字 `"RAVN"` 不再适用）
2. 常见魔数扫描（ext4 `0xEF53`、btrfs `_BHRfS_M`、xfs `XFSB`、ntfs `NTFS`）→ 报错退出
3. 以上均未命中 → 继续执行

### 3.3 分区大小确定

- 块设备：`ioctl(BLKGETSIZE64)` 获取字节数，或通过 GPT 边界
- 普通文件：`fstat()` 获取大小
- **对齐约束：** 分区大小必须是 4096 的整数倍（即 FS_block_size），否则报错退出

---

## 4. 参数校验顺序

```
1. 解析参数
2. stat() 检查 device 是否存在、是否为普通文件或块设备
3. 块设备 → 检查是否已挂载（已挂载直接拒，`-f` 也不放过）
4. 检测已有文件系统（有则拒，`-f` 跳过此项）
5. `--backups` 合法性检查（≤ total_blocks/1024）
6. `--label` 长度检查（≤ 48B）
7. `--uuid` 格式检查（如指定）
8. 校验通过 → 执行 mkfs
```

---

## 5. 错误码

| 退出码 | 含义 |
|--------|------|
| 0 | 成功 |
| 1 | 参数错误 |
| 2 | 设备已挂载 |
| 3 | 已有文件系统（需 `-f` 覆写） |
| 4 | unsupported device（设备类型不受支持） |
| 5 | device too small or misaligned（过小或未 4096 对齐） |
| 6 | access error（权限不足 / 设备访问失败） |

---

## 6. 未决事项（v2.0 不做 / 已裁）

| 事项 | 原因 |
|------|------|
| 交互式引导（`--interactive`） | 追求简洁，CLI 参数化不欠设计 |
| json/yaml 输出（`--json`） | 当前不需要程序化输出 |
| 进度条 | 小分区秒写，不必要 |
| `--dry-run` | 可用 `-v` 预览布局，本质上等价 |
| `--inode-ratio` / `--inode-count` | v2.0 无固定 inode 数组，已废（§2.1） |
