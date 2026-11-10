# tools/rfs_fsck — RavenFS 离线泄漏回收器（fsck 的「修复」半边）

**判定**归 `audit`（独立校验器，只读、不链上帝类）；**修复**归本工具（基于上帝类
二次开发，与 `rfs_compact` 同一套离线工具纪律）。两者共用一份 DFS 可达性结论：

```
位图亮 ∧ DFS 不可达  = 疑似泄露（孤儿块）
inode 已分配 ∧ 不可达 = 孤儿 inode
```

泄露块的典型来源是**崩溃窗口**：`位图亮灯 → 数据落盘 → inode 字段翻转` 的
提交点之前掉电（`Docs/disk_layout_v2.0.md` §9 明确「崩溃窗口 = 孤儿块，fsck 回收」）。
没有任何元数据引用它们，置空闲是安全的。

## 构建

```sh
cmake --build ../../build_v20 --target ravenfs_juvenile   # 确保 god 静态库在
make                                                        # → ./rfs_fsck
```

## 用法

```sh
sudo umount /mnt/huge_data                       # 内核必须先不可见
sudo ./rfs_fsck /dev/nvme0n1                     # DRY-RUN（只读挂载，只报告）
sudo ./rfs_fsck /dev/nvme0n1 --apply             # 回收 + 落盘 + 复验
sudo ./rfs_fsck /dev/nvme0n1 --apply --no-verify # 不复验
sudo ./rfs_fsck /dev/nvme0n1 --apply --no-inodes # 只回收块，不动孤儿 inode
sudo ./rfs_fsck /dev/nvme0n1 --apply --force     # 结构面有坏也回收（危险）
```

## 流水（两阶段挂载 = 判定零写盘）

```
① 判定（只读挂载）
     audit_dfs_root → 泄露块区间（升序合并）+ 孤儿 inode 清单
② 结构面守门
     btree / inode / namedata / inodeplane / xattr / multi_ref / multi_claim
     / unprotected 全 0 才允许回收；否则拒绝（--force 越门）
     —— DFS 漫游有盲区时会把活块误判成泄露，误回收 = 摧毁活数据
③ 回收（rw 挂载）
     block_free(区间) + inode_free(槽) → all_sycn 落盘（快照/fr/SB/位图全重建）
④ 复验（同一 rw 会话）
     再跑审计，要求 leaked=0 / unprotected=0 / bad_total=0
```

- **拒绝与 dry-run 都在只读会话内返回**，盘面一个字节都不动（可用 md5 验证）。
- `--apply` 的落盘走 `all_sycn`：inode 数据面 extent/fr 快照 + SB pieces + 块位图
  全从内存态重建；中途崩溃 = 盘面旧态（位图与快照同代），不会半改。
- 幂等：回收干净后再跑 = `✅ 无泄露`、零写。

## 退出码

| 码 | 含义 |
|---|---|
| 0 | 无泄露 / dry-run 成功 / 回收并复验通过 |
| 1 | 挂载失败、IO 失败、落盘失败、复验未净 |
| 2 | 用法错误 / 结构面守门拒绝（未写盘） |

## 安全

- `--apply` **就地改写盘面**。务必：① `umount` 后再跑（ctor 内有
  `device_is_kernel_mounted` 防呆，已挂载 → `RC_ERR_BUSY` 拒挂）；② 有备份或已知
  可接受风险；③ 先 dry-run 复核。
- 只动**块位图**与**孤儿 inode 槽**：不搬迁数据、不改任何存活 inode / 目录 /
  扩展树结构 → 与 `rfs_compact`（压实/搬迁）职责正交，互不依赖。
- 结构面不净时默认拒绝：先 `audit -v` 定位结构伤，修好再来。
