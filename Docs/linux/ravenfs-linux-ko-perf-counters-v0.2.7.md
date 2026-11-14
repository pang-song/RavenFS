# RavenFS Linux KO · v0.2.7 性能计数器

> **版本绑定**：本文对应 **DKMS 包 `ravenfs-dkms` v0.2.7**（`linux/PKGBUILD: pkgver=0.2.7`，2026-11-14）。
> **核准基准**：工作树 `linux/super.c` 的两张名字表（构建期 `BUILD_BUG_ON` 自守；
> 包内快照由 `linux/PKGBUILD` 的 `package()` 在打包时从工作树拷贝）。
> **版本纪律**：计数器字段数/口径会随版本演进；**v0.2.7 之后的变化不在此文回写**，
> 升级时另立同族版本文件（`-vX.Y.Z.md`），历史差异只登记在附录 A。
> **v0.2.7 主题**：TBW 写入三分账（元数据 / 数据块 / 零填）。**仅改计数口径，
> 不改写路径行为**（零填/增长逻辑与 v0.2.6 相同，只是不再混入元数据桶）。
>
> 出口：`/proc/fs/ravenfs/<s_id>/stats`（0444，人人可读，D-11 公开面，含计数段 + `# state` gauge 段）
> + debugfs `/sys/kernel/debug/ravenfs/<s_id>/stats`（内部探针，debugfs 挂载点通常 0700）。
> 二者共用 `ravenfs_stats_show`（`linux/super.c`）。
>
> 修订：2026-10-06 初版（v0.2.0 重设计）· 2026-11-13 按 v0.2.5 核准 · 2026-11-14 升 v0.2.7（三分账）。

## 0. 为什么要重设计

旧 v0.1.2/v0.1.3 计数器绑定「固定 inode 数组 + inode 位图 + 名字堆」的运行时：

- `nh_*`（6，名字堆）—— 名字堆已删，**死组**。
- `ic_*`（9，inode 行缓存）—— 行缓存已删（v2.0 InodeSession 走 mdata 片），多数字段**死**。
- `ext_*`（7）—— extent 机械现服务**三族**树（文件/名字面映射/inode 面映射），单组**串味**。
- 新面（名字数据面、全局 inode 数据面）**无任何计数器**。

## 1. 结构（两段 + state）

| 段 | 位置 | 字段数 | 上报方式 |
|---|---|---|---|
| 主 stats | `struct ravenfs_sb_stats`（`sbi->stats`） | **115** | `RFS_STAT_INC/ADD(sb, field)` 直写 atomic64 |
| al_ 段 | `struct ravenfs_al_stats`（`sbi->al`），下标 = `enum rfs_al_stat` | **50** | 平台中立模块经注入 `struct rfs_stat_hook` 上报；宿主 shim 累加 |
| state 段 | 同一 seq_file 的 `# state` 子段 | 2（gauge，非累计） | `shutdown`、`md_idle_ms` 现算输出 |

`BUILD_BUG_ON(sizeof == ARRAY_SIZE(names)*8)` + `AL_STAT_COUNT == ARRAY_SIZE(al_names)` 三处自守。
**增删字段须同改：结构 + 名字表（`linux/super.c`）+ 枚举（al_）**；
跨版本核对请用 §6 的机械命令，不要手抄数字。

## 2. 主 stats 分组（115）

| 组 | 前缀 | 数量 | 变更 |
|---|---|---|---|
| A VFS 操作 | `op_` | 26 | 不变 |
| B inode 会话 | `ic_` | **7** | **重设**（原行缓存 9 → v2.0 InodeSession） |
| C mdata 片缓存 | `md_` | **26** | 扩到 god `mdp_stat` 全量对位；含 ko 独有 `md_drop`、`md_idle_squeeze` |
| D TTL | `ttl_` | 2 | 不变 |
| E 块设备 IO | `io_` | **9** | **+io_data_write_*/io_zero_write_***（v0.2.7 三分账） |
| G extent | `ext_` | **9** | **+ext_nd_ops/ext_idp_ops**（三族消歧） |
| H 目录 | `dir_` | 3 | 不变 |
| I xattr/ACL | `xa_` | 10 | 不变（`xa_*` 8 + `acl_*` 2） |
| J 错误健康 | `err_` | 6 | 不变 |
| K 生命周期 | `life_` | 4 | 不变 |
| L 名字堆 | `nh_` | **0** | **退役**（无字段、无埋点） |
| M 名字数据面 | `nd_` | **13** | **新增** |

**写入三分账（v0.2.7，`io_` 组）**——三者互斥，合计 + fr 快照 = 本模块提交给块层的全部写：

| 字段 | 含义 | 加计点 |
|---|---|---|
| `io_write_ops` / `io_write_bytes` | **纯元数据**块写（4K/次） | mdata 行回写、位图 checkpoint、SB、dentry/名字面直写、xattr、inode 面压实 |
| `io_data_write_ops` / `io_data_write_bytes` | **文件数据块**提交 | `ravenfs_writeback_range`（buffered+mmap 写回，唯一覆盖 mmap 的点）· DIO `end_io` · 迁移物化 |
| `io_zero_write_ops` / `io_zero_write_bytes` | **零填** | direct 增长段 / 占位洞 / 尾块 / DIO 失败回滚 |

设备层闭合式：`设备写 ≈ io_data + io_zero + io_write + al_idp_snap_blocks×4K + swap + 其他`。
`op_write_bytes` 仍是 **syscall 载荷**口径（write() 入参字节，不含 mmap），只作放大分母，不再当"数据桶"。
v0.2.6 及以前 `io_write_bytes` 混入零填、且数据回写（尤其 mmap）无任何计数器 —— 对比旧数据须扣除。

**B `ic_`（v2.0 InodeSession，经数据面 + mdata）**：
`ic_get`（session_get 成功）· `ic_get_err`（无 sbi/alloc、超容量、kzalloc 失败）·
`ic_locate_err`（inode 面翻译失败）· `ic_dirty`（标脏）· `ic_evict`（inode_reclaim）·
`ic_flush`（inode_flush）· `ic_err`（mdata 等内部错）。

**M `nd_`（v1.3 名字数据面）**：
`nd_resolve` · `nd_map_append`（direct→tree 物化/尾插）· `nd_grow`（增 8K 片）·
`nd_alloc` · `nd_free` · `nd_read` · `nd_write` · `nd_release`（目录销毁全量回收）·
`nd_reclaim`（映射树数据片归还）· `nd_fr_inline`（inline 态 fr 操作）·
`nd_fr_tree`（tree 态 fr 操作）· `nd_fr_split`（fr 叶/内分裂）· `nd_fr_retire`（空叶退役）。

### 2.1 `# state` 段（gauge，不是累计计数器）

| 字段 | 含义 |
|---|---|
| `shutdown` | 内部停机标志（0/1）；1 = 已 force-shutdown，后续操作返 `-EIO`，需 umount 重挂 |
| `md_idle_ms` | 距最近一次 mdata get/put/mark_dirty 的毫秒数（看空闲强淘汰阈值 `idle_squeeze_seconds`） |

## 3. al_ 段分组（50）

| 段 | 数量 | 变更 |
|---|---|---|
| A 装配/生命周期 | 5 | 不变 |
| B block 组顶层 | 9 | 不变 |
| C inode 组顶层 | 3 | 不变（`al_ino_alloc_ok/fail/free_calls`，路由顶层） |
| D 片内双树 | 8 | 不变 |
| E 融合 | 3 | 不变 |
| F 路由/跨片 | 3 | 不变 |
| G checkpoint/元素池 | 5 | 不变 |
| **H inode 数据面** | **14** | **新增 + 压实 3 项** |

**H `al_idp_*`（v2.0 全局 inode 数据面）**：
`locate_ok` / `locate_fail`（翻译）· `free`（释放，含融合后计数）· `grow` / `grow_pieces`
（增片：次数 / 片数）· `fr_merge`（空闲区间融合）· `tree_dump`（同步 dump 映射）·
`tree_build`（映射树 bulk build）· `snap_write` / `snap_read`（扁 fr 快照写/读）·
`snap_blocks`（快照写块数）· `compact_ok` / `compact_fail` / `compact_pieces`
（挂载期 inode 面压实：成功 / 失败 / 搬迁片数）。

## 4. 接线

```
内核模块（有 sb）        RFS_STAT_INC/ADD(sb, nd_*)   ─┐
平台中立 fr 模块          rfs_ndfr_ctx.stat (hook)      │
  └ name_data_plane.c 宿主 shim: inc -> RFS_STAT_ADD(   ├─► struct ravenfs_sb_stats (主)
        sb, nd_fr_*, delta)（按 enum rfs_ndfr_stat switch）│
inode 数据面 (plane)      owner_->stat (hook, owner=rfs_allocator) ─► struct ravenfs_al_stats (al_)
  └ allocator_adapter.c   RFS_AL_INC(sb, al_idp_*)     ─┘
extent_write.c            rfs_ext_kind_stat(sb, kind): FILE 只计 ext_*，
                          NAMEDATA/INODE 追加 ext_nd_ops/ext_idp_ops
```
纪律（承 P1/P2）：打点只 `atomic64_add`、**不参与控制流**、零分配零 I/O、可持锁；
未注入 hook = no-op（用户态压测 / fr 单测用 `RFS_STAT_HOOK_NULL`）。

## 5. guest 实测（2026-10-06 迁移轮，v0.2.0 时点）

500 短名 + 500 长名 + 删半后取增量（节选）：
```
ic_get            1 -> 13770      md_hit          0 -> 22656
ext_lookup        0 -> 650        ext_nd_ops      0 -> 654
nd_resolve        0 -> 832        nd_alloc        0 -> 500
nd_write          0 -> 500        nd_read         0 -> 332
nd_grow           0 -> 2          nd_map_append   0 -> 2
nd_fr_inline      0 -> 510        nd_fr_tree      0 -> 159
al_idp_locate_ok  1 -> 13770      al_idp_free     0 -> 416
al_idp_snap_write 0 -> 2          al_idp_snap_blocks 0 -> 4
```
33 个新字段全数出现并随负载跳动；同轮 `audit_v20 bad_total=0`（打点零行为变化）。
（`al_idp_grow`/`ext_idp_ops` 未动：本轮 500 文件未触 inode 面 grow / inode 映射树保持 direct。）

> 上表是 **v0.2.0 时点**的历史实测；现行 v0.2.5 的字段全集以 §6 命令输出为准。

## 6. 机械复核（v0.2.7）

```sh
# 主 stats 字段数（工作树 / 包内源码应一致）
awk '/static const char \*const ravenfs_stat_names\[\]/,/^};/' linux/super.c \
  | grep -o '"[a-z_0-9]*"' | wc -l  # 115（注意：grep -c 数行，会得到 34）
awk '/static const char \*const ravenfs_al_stat_names\[\]/,/^};/' linux/super.c \
  | grep -o '"[a-z_0-9]*"' | wc -l  # 50

# 与包内快照对拍（打包时由 package() 从工作树拷贝，构建产物目录 gitignore）
diff <(awk '/ravenfs_stat_names\[\]/,/^};/' linux/super.c) \
     <(awk '/ravenfs_stat_names\[\]/,/^};/' \
       linux/pkg/ravenfs-dkms/usr/src/ravenfs-0.2.7/linux/super.c)

# 现场计数（167 = 115 主 + 50 al + 2 state）
awk '!/^#/ && NF==2 {print $1}' /proc/fs/ravenfs/nvme0n1/stats | wc -l
```

## 附录 A · 版本演进对照（仅登记差异，不回写正文）

| 落点 | commit / 日期 | 主 stats | al_ | 关键变化 |
|---|---|---|---|---|
| v0.2.0 | `6867fe2` 2026-10-06 | 93 | 47 | 计数器重设计落点；`md_`=8、`al_idp_`=11 |
| v0.2.x | `a5f6e13` 2026-10-12 | 93 | 50 | +3 `al_idp_compact_*`（挂载期 inode 面压实） |
| v0.2.x | `195be18` 2026-10-17 | 110 | 50 | `md_` 8→25（mdata core 重写接线） |
| v0.2.3 起 | `96b6bce` 2026-10-26 | 111 | 50 | +`md_idle_squeeze`（空闲强淘汰） |
| v0.2.5 | `7de532a` 2026-11-06 | 111 | 50 | 字段数未变；包内源码核准 |
| **v0.2.7（本文）** | 2026-11-14 | **115** | **50** | **+4 `io_data_*`/`io_zero_*`；`io_write_*` 收敛为纯元数据（行为不变）** |

> `pkgver` 只在发布 commit 升号（PKGBUILD 不会每个代码 commit 都改），故按 commit 精确锚定，不按包名推断。
