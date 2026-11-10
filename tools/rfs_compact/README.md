# tools/rfs_compact — RavenFS v2.0 离线综合压实器（上帝类二次开发）

Host 侧、用户态挂载的**离线盘面规整器**，三段流水（2026-11-10 定案）：

```
① 拧水   inode 数据面尾部收缩（inode_plane_wring_tail）
         只释放逻辑尾部整段空闲片；不搬 inode、内部空闲保留
② DFS    逐 inode 压实：
         · DIR → fr 相邻合并（≤9 条降 inline）+ 名字数据面 tree→单连续 direct
         · REG/SOFT_SYM → 三档门（稀疏跳过 / ≤1MiB 无条件 / >1MiB 按平均
           段长严重度）；单 extent 稠密文件零搬数坍缩 direct
③ audit  可选：修复后全盘可达性审计
```

基于上帝类原语（`libravenfs_juvenile.a`）二次开发；本工具只负责编排 + 报表。
盘面契约见 `Docs/disk_layout_v2.0.md §9/§11/§12`。

## 构建

```sh
cmake --build ../../build_v20 --target ravenfs_juvenile   # 确保 god 静态库在
make                                                        # → ./rfs_compact
```

## 用法

```sh
sudo umount /mnt/huge_data                                  # 内核必须先不可见
sudo ./rfs_compact /dev/nvme0n1                             # DRY-RUN（只读挂载，扫描报告）
sudo ./rfs_compact /dev/nvme0n1 --apply                     # 真正修复（rw 挂载 + 写）
sudo ./rfs_compact /dev/nvme0n1 --apply --audit             # 修复后跑全盘 audit
sudo ./rfs_compact /dev/nvme0n1 --max-move-blocks 65536     # 单 run 搬数上限（块；0=不限）
sudo ./rfs_compact /dev/nvme0n1 --apply --no-direct        # 只搬数、不坍缩 direct
sudo ./rfs_compact /dev/nvme0n1 --apply --no-wring          # 跳过①拧水
sudo ./rfs_compact /dev/nvme0n1 --apply --no-dirs           # 跳过②中的 DIR 压实
sudo ./rfs_compact /dev/nvme0n1 --max-file-bytes 0          # 门B 关（0=不限，回退全搬旧行为）
sudo ./rfs_compact /dev/nvme0n1 --max-avg-run-bytes 0       # 门C 关
sudo ./rfs_compact /dev/nvme0n1 --no-sparse-skip            # 门0 关（稀疏文件也搬）
```

- **默认 dry-run**：`O_RDONLY` + `is_readonly=true` 只读挂载，扫描并报告
  「可拧片数 / extent 文件数 / 记录数(前→后) / runs / 将搬块数 / 将降 direct 数」，
  **不写盘**（DIR 压实原语无 dry-run，dry-run 阶段不执行）。
- `--apply`：rw 挂载，依次跑 ① 拧水 → ② DFS（DIR: fr+名字面 / 文件: 三档门）。
- 挂载方式 = **mmap 后端 + inode/mdata_piece 缓存**（offload），非 O_DIRECT；
  且 `param.slices_mode = DEFRAG`（block 单分片 + `alloc_hard_longest_first`）。

## 算法（流水）

### ① 拧水（inode 数据面尾部收缩）

`RavenFS_juvenile::inode_plane_wring_tail`（实现在 `juvenile_god/fs_allocator.cpp`
`inode_data_plane_t::wring_tail`）：fr 尾区间触及逻辑末端 `[x, pieces×32)` 才收，
收缩到 `⌈x/32⌉` 片（含最后已用 inum 的整片保留）并释放尾部物理片。
**内部空闲一律保留、不搬 inode**——fr best-fit 先吃小碎片，内部空闲是近期创建的
缓冲；增片只在 fr 全耗尽时发生。释放前整刷 mdata_piece（尾片脏缓存先写回，防块
复用后卸载脏写回覆盖新主）；落盘由卸载 `all_sycn` 统一收口（extent/fr 快照 +
SB pieces + 位图全从内存态重建）。

### ②a DIR：fr 压缩 + 名字数据面重建

- `name_data_fr_compact`：dump 全部区间 → 相邻合并 → ≤9 条降级 inline / >9 保持 tree；
- `name_data_rebuild`：tree 碎片映射 → 单连续 direct（pieces 不变，数据按逻辑偏移迁移）。

两项原语**无 dry-run** → 仅 `--apply` 执行（dry-run 报表会注明）。

### ②b 文件：extent 碎片压缩

`RavenFS_juvenile::regular_file_compact`（`juvenile_god/file_compact.cpp`）：

从 `sb.root_inode`（v2.0 = 0）起 **DFS 全目录树**（dentry 树下钻 `hints[0]` +
叶链 `ptrs[2]` 枚举条目）；对每个 REG/SOFT_SYM inode：

```
size<=160 (inline) 或已 direct  → no-op
否则 extent 树：
  叶链收集记录 → 按逻辑相邻归并成「逻辑 run」
  每个 run：
    k==1                    → 原样保留
    k>1 且 phys 连续        → 零搬数融合成单条
    k>1 且 phys 断裂        → block_alloc_hard(run.len)（DEFRAG=最长空闲段头部）
                              + 逐记录读→写拼到新连续段 → 单条
  洞原样保留（稀疏语义不变；绝不 hard_alloc 整域再打洞）
  结果单条且覆盖 [0, ceil(size/4K)) → 落 direct（不建树）
  否则 extent_build_tree 批量建全新树
  → inode 一次写（唯一提交点）→ free 被搬 run 旧数据 + 释放旧树节点
```

## 三道门（选择策略，2026-11-10 定案；只拦「真搬数」）

动机：老策略无脑全搬 = 每轮重写全部断裂字节（实测 1.8T 盘 96 GB+/轮），时间与
TBW 双烧。新策略按「搬一次值不值」分档，**零搬数路径（融合 / 坍缩 direct）永不
受门**——它们不产生数据写。契约见 `include/ravenfs/ravenfs_juvenile.hpp`
`file_compact_opts_t`。

| 门 | 默认 | 判据 | 语义 |
|---|---|---|---|
| **门0** `--no-sparse-skip` 关 | 开（skip） | `size > Σ记录字节 + 1块取整余量` | 稀疏整文件零扰动——direct 无块级空洞（§9），压了也降不了 direct，纯烧写放大 |
| **门B** `--max-file-bytes` | 1 MiB | 真实尺寸 ≤ 上限 | 小文件无条件搬（文件数大头、字节零头：1.8T 实测 7,862 个断裂小文件合计仅 0.53 GB） |
| **门C** `--max-avg-run-bytes` | 1 MiB | 超门B者：`Σ记录字节/记录数 < 上限` | 平均物理连续段长 = 顺序读 seek 密度；段长已 ≥1 MiB 的大文件读近似顺序，重写不值（实测 124 个 / 94 GB 被此门拦下） |

两上限 `0` = 关门回退「全搬」旧行为；门0 是独立开关。报表计数：`gated=`（门B/C
拦截 run 数）、`门0 稀疏整文件跳过=`。

**最后一步（单 run → direct）**：稠密、单条整域的文件落 direct——压缩原语内已内联；
工具出口再做一次**显式收口**（`extent_tree_collapse_to_direct`，幂等），保证
「单 run 文件必为 direct」的不变式（`--no-direct` 可关掉坍缩，只做搬运）。

- **稀疏安全**：只搬真实数据量（Σ 记录长度），不为洞分配。
- **逐 run 尽力**：某 run 分配不到 / 超 `max_move_blocks` → 跳过该 run，其余照提。
- **崩溃安全**：先分配+拷新段 → 建新树（旧树只读）→ inode 提交 → 回收旧资产；
  提交前崩溃 = 旧态完好（新块/新树为孤儿），提交后崩溃 = 新态一致（旧资产孤儿），
  fsck 可收。绝不出现「指向未写数据的新根」。
- 边界防护：inode 索引 `< inode_count`；目录先序 visited 去重；文件 seen 去重；
  深度 / 叶链上限 guard。单文件失败不中断（计入 `失败=`）。

## 安全

- `--apply` **就地改写盘面**。务必：① `umount` 后再跑（ctor 内有
  `device_is_kernel_mounted` 防呆，已挂载 → `RC_ERR_BUSY` 拒挂）；② 有备份或已知
  可接受风险；③ 先 dry-run 复核。
- 工具动**元数据**（区段树节点 + inode 的 `data_root/direct_bit`、名字面 ctl/fr、
  全局 inode 面 pieces）与**数据物理位置**（被搬 run 的拷贝 + 旧块 free）；
  **洞不被物化、文件逻辑内容逐字节不变**。
- 幂等：修过的盘再跑，`拧水 0 片 / 搬迁=0`（碎裂 run 已收敛为单条）。
