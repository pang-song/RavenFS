# tools/rfs_trim — RavenFS v2.0 离线裁剪（trim/discard）

Host 侧、**自包含**（不链上帝类、不挂载、不需要 sudo 之外的权限）的离线裁剪器：
FS **卸载后**，按 **block 位图**机械地把空闲 FS_block 区间还给底层——

- **块设备** → `ioctl(BLKDISCARD)`（内核 TRIM/discard；thin-provisioning 还空间 / SSD 回收）
- **镜像文件** → `fallocate(PUNCH_HOLE|KEEP_SIZE)`（真打洞 → 稀疏文件）

> **分工前提**：位图与文件树是否一致属 `audit` / `tools/rfs_fsck` 辖区。本工具
> **假定 audit 已 PASS**（`unprotected=0 ⇒ 位图空 ⇒ 真无引用`），只做机械执行 +
> 廉价安全闸。特意不链上帝类：盘面可疑、挂载失败时裁剪器仍应能跑——这是它与
> `rfs_compact` / `rfs_fsck`（必须理解树结构）的分工差异。
>
> 推荐流水：`audit` PASS → `rfs_compact --apply --audit` → `rfs_fsck --apply` →
> `rfs_trim --apply`（整理 → 回收 → 还盘）。

## 构建 / 自测

```sh
make            # g++ -std=c++17 -Wall -Wextra -O2 -g -I../../include（0 error 0 warn）
make check      # = ./selftest.sh（31 项断言）
```

`selftest.sh` 覆盖：`--selftest-plan` 纯函数 5 例；16MiB 合成 v2.0 镜像
（合法 SB+CRC + 已知空闲游程）dry-run 零写 → `--apply` 精确打洞 → 幂等；
version/crc/位图自述段坏 → 拒跑且不动；真实 `mkfs --v2.0` 镜像裁剪后独立
`audit` 仍 PASS；用法/魔数边角。

## 用法

```sh
./rfs_trim <image-or-device>                    # DRY-RUN（默认，O_RDONLY 只报告，零写入）
./rfs_trim <image-or-device> --apply            # 真裁剪（需可写；FS 必须先 umount）
./rfs_trim <image-or-device> --apply --max-batch $((4<<30))   # 单次 discard 批上限（0=不封顶）
./rfs_trim --selftest-plan                      # 纯函数离线单测（不碰盘）
```

退出码：`0` 成功 · `1` 校验拒跑 / 裁剪失败 · `2` 用法 / IO 错误。

### 报告字段

```
FS 覆盖字节      : total_blocks × 4096（FS 世界总容量）
逻辑空闲字节     : block 位图中 0 的个数 × 4096（[0,total_blocks) 的 0 游程合计）
对齐后可裁字节   : 只保留**完整 discard 单元**后真正能裁的字节
损耗比           : (逻辑空闲 − 对齐后可裁) / 逻辑空闲 —— 被对齐吃掉、裁不动的部分
段数             : 原始 0 游程段数 → 对齐后实际裁剪段数
```

## v2.0 盘面适配

| 项 | v2.0 契约 |
|---|---|
| SB 识别 | `magic[0] == RFS_SB_MAGIC_W0`（`"RAVENFS\0"` 前缀，256-bit 魔数） |
| 版本 | `version == RAVENFS_VERSION(0)`；2/3 = v1.x 布局 → 拒跑 |
| 完整性 | `crc32` 覆盖整块 SB（crc 字段置 0 后计算）→ 不符即拒 |
| 几何 | 只剩 **block 位图尾部**：`bitmap_blocks = ⌈total/32768⌉`、`bitmap_start = total − bitmap_blocks`（v1.x 的 inode 数组/位图已不存在） |
| 位序 | LSB-first：`bit i = bmp[i/8] >> (i%8) & 1`（同 mkfs / god） |

## 安全闸（不过就拒，一个字节都不动）

1. SB `magic[0]` / `version` / `crc32` 全过；
2. `world_base_lba × lba == 4096`（mkfs 契约；偏离仅 WARN）；
3. world 末端 ≤ 设备尺寸；
4. block 位图自述段 `[bitmap_start, total_blocks)` 必须**全 1**
   （位图自身占块；出现 0 = 位图损坏或几何不可信，同 mkfs `RC_ERR_BITMAP_SELF`）；
5. 位图末块填充位 `[total, bitmap_blocks×32768)` 非 1 → WARN（不参与裁剪）；
6. `--apply` 前查 `/proc/mounts`（块设备按 `maj:min` 比对，防 by-uuid 别名；
   镜像按 `st_dev+st_ino`）→ 挂载中拒跑。

## 对齐纪律

只裁**完整 discard 单元**：

- 块设备：`/sys/dev/block/<maj>:<min>/queue/` 下读
  `discard_granularity` / `discard_alignment` / `discard_max_bytes`
  （新内核；依次回退 `discard_max_hw_bytes`、旧名 `max_discard_bytes`；
  分区退父目录；全拿不到保守 **4096 / 0 / 1MiB**）。单批实际取
  `min(设备上限, 8GiB)`（`--max-batch BYTES` 可改，`0` = 不封顶），
  批大小校正为 gran 整数倍；只发两端都对齐的完整单元。
  > 2026-11-10 真盘事故：旧版只读 `max_discard_bytes`（sysfs 不存在）→ 回落
  > 1 MiB，1.5 TiB 空闲发了 ~150 万次 ioctl，看起来像卡死（实测 ~4.5 GiB/s，
  > 6 分钟）。现读 `discard_max_bytes`（本机 2 TB）并封顶 8 GiB。
- 镜像文件：恒 gran=4096 / align=0，`punch_hole` 不切批。

进度：`--apply` 每完成 5% 打一行 `… NN%  done / total B` 并 flush，
不再只在头 8 段出声。

纯计算（位图 → 对齐段列表）抽成 `plan_trim()`：不碰盘、不碰全局状态，
`--selftest-plan` 里 5 例离线断言（粒度放大收窄 / 游程跨不进单元整段拒裁 /
world 基址 512 不对齐两头裁齐）。

## 安全

- `--apply` **就地把底层空间裁掉**（块设备 discard 不可逆）。务必：① 先 `umount`；
  ② 先 `audit` PASS 再 dry-run 复核；③ 裁剪只动**空闲块**，不写任何数据/元数据字节。
- 幂等：重跑只是重发空裁剪（`st_blocks` 不再变）。
- 与 `rfs_compact` / `rfs_fsck` 正交：那两者改盘面结构，本工具只还底层空间。
