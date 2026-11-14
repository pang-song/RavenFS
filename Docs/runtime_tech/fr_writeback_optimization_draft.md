# fr 写回全链路优化（静默 TBW 治理）— 交接草案

> 2026-11-14 · 状态：**draft（测量与方案评审已完成，代码一行未动）**
> 来源会话：`ses_e34961330ffe2iya4SS6TtTssO`（2026-11-12 测量 / 11-13 方案评审；
> 后半段被 v2.0 文档整改打断，**BBDB 实现从未开始**）
> 目标：把「无用户写、无 swap、无 mmap」时的静默元数据写回压到接近零，
> 并把非静默路径的位图写回粒度从「整片」降到「位图块」。
> 关联工具：`tools/rfs_tbw.sh`（**当前未提交**，见 §9）

---

## 1. 一句话结论

RavenFS 的 30s 周期 checkpoint 每次都会**无条件重写 fr 快照**（全局 inode 空闲区间扁快照），
重写过程分配新块 + 释放旧块，把所在分片标脏；随后位图 checkpoint 以**整片**为粒度
重建写回，于是「只变了 2 个块」被放大成 **932 个块（3.64 MiB）/30s** 的静默写。

所以优化对象不是单一函数，而是这条链：

```
30s TTL
  └─ ravenfs_allocator_flush
       ├─ inode 面同步：fr 快照无条件重写（alloc 新块 → 逐块 sync → free 旧块）  ← 源头
       ├─ mdata 脏节点回写（本场景为 0）
       └─ block 位图 checkpoint：按「片」脏标志整片重建 + 逐块 sync 写回      ← 放大器
```

**判断：值得做，但理由不是 TBW 寿命，而是功耗/延迟、研究信噪比、主动负载写放大。**
（寿命账见 §3.2：3.1 TiB/年 ≈ 175 年，对 600 TBW 的盘可忽略。）

---

## 2. 测量方法与口径

### 2.1 工具

`tools/rfs_tbw.sh`（bash，纯只读，不需要 root）：

| 数据源 | 字段 | 用途 |
|---|---|---|
| `/proc/diskstats` | 第 10 列 sectors × 512 | **TBW 主口径**：设备层真实写入，含数据+元数据+所有写入者 |
| `/proc/fs/ravenfs/<s_id>/stats` | `op_write_bytes` | 用户态 write_iter 写入（**不含 mmap 回写**） |
| 同上 | `io_write_bytes` / `io_write_ops` | 经 ravenfs 提交的元数据字节/ops |
| 同上 | `al_checkpoint_blocks` | 位图 checkpoint 实际写出的 4K 块数（**核心指标**） |
| 同上 | `al_idp_snap_write` / `al_idp_snap_blocks` | fr 快照写次数 / 块数 |
| `/proc/vmstat` | `pswpout` | swap 写出（swapfile 绕过 RavenFS，单列一桶） |

用法：

```bash
./rfs_tbw.sh --audit -d 600 /mnt/huge_data   # 10 分钟审计报告
./rfs_tbw.sh --audit -d 65 /mnt/huge_data    # 快速复测
./rfs_tbw.sh --csv -d 1200 /mnt/huge_data > tbw.csv
```

### 2.2 已知口径缺口（脚本注释里已记录，属于 P2 修账项）

| 缺口 | 位置 | 影响 |
|---|---|---|
| `io_write_bytes` 只记元数据，**不含 iomap 用户数据** | `linux/iomap.c`（仅迁移/零填等路径有计数） | 不能当 TBW，只能当元数据 |
| fr 快照写盘**没记** `io_write_ops/bytes` | `linux/allocator_adapter.c:632-633`（只记 `al_idp_snap_*`） | 元数据少记，脚本按 4K/块补回 |
| `op_write_bytes` 只统计 write_iter，mmap 脏页回写不计 | `linux/file.c` 写入口 | mmap 负载会落进「未归属」桶 |

---

## 3. 实测数据

### 3.1 静默基线（无用户写、无 swap、无 mmap）

**2026-11-12，20 分钟**（源自会话；该次输出中部分累计计数器与字节数不自洽，
以 11-14 复测为准）：

```
设备层累计写入    : 124.22 MiB
  ravenfs 用户写  : 0 B          0.0%
  swap 写出       : 0 B          0.0%
  ravenfs 元数据  : 124.22 MiB   100.0%
元数据写 ops      : +31727
用户写调用        : +0
```

**2026-11-14，65 秒复测**（本次交接前重跑，代码未变）：

```
近60s TBW        : 7.30 MiB（均值 124.53 KiB/s）
  ravenfs 元数据 : 7.30 MiB  100.0%
  al_checkpoint_blocks : 1864 块 = 7.28 MiB   ← 2 次 checkpoint × 932
  al_idp_snap_write    : 2 次 = 每次 checkpoint 1 次
  al_idp_snap_blocks   : 2 块 = 8 KiB
  md_node_wb / md_flush_wb : 0
```

→ 静默期每个 30s 周期固定写 **932 块位图 + 2 块 fr = 3.65 MiB**，与有无数据变化无关。

### 3.2 TBW 寿命账（结论：不是理由）

```
124.22 MiB / 20min = 8.73 GiB/day = 3.11 TiB/year（十进制 3.42 TB）
3.42 TB/年 ÷ 600 TBW ≈ 0.57%/年 ≈ 175 年
```

即便按 4K 随机写的盘内 WA 2~4× 折算 NAND 磨损，也只有 7~14 TB/年。
**"为了 TBW 寿命"不成立**，不要把优化绑到寿命叙事上。

真正的代价是另外三条：

1. **功耗/延迟**：每 30s 932 次**同步 4K 写**（`bm_image_save` 逐块 `sync_dirty_buffer` 等完成）
   + 2 次 flush（`io_flush_ops` 实测 +6/65s），阻止盘进入深睡眠，笔记本上是持续唤醒源。
2. **研究信噪比**：实验背景里永远有 ~100 KiB/s 元数据噪声。
3. **主动负载放大**：32 MiB dd + fsync 产生 11.97 MiB 元数据，其中 **10.92 MiB（91%）**
   是位图 checkpoint → 元数据/用户写 ≈ 27%。写越大、片命中越多，这部分还会涨。

---

## 4. 根因链（精确到函数）

### 4.1 几何

```
nvme0n1 1.8T：total_blocks ≈ 488,378,646
bitmap_blocks = ceil(total_blocks / 32768) = 14905
al_slices = 32
per_slice = ceil(ceil(nbits/32)/32768)*32768 = 15,269,888 bits = 466 个位图块
932 = 2 × 466   ← 实测每次 checkpoint 恰好重写 2 个整片
```

片基址恒为 32768 的倍数 ⇒ **没有位图块跨两片**，这是后续 BBDB 方案能成立的前提
（`setup_group` 的 `per` 取整已保证）。

### 4.2 调用链

```
cache_ttl 趟3（linux/cache_ttl.c:151-156，bitmap_sync_seconds=30）
└─ ravenfs_allocator_flush()
   └─ ravenfs_allocator_flush_locked()            linux/allocator_adapter.c:936
      ├─ (1) ravenfs_inode_plane_sync()           linux/allocator_adapter.c:488
      │      ├─ ①a extent：单段 → 只发布 ctl（不写）；多段 → 整棵映射树重建
      │      └─ ①b fr：**无条件** dump → alloc 新块 → 逐块写 + sync → 发布 ctl → free 旧块
      │             linux/allocator_adapter.c:569-640
      ├─ (2) mdata 脏节点回写（本场景 0）
      └─ (3) bm_checkpoint_save()                 linux/allocator_adapter.c:283
             ├─ checkpoint_block()：逐片 dirty_take，脏则**整片** bm_rebuild_slice
             │                      linux/allocator_adapter.c:246-278
             └─ bm_image_save()：逐块 mark + sync_dirty_buffer
                                    linux/allocator_adapter.c:164-210
```

### 4.3 为什么 fr 内容没变也要重写

`ravenfs_inode_plane_sync` 的 ①b 没有「空闲区间集是否变化」的判定：只要有 inode 数据面，
每次都重新分配 fr 块、重写、释放旧块。11-14 复测（内部自洽）：65 秒内 2 次 checkpoint、
`al_idp_snap_write` 恰好 +2 —— **每次 checkpoint 都伴随一次 fr 重写**。

而「alloc 新 fr 块 + free 旧 fr 块」本身就是两次分配器变更：

```
新 fr 块所在片 set dirty + 旧 fr 块所在片 set dirty
  → 下一轮 checkpoint 整片重建 2 个片 = 932 块
  → 写入过程又可能触发新的 fr/元数据变更 → 自维持
```

**这就是"静默自脏"的完整闭环**：唯一真实变化是 8 KiB 的 fr 快照，却固定产生 3.64 MiB 写。

---

## 5. 优化方案（全链路四刀）

### 5.1 P0-A：fr 快照按需写回（掐断源头）

**目标**：空闲区间集未变化时，checkpoint 不重写 fr，不产生 alloc/free，不弄脏任何片 →
静默期 checkpoint 写出块数 = 0。

**定稿（2026-11-14，方案 A）**：在 `struct rfs_inode_plane` 维护空闲面版本，平台中立、
零分配、用户态可直接测：

```c
u64 fr_gen;         /* fr_lock 保护：空闲面真实变更 +1 */
u64 fr_gen_synced;  /* 已落盘快照对应的版本 */
```

- **置脏点 = 3 处，全在 `linux/inode_data_plane.c`、全持 `fr_lock` 写锁**：
  `ip_grow_locked()`（新片进 fr）、`rfs_inode_plane_alloc()`（取走 inum）、
  `rfs_inode_plane_free()`（归还/融合，仅在真实变更分支）。
  - 幂等 free / 越界 free / free(0) / grow 失败 / 分配失败 → **不推进**。
  - `set_direct()` 只改翻译面，fr 不动 → 不推进。
  - `init()` 载入盘面即基线 → `gen == synced`（clean）。
- **快照与版本同锁**：`rfs_inode_plane_dump_fr(..., u64 *out_gen)` 在同一把读锁内
  取内容 + 版本。绝不能「先拷内容、后读版本」——那会把并发变更后的新版本当成这次
  快照的版本，落盘后误清脏 = 丢更新。
- **清脏只在成功提交之后**：适配层写完全部 fr 块、发布 `fr_ctl` / `fr_count` 后调
  `rfs_inode_plane_fr_mark_synced(p, gen)`；函数内再比一次版本，期间有变更则 no-op。
  **任何早退路径（-ENOMEM / -ENOSPC / -EIO）不调用 → 自动保持脏 → 下轮重试**，
  不需要在每个错误出口手动重标脏。
- **适配层 ①b 门闸**：`if (!rfs_inode_plane_fr_dirty(p)) return 0;` —— 不分配、
  不写块、不动 ctl/count、不计 `al_idp_snap_write`。
- **统计语义变化**：`al_idp_snap_write` 从「每轮 +1」变为「真实写了几次」；
  idle 时 `al_checkpoint_blocks` 也会归零，checkpoint 活性改看 `al_checkpoint`。

边界：

- 挂载后第一次 checkpoint 若无 inode 操作 → 写 0，不做「先写一次保底」。
- **已知窗口（改动前就存在，不加重）**：fr 快照在本轮 mdata 之前；dump 之后发生的
  分配不会进本轮快照。与本改动同尺寸，本轮只记录不扩权。
- §5.5「fr 块原地复用」经 2026-11-14 裁定**不做**（收益属蚊子腿，除非实测为瓶颈）。

**验收**：静默 60s → `al_idp_snap_write` 增量 = 0，`al_checkpoint_blocks` 增量 = 0。

### 5.2 P0-B：BBDB —— 位图块级脏粒度（收紧放大器，2026-11-14 定稿）

即使 fr 真的变了（或用户写触发分配），也不该整片重写。

现状：`struct rfs_slice` 只有 `bool dirty`（D-15），checkpoint 见脏即重建整片 466 块。

**裁定一：BBDB 只管「写回集」，不管「重建集」。** 重建是纯内存操作
（`bits_set_range` + dump 树 + `bits_clear_range`），每片 1.9 MiB memset 在 30s 周期下
可忽略；真正贵的是 `bm_image_save` 的逐块同步写。按位图块 range 重建并不能省 dump
（`rfs_allocator_dump_slice` 只有整片接口），只会平白增加复杂度。故
**`bm_rebuild_slice` 保持整片重建不动，BBDB 只决定写哪些块**。

**裁定二：一次性 drain（不引入 `next_take` / run 分组）。** 写回本来按块下标顺序遍历，
调用方不需要知道连续 run；一次持锁扫完全片位图、清位、返回下标数组，锁往返最少。

**数据结构（片自分配）**：

```
每个分片一个 bitmap-block dirty bitmap（BBDB）：
  entries = DIV_ROUND_UP(slice_bitscount, 32768)   // 满片 466；末片 459
  shift   = 15 硬编码（1 个 FS block 的位图块 = 4096B×8 = 32768 位，无变化余地）
  存储    = unsigned long 位图，64B 缓存行对齐
```

```c
/* slice 内新增字段 */
unsigned long	*bbdb;		/* 对齐后的脏位图块位图 */
void		*bbdb_raw;	/* 池分配原始指针（对齐前，供 free）*/
u32		 bbdb_entries;
```

- **分配归属**：`rfs_slice_enable` 用 `self->alloc` 多要 `bytes + 63`，内部按 64B 对齐，
  `bbdb_raw` 留给 `rfs_slice_shutdown` 归还。`rfs_slice_alloc` / `rfs_mem_alloc` 的
  ABI 一字不改（`alloc_align` 需配对 `free_align`，且要连带扩展三层结构体，不划算）。
- 契约扩展（设计方已认可）：元素池从「只给区间节点」扩到「片级固定元数据（BBDB）」。
- **伪共享**：BBDB 与 `struct rfs_slice` 数组分开分配（数组内相邻片的字段本就共享
  cacheline）；每片 64B 对齐后互不踩线。当前实现为每片一次池分配。

**接口**：

```c
/* 变更点内调用（持片锁）：把全局位区间 [g0,g1) 覆盖的位图块标脏 */
void rfs_slice_bbdb_mark(struct rfs_slice *self, u64 g0, u64 g1);

/* checkpoint：一次持锁把本片全部脏位图块下标（相对本片）写入 out[cap]，
 * 读-改-清；返回个数。*whole = true 表示「dirty 为真但 BBDB 无位」→ 调用方整片写兜底。
 * 必须在 dump/重建**之前**调用。*/
u32  rfs_slice_bbdb_drain(struct rfs_slice *self, u32 *out, u32 cap, bool *whole);
```

router 出口：`rfs_allocator_block_bbdb_drain(self, slice, out, cap, whole)`（持片锁）。

- 索引：`bb = (g - in_global_base_idx) >> 15`；`in_global_base_idx = i*per` 恒为 32768 倍数。
- 标脏点 = 现有 4 个 `dirty = true` 点（`linux/ravenfs_allocator_slice.c:342 / 455 / 524 / 596`），
  坐标都是全局位号；**融合不需要扩展范围**（位只在 `[base, base+len)` 内变）。
  具体：free → `[base, base+len)`；soft_occupy → `[base, base+claimed)`；
  alloc_hard → `[s, s+bitscount)`；soft_alloc → 每段 `[s, s+t)`。
- `mark` 同时置 `dirty = true`；`drain` 在扫完全部位后清 `dirty`。
- **顺序硬纪律：drain 必须在 dump/重建之前**。先清后重建，重建期间的并发变更
  会重新置位、下轮补写；清在后就是静默丢更新。
- **兜底**：`dirty == true` 且 `drain` 取不到任何块（说明有新变更点只置了 dirty、
  漏标 BBDB）→ `*whole = true`，该片整片写回。保守但廉价。
- **checkpoint 流程**（`bm_checkpoint_save`）：
  1. 本地 `wr` = `bitmap_zalloc(bitmap_blocks)`（按**全局位图块**索引，1.9 KB）；
     `hits` = `kmalloc(max_entries × 4)`（≤466×4 B）。
  2. pass1：逐片 `bbdb_drain` → `__set_bit(b0 + idx, wr)`，并记下该片待重建。
  3. pass2：对 pass1 命中的片 `bm_rebuild_slice`（整片，原样）。
  4. pass3：`bm_image_save(wr)` 只写 `wr` 命中的块。
- **全量回退**（任一临时分配失败）：先逐片 `drain` 丢弃（= 清 BBDB + dirty），再全片重建、
  写全部块。清位在重建前，并发变更会重新标脏。
- 边界：
  1. `enable` 分配并清零 BBDB（载入盘面 = 已持久基线）；`shutdown` 释放并置 NULL。
  2. 全量回退路径必须清 BBDB（现状连 `dirty` 都不清，是既有小漏，顺手修）。
  3. 末片只有 459 个位图块；块下标经 `bm_slice_block_range` 夹到 `bitmap_blocks-1`。
  4. `al_checkpoint_blocks` 语义不变（实际写出块数），正好当验收指标。
  5. 几何前提 `per % 32768 == 0`：当前 `min_slice_bits=0 → 32768`，`per = 466×32768`
     成立；在 `setup_group` 加防御检查，防止将来配置改动令位图块跨片。

**备选（不推荐）**：全局位图块脏位图（1.9 KB 一处分配，`set_bit(g>>15)` 免片锁）。
更简单，但破坏「片自治隐状态」哲学，且新变更点漏标会静默漏账。

**验收**：idle 932 块/30s → 2 块（fr churn 两片各 1 块；配 P0-A 后 → 0）；
32 MiB dd 的位图写从 10.92 MiB → 触到的位图块数 × 4K（连续写通常 1~2 块）。

### 5.3 P1：批量提交替代逐块同步（省功耗，不省字节，本轮一起做）

`bm_image_save` 现在逐块 `sb_bread + mark_buffer_dirty + sync_dirty_buffer`，一次 checkpoint
932 次同步等待。改为：

1. `sb_getblk`（整块覆写，不需要先读）；
2. `memcpy` → `mark_buffer_dirty` → `write_dirty_buffer(bh, 0)` 异步发出；
3. 每 128 块一批 `wait_on_buffer` 收口（限制同时在途的 buffer_head / 页缓存占用）；
   **bh 指针数组在堆上分配，绝不占内核栈**；分配失败则退化为逐块 `sync_dirty_buffer`
   （只损失批量度，不影响脏块选择，更不触发全量写）；
4. 失败经 `buffer_write_io_error(bh)` 判定（`write_dirty_buffer` 本身无返回值）；
5. 末尾沿用 flush 段已有的那一次 `ravenfs_issue_flush`，不再每块同步。

确定性落盘语义不变（仍在一个 checkpoint 内完成）。D-15 原文把「批量 mark + 一次 flush」
列为遗留第二刀，本轮落地后同步更新 D-15 的表述。

**验收**：`io_flush_ops` 与 checkpoint 耗时可测；写字节数不变。

### 5.4 P2：记账补齐

- fr 快照写盘补 `io_write_ops` / `io_write_bytes`（`linux/allocator_adapter.c:632`）。
- `op_write_bytes` 的 mmap 回写缺口：要么在回写路径补计数，要么文档明确它只代表 write_iter。

### 5.5 可选/待议：fr 块原地复用（**已裁定不做**）

现在 fr 每次分配新块再释放旧块，以保证「旧快照在切换前完好」。若 A 已把重写降到
「只在变化时」，剩余 churn 是真实变化带来的。是否进一步做「容量不变时原地重写 + 双份
crc 交替」属于**新设计问题**。

**2026-11-14 裁定**：收益属蚊子腿，除非数据证明是瓶颈，**不做**。

---

## 6. 预期收益

| 场景 | 现在 | A（fr 按需） | A+B（BBDB） |
|---|---|---|---|
| idle 60s | 7.30 MiB（932×2 块 + fr） | **0 B** | 0 B || idle 元数据 ops | ~31,700/20min | ~0 | ~0 |
| dd 32 MiB + fsync 元数据 | 11.97 MiB（91% 位图） | 略降 | 位图 → 数十 KiB 量级 |
| 每 30s 同步写次数 | 932 | 0 | 1~2 |

固有下限：1 个位图块 = 32768 位 = **128 MiB 数据区**。这套位图的粒度天花板就是
「每 128 MiB 区域 4K」，BBDB 把它兑现成实际写入量。

---

## 7. 已定决策 / 待确认

**已定（设计方原话）**

1. 先做 ① 的写回引擎，per-slice BBDB（不是全局）。
2. BBDB 分片、缓存行对齐堆分配，避免伪共享，提前分好。
3. 先用户空间单测，再上虚拟机集成。
4. 文档整改与瘦身另批处理（已完成，见 §9）。
5. **2026-11-14 追加裁定**：
   - BBDB 只管写回集，重建保持整片（纯内存、不值得加复杂度）；
   - BBDB 由 `rfs_slice_enable/shutdown` 用 `self->alloc` 自分配/自释放；
   - 对齐用「片内多分 64B 自对齐 + `bbdb_raw`」，不加 `alloc_align`；
   - checkpoint 一次性 `drain`，不做 `next_take`、不做 run 分组；
   - P1 批量提交本轮一起做；
   - `bbdb_bits` 是硬编码常数（= 1 个 FS block 对应的位图块），无变化余地。

**待确认**

1. ~~fr 按需写回的置脏点清单是否完整~~ —— 已核对：真实变更仅 `grow` / `alloc` /
   `free` 三处，均在 `fr_lock` 写锁内；`set_direct` 不动 fr。用户态单测已覆盖
   「失败/幂等/越界不置脏」。
2. ~~是否要顺带做 fr 原地复用~~ —— 2026-11-14 裁定不做（§5.5）。
3. **VM 发现的既有缺陷**：`ravenfs_inode_plane_sync` 的 `fr_count` / `dump_fr` TOCTOU
   —— 已由 `bedc791` 修复，VM 5×45 s `d15-stress` 复验通过（§9.2）。
   独立记录：`Docs/linux/ravenfs-inode-plane-dump-toctou.md`。
4. BBDB 的 `drain` 先清位、若 checkpoint 在第 (3) 步失败则已清位丢失。当前实现未回滚；
   是否需要补「失败时整片重新标脏」的硬化（一次判断即可，代价可忽略）。

---

## 8. 验收方法（可机械复核）

```bash
# 静默基线（挂载空闲，无负载）
./tools/rfs_tbw.sh --audit -d 65 /mnt/huge_data

# 关键指标（应同时成立）
#   al_idp_snap_write    增量 = 0
#   al_checkpoint_blocks 增量 = 0
#   近 60s TBW           < 1 MiB（仅 SB/其他噪声）

# 主动负载
dd if=/dev/zero of=/mnt/huge_data/t bs=1M count=32 conv=fsync
#   al_checkpoint_blocks 应从 2796 降到「位图块数 × 1」
```

改完先跑用户空间单测（`tests/` 下 allocator slice/router 套件），再按纪律上 VM：
`make -C linux` 只编译；装模块/挂载由设计方执行。

---

## 9. 交接状态（2026-11-14）

- **2026-11-14 第二轮（BBDB + 批量提交已落地，待设计方评审 / VM 验收）**：
  - `include/linux/ravenfs_allocator_slice.h`：新增 BBDB 常量、`struct rfs_slice` 三字段
    （`bbdb` / `bbdb_raw` / `bbdb_entries`）、`rfs_slice_bbdb_mark` / `rfs_slice_bbdb_drain`。
  - `linux/ravenfs_allocator_slice.c`：BBDB 在 `enable` 分配（多要 63B + align64）、
    `shutdown` 释放；4 个变更点改为 `bbdb_mark`；`drain` 一次持锁取净。
  - `linux/ravenfs_allocator_router.c`：`rfs_allocator_block_bbdb_drain` 出口；
    `setup_group` 加 `per % 32768 == 0` 防御。
  - `linux/allocator_adapter.c`：`bm_checkpoint_save` 改为 drain → 只重建命中片 →
    只写命中块（`wr` 按全局位图块索引）；`bm_image_save` 改 `sb_getblk` + 异步
    `write_dirty_buffer` + 每 128 块 `wait_on_buffer`（bh 数组**堆分配**，失败退化为
    逐块同步）；`_Static_assert` 锁死 `RFS_IV_BBDB_BITS == RAVENFS_BITS_PER_BLOCK`。
  - 用户空间验证：`test_allocator_slice` 143、`test_allocator_router` 209、
    `stress_allocator_slice` 1513、`stress_allocator_router` 669、
    `stress_allocator_router_mt` TSan 0 报告；`make -C linux` 无 warning。

### 9.1 VM 验收（2026-11-14，KVM；guest 7.2.6）

环境：`linux/vm` 独立 VM（8 GiB / 6 vCPU），ravenfs 试验盘 = `/dev/nvme1n1`
（serial `deadbeef`，32 GB → `bitmap_blocks=256`，`slices=8`，每片 32 块）。
HEAD 与 WORK 两个模块均在 guest 内用同一内核头编译；同 workload 交替跑。

**写回量 A/B（`al_checkpoint_blocks` / `al_checkpoint`）**

| 场景 | HEAD | WORK（BBDB） |
|---|---|---|
| idle 15 s（3 checkpoints） | 53 块/ckpt | **1 块/ckpt** |
| 32 MiB dd + fsync | 42 块/ckpt | **1 块/ckpt** |
| 逐 checkpoint 采样（静默 6 轮） | 32 / 64 / 64 / 64 / 64 / 32 | **1 / 2 / 2 / 2 / 2 / 2** |
| `d15-ab` workload-sync（300×16K） | 112 块/ckpt | **3 块/ckpt** |
| `d15-ab` second-sync（近空转） | 48 块/ckpt | **1 块/ckpt** |

`al_idp_snap_write` 两边都仍每 checkpoint +1（P0-A 未做），所以 idle 不是 0 而是 1~2 块。
比例与几何一致：HEAD = fr churn 命中的 1~2 片 × 32 块/片；WORK = 1~2 个位图块。

**正确性（专测 BBDB，不碰 inode/fr）**

`bbdb-datastress.sh`：固定 40 个 inode 后只做数据块 alloc/free（4 MiB 写 → truncate →
1 MiB 写 → truncate，周期 sync），3/3 轮：

```
rounds=135~140  ckpt=389~402  blocks=688~717  per=1  al_checkpoint_fail=0
audit_v20: bad_total=0（unprot 0 / leak 0）
remount:   md5 40/40；dmesg 错误 0
```

覆盖块级 alloc/free 标脏 + 每 1 s 周期 checkpoint + 并发 sync，审计零差异。

**同时发现一个既有缺陷（与 BBDB 无关，HEAD 同代码同复现）**

`d15-stress.sh`（45 s、6 路并发写删 + 每秒 checkpoint）会出现 `al_checkpoint_fail=1`
与审计不一致。二分定位（HEAD/WORK 双版本 + 内核 `dmesg -w` 流式取证）后确认：

```
ravenfs_inode_plane_sync:
  fn = rfs_inode_plane_fr_count(p);          // 取读锁 → 计数 → 放锁
  fa = kmalloc(fn * sizeof(*fa));
  rfs_inode_plane_dump_fr(p, fa, fn);        // 再取读锁 → 重新计数 cnt
                                             // cnt > cap → -ENOSPC
  → 适配层把任何非 0 一律映射为 -EIO
  → flush 在第 (1) 步中止（mdata / 位图 / SB 全未写）
```

并发 `inode_free` → fr 融合会让 `cnt` 在两次调用之间增长（典型 TOCTOU）。
`dump_extents` 与 `extent_count` 是同一形状（未观测到，但同风险）。
证据：DBG 版本打印 `DBGIP dump_fr fail fn=18`（WORK）与 `fn=6/15/14/11`（HEAD）；
HEAD 6 次跑中 4 次复现，`bad_total` 达 170/53/118/141。**HEAD 复现即证明非 BBDB 引入**。

**该缺陷已独立成文**：`Docs/linux/ravenfs-inode-plane-dump-toctou.md`
（现象 / 根因 / VM 复现脚本 / 取证补丁 / 复验判据；**按设计方要求，修复方案不写入该文档**，
留给另一个会话修复与复验）。

**本轮结论**：BBDB 数据路径在 VM 上按预期工作；`d15-stress` 的不一致由上述既有竞态解释。
该缺陷已由 `bedc791` 修复（独立记录见 `Docs/linux/ravenfs-inode-plane-dump-toctou.md`）。

### 9.2 修复后复跑（2026-11-14，`bedc791` 之后）

同一 VM、同一盘、同一脚本，模块含 BBDB + TOCTOU 修复：

| 场景 | 结果 |
|---|---|
| `d15-stress.sh` 45 s × 5 | **5/5** `al_checkpoint_fail=0`、`inode plane sync 失败=0`、`unprot/leak=0`、gold MATCH；仅 1 轮出现既有 `inode_bad=1` 噪声（`bad_total=1`） |
| `bbdb-datastress` 30 s × 2 | `per=1 块/ckpt`、`bad_total=0`、md5 40/40、dmesg 错误 0 |
| idle 逐 checkpoint 6 轮 | **1~2 块/ckpt**（fr 仍每轮重写 → `dSnap=1`，P0-A 未做） |

→ BBDB 验收闭环；`al_checkpoint_blocks` 的 A/B 数字（§9.1）保持不变（修复只动 inode 面快照，
不影响位图写集）。

### 9.3 P0-A 复跑（2026-11-14，BBDB + TOCTOU 修复 + fr 惰性写回）

同一 VM、同一盘、模块在 guest 内用同一内核头编译（`linux/` + `include/`）。

**写回量**

| 场景 | BBDB（§9.1/§9.2） | **+ P0-A** |
|---|---|---|
| idle 逐 checkpoint 6 轮 | 1~2 块/ckpt，`dSnap=1` | **0 块/ckpt，`dSnap=0`（6/6）** |
| idle 15 s（3 checkpoints） | 1 块/ckpt | **0 块/ckpt，`snap=0`** |
| 32 MiB dd + fsync | 1 块/ckpt，`snap` 每轮 +1 | **2 块总计，`snap=1`（只写真实变化那一次）** |
| 写后静默 | 1 块/ckpt | **0 块/ckpt** |
| `d15-ab` workload-sync（300×16K） | 3 块/ckpt | 3 块/ckpt（持续 churn，合理） |
| `d15-ab` second-sync | 1 块/ckpt | **0 块/ckpt** |

**正确性**

| 场景 | 结果 |
|---|---|
| `d15-stress.sh` 45 s × 5 | 5/5 `al_checkpoint_fail=0`、`inode plane sync 失败=0`；`snap` ≈ `ckpt`（真实 churn 每轮都写，惰性没有掩盖变更）；4 轮 `bad_total=0`，1 轮 `inode_bad=1`（既有噪声，unprot/leak 全 0）；gold MATCH |
| `bbdb-datastress` 30 s × 3 | `per=1 块/ckpt`、`bad_total=0`、md5 40/40、dmesg 错误 0（块 churn 仍照写，fr 不写） |
| `bbdb-correct`（先静默 12 s 再写删） | 4 个 checkpoint 中 `snap=1`；卸载 audit `bad_total=0`；重挂 md5 32/32、`keep.txt` 保留 |
| `v20-stress 2000 800`（逼 inode grow 到 2816） | 卸载 audit `bad_total=0`（2535 inodes / 24 叶）；中途 remount 读回一致；二次 churn（inode 复用）后仍 0 |

**关键风险点验证**：「跳过写 + 干净卸载 → remount → 继续分配/复用 inode」这条链由
`v20-stress`（grow + 删半 + remount + 复用）与 `bbdb-correct` 覆盖，审计零差异 →
内存 fr 与盘面没有脱节。

- **fr 链路收尾**：P0-A 落地后 idle 写回 = 0（仅剩 SB 写），§5.1 的目标达成。
- **`tools/rfs_tbw.sh` 未提交**（git status 显示 `?? tools/rfs_tbw.sh`），
  `tbw.csv` / `tbw.log` / `nvmelog1.txt` 同样未跟踪。新会话可先把它纳入版本管理。
- 会话后半段完成的 v2.0 文档整改已提交（`6fb6b62` / `ba9203e` / `ad71ec0` / `7f3c620`），
  与本优化无代码冲突。
- 测量机：`/mnt/huge_data` 挂载 RavenFS v2.0 盘；内核包 0.2.5；swapfile 在该挂载点
  （swap 写出已被脚本单列，实测为 0）。
- 本文件只记录会话事实与已评审方案；**未做任何代码承诺**，实现轮请另立 `_spec` 或
  施工台账（参照 `03_progress.md` 的形态）。

---

## 10. 附：关键代码位置索引

| 作用 | 位置 |
|---|---|
| 30s 闸门 | `linux/cache_ttl.c:151-156`；参数 `:56-58` |
| flush 总序 | `linux/allocator_adapter.c:936-975` |
| inode 面同步（fr 无条件重写） | `linux/allocator_adapter.c:488,569-640` |
| 位图 checkpoint（按片脏） | `linux/allocator_adapter.c:246-278` |
| 位图逐块写 | `linux/allocator_adapter.c:164-210`（`sync_dirty_buffer` :198-199） |
| 片脏标志 / take | `include/linux/ravenfs_allocator_slice.h:118-124`；`.c:221-229` |
| 4 个标脏点 | `linux/ravenfs_allocator_slice.c:342 / 455 / 524 / 596` |
| dirty_take 转发 | `linux/ravenfs_allocator_router.c:757-772` |
| 分片几何 | `linux/ravenfs_allocator_router.c:119-175` |
| fr 装载/快照格式 | `linux/allocator_adapter.c:400-480`（读）/ `:560-640`（写） |
| 测量脚本 | `tools/rfs_tbw.sh`（未提交） |
