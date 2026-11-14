# 缺陷记录（历史归档 · D-18）：inode 数据面 fr / extent dump 的「计数→拷贝」TOCTOU

> **状态：已修复（2026-11-14）。本文为历史归档——冻结，不再按现行代码维护。**
> - 修复提交：`bedc791`（`linux/inode_data_plane: 修复 dump_fr/dump_extents 「计数→拷贝」TOCTOU`）
> - 复验：同 VM 同盘 `d15-stress` 45 s × 10 轮全部 `al_checkpoint_fail=0`、无
>   `inode plane sync 失败`、金数据 md5 10/10 MATCH（§12.3）；随后 BBDB（`2da48ae`）
>   与 fr 惰性写回（`ae05472`）两轮 VM 回归均未复现（§12.4）。
> - 台账编号：**D-18**（见 `ravenfs-linux-ko-defects.md`）。
> - 发现场景：BBDB 位图写回优化的 KVM 验收（`Docs/runtime_tech/fr_writeback_optimization_draft.md` §9.1）。
> - 分工：§1–§11 是**复现会话**的原始记录（未回改，保住当时视角）；§12 是**修复会话**的落地与复验。
> - 结论先行：**这是既有缺陷，HEAD 同样复现，与 BBDB 无关。**

---

## 1. 一句话

`ravenfs_allocator_flush` 第 (1) 步 `ravenfs_inode_plane_sync()` 先调
`rfs_inode_plane_fr_count()` 拿条目数、再按这个数分配缓冲并调 `rfs_inode_plane_dump_fr()`；
两次调用之间**不持同一把锁**。并发 `inode_free` 改变 fr 区间集（新增孤立区间，或与
邻居融合）→ 条目数增长 → `dump_fr` 因 `cap < cnt` 返回 `-ENOSPC` → 适配层把任何
非 0 一律翻成 `-EIO` → **整轮 flush 在写 mdata / 位图 / SB 之前中止**。

高并发写删 churn 下，这会周期性地丢一整轮落盘机会，审计表现为大量
`leak / btree_bad / inode_bad`，严重时运行期就出现 `init_acl ... -5`。

`rfs_inode_plane_dump_extents()` 与 `rfs_inode_plane_extent_count()` 是同一形状，
存在同一竞态（本次只观测到 fr 侧，extent 侧未观测到，但代码路径同构）。

---

## 2. 现象与判据

在一次 45 s、6 路并发写删、`bitmap_sync_seconds=1` 的压测后：

| 观测量 | 正常 | 命中本轮缺陷 |
|---|---|---|
| `/proc/fs/ravenfs/<sid>/stats` `al_checkpoint_fail` | `0` | `1`（累计） |
| `al_checkpoint` | ~300+ / 45 s | 明显偏低（失败轮不计入） |
| `dmesg` | 无 `inode plane sync 失败` | `ravenfs: inode plane sync 失败 (-5)` |
| 运行期 `init_acl` | 0 | 大量 `init_acl ino=N failed: -5 (best-effort)` |
| 卸载后 `audit_v20` | `bad_total=0` | `bad_total` 几十到上百（leak / btree_bad / inode_bad 混合） |
| 重挂金数据 md5 | MATCH | 通常仍 MATCH（故障在元数据/位图，未必伤数据） |

注意：`bad_total` 的形态会变（有时 leak 多、有时 unprot 多），不要只认某一种；
**`al_checkpoint_fail > 0` 是更早、更稳定的信号。**

---

## 3. 复现环境

### 3.1 宿主与 VM

- 宿主机仓库：`/home/PS/PS_git/OS_pj_uefi/ravenfs`
- 独立 VM：`linux/vm`（QEMU/KVM，默认 6 vCPU / 8 GiB，guest 7.2.6-arch2-1）
- 三盘按 QEMU serial 认盘，ravenfs 试验盘 = `deadbeef`（**不要用 `/dev/nvmeXn1` 顺序**）
- 盘几何（`mkfs --v2.0` 后）：

```
blocks=8388607  bitmap_blocks=256  blk_slices=8  每片 32 个位图块
```

### 3.2 启动与登录

```bash
cd /home/PS/PS_git/OS_pj_uefi/ravenfs
linux/vm/vm-test3/run-headless.sh start          # 后台启动 + serial.log
linux/vm/vm-test3/gssh.sh 'echo READY'           # key 登录，无需口令
```

guest 内挂工具共享与源码（若未挂）：

```bash
sudo mkdir -p /host /rfssrc
sudo mount -t 9p -o trans=virtio,version=9p2000.L hostshare /host
sudo mount -t 9p -o trans=virtio,version=9p2000.L,ro rfssrc /rfssrc
```

### 3.3 guest 内构建模块

```bash
sudo mkdir -p /root/rfs
sudo cp -a /rfssrc/linux /rfssrc/include /root/rfs/
sudo make -C /usr/lib/modules/$(uname -r)/build M=/root/rfs/linux modules -j4
sudo ls -l /root/rfs/linux/ravenfs.ko
```

> 实测：只需 `linux/` + `include/` 即可完成外部模块构建；`mkfs.ravenfs` 用 `/host` 里的预编译件。
> 备注：`/host` 里的 `mkfs.ravenfs`、`audit_v20` 是本地构建产物（分别来自仓库的
> `mkfs/`、`audit/`，不进 git）。全新机器需先构建一次并把二进制放进
> `linux/vm/share/`（该目录整体被 gitignore）。

---

## 4. 复现步骤

把附录 A 的脚本存为 `/host/toctou-repro.sh`（`/host` 即宿主的 `linux/vm/share/`）。
在 guest 内循环跑，直到 `al_checkpoint_fail > 0`：

```bash
for i in $(seq 1 10); do
    sudo dmesg -C
    sudo sh -c 'dmesg -w > /tmp/dstream.log 2>&1 & echo $! > /tmp/dstream.pid'

    sudo bash /host/toctou-repro.sh /root/rfs/linux/ravenfs.ko 45 > /tmp/run.log 2>&1

    sudo kill "$(cat /tmp/dstream.pid)" 2>/dev/null
    echo "run $i: $(grep -o 'bad_total=[0-9]*' /tmp/run.log | head -1)" \
         "fail=$(awk '/al_checkpoint_fail/{print $2}' /tmp/run.log)"
    if awk '/al_checkpoint_fail/{exit !($2 > 0)}' /tmp/run.log; then
        echo '--- kernel ---'
        grep -E 'inode plane sync|DBGIP' /tmp/dstream.log
        break
    fi
done
```

### 4.1 两个关键细节

1. **必须 `dmesg -w` 流式抓**，不能失败后再 `dmesg | grep`。
   失败通常会触发上千条 `init_acl ... -5`，把内核环形缓冲刷掉；
   我们实测有一次「失败已经发生、但事后 dmesg 里找不到那条 `inode plane sync 失败`」，
   就是被刷掉了。`dmesg -w` 落文件不受环形缓冲覆盖影响。
2. **`dmesg -C` 要在每轮开始时清**，否则 `al_checkpoint_fail` 虽是每挂载独立，
   但串口日志里会混入上一轮信息。

### 4.2 观测点

```bash
# 每轮脚本末尾会打印：
#   ckpt=... blocks=... fail=...
SID=$(ls /proc/fs/ravenfs | head -1)     # 不要硬编码 nvmeXn1，按挂载实例取
sudo awk '$1=="al_checkpoint_fail"{print}' /proc/fs/ravenfs/$SID/stats
```

命中时，`dmesg -w` 文件里应能抓到：

```
ravenfs: inode plane sync 失败 (-5)
```

（如果用了附录 B 的取证补丁，还会看到 `DBGIP dump_fr fail fn=N` 或
`DBGIP dump_extents fail en=N`，可直接区分是 fr 侧还是 extent 侧。）

---

## 5. 根因（代码事实）

### 5.1 调用点

`linux/allocator_adapter.c` · `ravenfs_inode_plane_sync()`（行号按本文写作时的树）：

```c
/* ①a extent 面 */
en = rfs_inode_plane_extent_count(p);            /* 取读锁 → 读 ext_n → 放锁 */
...
ea = kmalloc(en * sizeof(*ea));
if (rfs_inode_plane_dump_extents(p, ea, en)) {   /* 再取读锁，cap=en */
        kfree(ea);
        return -EIO;                             /* 任何非 0 → -EIO */
}

/* ①b fr 面 */
u64 fn = rfs_inode_plane_fr_count(p);            /* 取读锁 → 遍历计数 → 放锁 */
...
fa = kmalloc(fn * sizeof(*fa));
if (rfs_inode_plane_dump_fr(p, fa, fn)) {        /* 再取读锁，cap=fn */
        kfree(fa);
        return -EIO;
}
```

### 5.2 被调函数

`linux/inode_data_plane.c`：

```c
u64 rfs_inode_plane_fr_count(struct rfs_inode_plane *p)
{
        ...
        RFS_RWSEM_DOWN_READ(&p->fr_lock);
        for (n2 = rfs_rb_first(&p->fr_pos); n2; n2 = rfs_rb_next(n2))
                n++;
        RFS_RWSEM_UP_READ(&p->fr_lock);
        return n;
}

int rfs_inode_plane_dump_fr(struct rfs_inode_plane *p, ..., u64 cap)
{
        ...
        RFS_RWSEM_DOWN_READ(&p->fr_lock);
        for (n2 = rfs_rb_first(&p->fr_pos); n2; n2 = rfs_rb_next(n2))
                cnt++;
        if (cap < cnt) {
                rc = -ENOSPC;                    /* ← 条目数在两次调用间增长 */
                goto out;
        }
        ...拷贝...
}
```

`rfs_inode_plane_dump_extents()` 同构：重新看 `p->ext_n`，`cap < p->ext_n` → `-ENOSPC`。

### 5.3 为什么真的会并发

`ravenfs_allocator_flush()` 只用 `m->flush_lock` 串行化 **flush 自身**；
inode 的分配/释放路径**不取** `flush_lock`：

- `rfs_allocator_inode_free()` → inode plane `free` → `RFS_RWSEM_DOWN_WRITE(&p->fr_lock)`
- inode grow → extent 插入 → `RFS_RWSEM_DOWN_WRITE(&p->extent_lock)`

所以 `fr_count()` 释放读锁后、`dump_fr()` 再取读锁前，另一个 CPU 完全可以改变条目数：
删 inode 时，若释放区间不与左右邻居邻接，会**新增**一个 fr 区间（计数 +1）；
若与邻居融合则计数减少。`cap < cnt` 只在条目数**增加**时触发。
`extent` 侧则是并发 grow 插入新 extent，使 `ext_n` 增长 —— 同一形状。

### 5.4 失败后果

`rfs_inode_plane_sync()` 返回非 0 后，`ravenfs_allocator_flush_locked()` 直接返回，
**后续 (2) mdata 回写、(3) 位图 checkpoint、(4) SB 写全部不执行**。
下一轮 flush 通常能补上；但在持续 churn 下会反复命中，叠加末轮/卸载时序，
审计就会看到大面积「该落的没落」。

> 注：该失败发生在 `drain` **之前**，所以与 BBDB 的「先清位再写」没有关系。

---

## 6. 证据（2026-11-14，VM）

同一 VM、同一盘、同 workload，HEAD（无 BBDB）与 WORK（BBDB）都在 guest 内编译：

| 模块 | 45 s 跑次 | 命中 | `bad_total` | `dmesg -w` 证据 |
|---|---|---|---|---|
| HEAD | 6 | 4 | 170 / 53 / 118 / 141 | `DBGIP dump_fr fail fn=6 / 15 / 14 / 11` |
| WORK（BBDB） | 多轮 | 多轮 | 148 / 133 / 113 / 121 / 88 … | `DBGIP dump_fr fail fn=18` |

- 失败轮共同点：`al_checkpoint_fail=1`，`al_checkpoint` 偏低，`init_acl -5` 爆发。
- 通过轮：`bad_total=0`（偶发 `inode_bad=1`，HEAD 也有，属另一层噪声）。
- 失败率随宿主负载/时序波动，不是每次必现；**45 s × 最多 10 轮都能抓到**。

---

## 7. 为什么判定与 BBDB 无关

1. 失败函数 `ravenfs_inode_plane_sync()` / `rfs_inode_plane_dump_*()` 在 BBDB 改动中
   **一行未动**（`git diff HEAD` 可核对）。
2. HEAD 模块（无 BBDB）同条件 4/6 复现，日志同样是 `dump_fr fail`。
3. 失败发生在 flush 第 (1) 步，早于 `bm_checkpoint_save()` 的 drain/rebuild/write。
4. BBDB 专项压测（固定 inode、只做数据块 alloc/free、每 1 s checkpoint）3/3 通过：
   `bad_total=0`、md5 40/40、`al_checkpoint_fail=0`。

---

## 8. 复验判据（给修复会话；本文不规定修法）

修复后，在**同一 VM、同一盘、同一脚本**下：

1. 连续 **10 轮 × 45 s** `toctou-repro.sh`：
   - 每轮 `al_checkpoint_fail == 0`
   - `audit_v20` `bad_total == 0`
   - `dmesg` 无 `inode plane sync 失败`
   - 不再出现（或显著减少）`init_acl ... -5`
2. 触发面要同时覆盖 fr 和 extent：
   - 本轮脚本已覆盖 fr（删 inode → fr 区间集变化：新增孤立区间或与邻居融合）；
   - 建议再补一组「并发 create 超过 inode 容量 → grow 扩 extent」的负载，确认
     `dump_extents` 侧同样不再 `-ENOSPC`。
3. 回归：`bbdb-datastress`（3/3）、`d15-ab`、`v20-stress` 审计仍为 0；
   HEAD 与 BBDB 分支应同时通过。
4. 若本次修改触及 `rfs_inode_plane_dump_fr` / `rfs_inode_plane_dump_extents` 的
   返回码或容量语义，需回归**全部调用点**（`ravenfs_inode_plane_sync()`、
   `ravenfs_inode_plane_compact()`），并确认 `-ENOSPC` 不再被上层误当 `-EIO`
   直接中止 flush。

---

## 9. 附录 A：复现脚本

存到宿主 `linux/vm/share/toctou-repro.sh`，guest 内以 root 运行。
（`/host` 为共享目录；脚本不依赖仓库内其它未提交文件。）

```bash
#!/bin/bash
# toctou-repro.sh <ko> [secs] — inode 面 fr_count/dump_fr TOCTOU 复现
set +e
KO="$1"; SECS=${2:-45}; MNT=/mnt/rfs
for d in /sys/block/nvme*n1; do
    s=$(tr -d ' \n' < "$d/device/serial")
    [ "$s" = "deadbeef" ] && DEV=/dev/$(basename "$d")
done
[ -n "$DEV" ] || { echo NO_RAVENFS_DISK; exit 1; }

sg() { sudo awk -v k="$1" '$1==k{print $2; exit}' /proc/fs/ravenfs/$SID/stats 2>/dev/null; }

sudo umount $MNT 2>/dev/null; sleep 1
sudo rmmod ravenfs 2>/dev/null; sleep 1
sudo insmod "$KO" ttl_seconds=1 reap_ms=300 wb_age_seconds=2 bitmap_sync_seconds=1 \
    || { echo INSMOD_FAIL; exit 1; }
sudo /host/mkfs.ravenfs --v2.0 -f "$DEV" >/dev/null 2>&1
sudo mkdir -p $MNT
sudo mount -t ravenfs "$DEV" $MNT || { echo MOUNT_FAIL; exit 1; }
SID=$(ls /proc/fs/ravenfs/ | head -1)

# 金数据：用于重挂校验（不参与故障判定）
sudo sh -c "for i in \$(seq 1 40); do head -c \$((i*1000)) /dev/urandom > $MNT/gold_\$i.bin; done"
GOLD=$(cd $MNT && sudo md5sum gold_*.bin | md5sum | awk '{print $1}')

# churn：6 路并发「写 / 删 / 再写」+ 1 路并发 sync
end=$(( $(date +%s) + SECS ))
( e=$end; while [ $(date +%s) -lt $e ]; do sync; sleep 0.2; done ) &
for w in 1 2 3 4 5 6; do
  sudo sh -c "
    e=$end; n=0
    while [ \$(date +%s) -lt \$e ]; do
      n=\$((n+1))
      mkdir -p $MNT/dir_$w
      head -c 8192 /dev/urandom > $MNT/dir_$w/f_\$n
      if [ \$((n % 3)) -eq 0 ]; then
        rm -f $MNT/dir_$w/f_\$((n-1)) $MNT/dir_$w/f_\$((n-2))
      fi
      if [ \$((n % 50)) -eq 0 ]; then rm -rf $MNT/dir_$w; fi
    done
  " &
done
wait
sync; sleep 2; sync

echo "ckpt=$(sg al_checkpoint) blocks=$(sg al_checkpoint_blocks) fail=$(sg al_checkpoint_fail)"

cd /; sync; sudo umount $MNT || { echo UMOUNT_FAIL; sudo dmesg | tail; exit 1; }
sudo /host/audit_v20 "$DEV" 2>&1 | grep -E '\[SUM\]|bad_total|没有被保护|疑似泄露' | tail -3

sudo mount -t ravenfs "$DEV" $MNT || { echo REMOUNT_FAIL; exit 1; }
GOLD2=$(cd $MNT && sudo md5sum gold_*.bin | md5sum | awk '{print $1}')
[ "$GOLD" = "$GOLD2" ] && echo "gold MATCH" || echo "gold MISMATCH"
cd /; sudo umount $MNT >/dev/null 2>&1
```

> 脚本里的 `rm: Directory not empty` 是并发 `rm -rf` 与创建竞争产生的**脚本人为噪声**，
> 不影响本缺陷判定。

---

## 10. 附录 B：取证补丁（仅诊断，不是修复）

如果只看到 `inode plane sync 失败 (-5)`，需要区分是 fr 侧还是 extent 侧，
可在本地临时构建里加两处 `pr_err`（**不要提交**）：

```c
/* ravenfs_inode_plane_sync() 内 */
if (rfs_inode_plane_dump_extents(p, ea, en)) {
        pr_err("DBGIP dump_extents fail en=%llu\n", (unsigned long long)en);
        kfree(ea);
        return -EIO;
}

if (rfs_inode_plane_dump_fr(p, fa, fn)) {
        pr_err("DBGIP dump_fr fail fn=%llu\n", (unsigned long long)fn);
        kfree(fa);
        return -EIO;
}
```

配合第 4 节的 `dmesg -w`，即可拿到 `fn=/en=`。

---

## 11. 环境坑（实测，避免重复踩）

1. **guest 的 `python3` 是坏的**：`python3 --version`、`python3 -c 'print(1)'` 都
   无输出且返回 0。不要用 guest 内 python 改文件；在宿主改好再经 `/host` 投递。
2. **`dmesg` 环形缓冲很小**：`init_acl -5` 一次能刷上千行，会覆盖早先的
   `inode plane sync 失败`。必须 `dmesg -w` 落文件。
3. **认盘只用 serial**：`/dev/nvmeXn1` 顺序不可靠；固定 `deadbeef`。
4. `linux/vm/share/` 被 gitignore，脚本不会进仓；要长期留证请贴进文档或另存。

---

## 12. 修复（2026-11-14，修复会话）

### 12.1 修法

不改「快照必须全量」的契约，只把「计数 → 拷贝」收敛成**单次锁内快照**：

1. `rfs_inode_plane_dump_extents()` / `rfs_inode_plane_dump_fr()` 增加 `u64 *out_need`：
   在**同一把读锁内**报告实时条目数。`cap < cnt` 时仍返回 `-ENOSPC`，但
   `*out_need = cnt`；成功时 `*out_need` = 实际拷贝条目数。`cap==0` 时允许 `out==NULL`。
2. `linux/allocator_adapter.c` 新增两个静态帮助器
   `rfs_inode_plane_snapshot_extents()` / `rfs_inode_plane_snapshot_fr()`：
   - 用 `*_count()` 的结果作为首轮容量提示；
   - `dump` 返回 `-ENOSPC` 时按锁内报告的 `need` 重新 `kmalloc_array` 并重试；
   - 每次 `need` 严格大于上次 `cap`（条目数有上界）→ 循环必然收敛；
   - 成功返回的缓冲区就是锁内快照，不存在「计数与内容跨锁」窗口。
3. 两个调用点统一改用快照：
   - `ravenfs_inode_plane_sync()`（flush 步骤 ①a/①b）
   - `ravenfs_inode_plane_compact()`（挂载期压实）
4. `-ENOSPC` 不再从 dump 逃逸到适配层被翻成 `-EIO`；容量不足在适配层内部消化。
   真正不可恢复的错误（`-ENOMEM` 等）才向上返回。

约束：`rfs_inode_plane` 仍保持平台中立、零分配（临时缓冲只在 Linux 适配层持有），
用户态单测与内核同一份 `inode_data_plane.c` 的约定不变。

### 12.2 改动的文件

| 文件 | 内容 |
|---|---|
| `include/linux/ravenfs_inode_data_plane.h` | dump 两接口增加 `out_need`，写明锁内语义 |
| `linux/inode_data_plane.c` | dump 在锁内回填 `*out_need`；允许 `cap==0, out==NULL` |
| `linux/allocator_adapter.c` | 两个 snapshot 帮助器；sync / compact 改用快照 |
| `tests/test_inode_data_plane.c` | 跟新签名；`cap 0 → -ENOSPC + need==1` 断言 |
| `tests/test_allocator_router.c` | 跟新签名 |
| `tests/stress_allocator_router.c` | 跟新签名；以 `need` 为准做对照 |

### 12.3 验证

**用户态单测/压测（宿主，13 个二进制全绿）**：`test_inode_data_plane` 37 PASS、
`test_allocator_router` 209 PASS、`stress_allocator_router` 669 PASS、
`stress_allocator_router_mt` 逻辑通过，其余 allocator/rbtree/mdata/name 测试与压力
（含 `stress_fs_allocator_slice` 138 万 PASS）全 0 FAIL。

**VM · fr 侧（原复现脚本，修复后模块）**：连续 **10 轮 × 45 s**：

- 每轮 `al_checkpoint_fail == 0`，`al_checkpoint ≈ 336–346`；
- `dmesg` 无 `inode plane sync 失败`、无 `DBGIP dump_fr fail`；
- `audit_v20`：8 轮 `bad_total=0`，2 轮 `bad_total=1`（均为 `inode_bad=1`，
  即 §6 提到的既有另一层噪声，非本缺陷）；
- 金数据 md5 10/10 `MATCH`。

**竞态仍被真实触发（取证补丁，仅 guest 构建）**：在 snapshot 帮助器的重试分支加
`pr_err` 后，3 轮 churn 中稳定抓到：

```
DBGIP fr retry cap=11 need=12
DBGIP fr retry cap=12 need=19
DBGIP fr retry cap=13 need=14   (×2)
DBGIP fr retry cap=14 need=17
DBGIP fr retry cap=14 need=24
```

即：历史上会返回 `-ENOSPC` → `-EIO` 的窗口今天仍在发生，但现在被扩容重试吸收，
`al_checkpoint_fail` 保持 0。

**VM · extent 侧（§8.2 要求的新触发面）**：8 路并发 create 共 8000 个 inode
（远超初始 1024 容量，迫使反复 grow 插 extent）+ 并发 `sync`，50 s：

```
ckpt=403 fail=0
inodes=8041  btree_bad=0 inode_bad=0 ... bad_total=0
gold MATCH
```

`dump_extents` 的重试分支本次未命中（grow 窗口比 fr 的 free 窗口窄得多），
但其与 fr 侧共用同一个 snapshot 帮助器，逻辑等价；`fail=0 / bad_total=0`
证明扩展 extent 场景不再把 flush 打成 `-EIO`。

### 12.4 回归判据（沿用 §8）

- 10 轮 × 45 s：`al_checkpoint_fail == 0`、无 `inode plane sync 失败` ✅
- `bad_total == 0`（`inode_bad=1` 属既有噪声）✅
- 金数据 md5 一致 ✅
- extent 触发面（8000 inode grow）✅
- 若后续再改 dump 的返回码/容量语义，仍需按 §8.4 回归全部调用点。
