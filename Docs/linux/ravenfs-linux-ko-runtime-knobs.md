# RavenFS Linux KO · 运行时旋钮与观测出口（现行真值）

> **定性**：**现行真值**（随代码维护）。对应 DKMS 包 `ravenfs-dkms` **v0.2.5**（2026-11-06）。
> **真值源**：模块参数 = `linux/cache_ttl.c` / `linux/allocator_adapter.c` 的 `module_param*`；
> 挂载选项 = `linux/super.c` 的 `ravenfs_fs_parameters[]`；计数器字段 = `include/linux/ravenfs.h` + `linux/super.c` 名字表。
> **纪律**：新增/删除参数或选项，**同一 commit** 更新本表（见 `LINUX_KO_DISCIPLINE.md` §9）。

---

## 1. 模块参数（全局，模块级；非 per-mount）

sysfs 路径统一为 `/sys/module/ravenfs/parameters/<name>`（`0644`，root 可写）。
默认值在 `insmod`/`modprobe` 时生效；运行期可 `echo` 改（对之后的行为生效）。

| 参数 | 默认 | 含义 | 代码 |
|---|---|---|---|
| `ttl_seconds` | `2` | 缓存行 TTL（秒）；`0` = 关闭 TTL 淘汰（对齐 god 默认 2s） | `cache_ttl.c` |
| `reap_ms` | `4000` | TTL 扫描周期（毫秒，delayed_work 间隔） | `cache_ttl.c` |
| `wb_age_seconds` | `60` | 脏行回写 aging（秒）；`0` = 关闭周期回写 | `cache_ttl.c` |
| `bitmap_sync_seconds` | `30` | 分配器位图 checkpoint 闸门（秒）；`0` = 关闭周期同步。**按脏写回**（D-15），不是全量；代码里的 `MODULE_PARM_DESC` 仍写"全片同步"，属历史措辞 | `cache_ttl.c` |
| `idle_squeeze_seconds` | `30` | 静置多少秒后触发一次 `LOWLOAD` 强淘汰；`0` = 关闭（v0.2.3 起） | `cache_ttl.c` |
| `idp_compact_force_fail` | `0` | **仅测试钩子**：强制挂载期 inode 面压实走「无连续段」回退分支；生产勿开 | `allocator_adapter.c` |

**相互关系**：
- `ttl_seconds` 管「冷行多久可淘汰」，`reap_ms` 管「多久扫一次」；
- `wb_age_seconds` 管「脏行最迟多久落盘」；
- `idle_squeeze_seconds` 触发的是 `LOWLOAD` 强淘汰，**可能提前写回脏行**（见 ioctl 契约 §11.12）；
- `bitmap_sync_seconds` 是分配器位图落盘闸门，与 mdata 缓存回写互相独立。

## 2. 挂载选项

| 选项 | 类型 | 默认 | 含义 | 代码 |
|---|---|---|---|---|
| `row_size=` | string | 无（解析后**无消费者**） | 兼容旧脚本：接受 `4k/8k/16k/32k/64k` 或纯数字 `4096..65536`，解析成功即忽略 | `super.c` `ravenfs_parse_param` |
| `idp_compact=` | bool | **开** | 挂载期 inode 数据面压实（tree → direct）；`idp_compact=0` 关闭 | `super.c` `fill_super` |

> `row_size=` 已无运行时消费者，保留只为旧脚本/旧 fstab 不报错；新配置不要依赖它。

## 3. 观测出口

| 出口 | 路径 | 权限 | 用途 |
|---|---|---|---|
| procfs（公开面） | `/proc/fs/ravenfs/<s_id>/stats` | `0444` 人人可读 | 计数段（111 + 50）+ `# state` gauge（`shutdown` / `md_idle_ms`） |
| debugfs（内部探针） | `/sys/kernel/debug/ravenfs/<s_id>/stats` | debugfs 挂载点通常 `0700` → 事实 root-only | 内核开发期探针，同一 `ravenfs_stats_show` 数据源 |
| ioctl | `RAVENFS_IOC_CACHE_SQUEEZE` | `CAP_SYS_ADMIN` | mdata 强淘汰（`PRESSURE` / `LOWLOAD`） |
| 用户态 CLI | `rfs_cachectl <mnt> pressure|lowload <ttl>` | 通常需 root | ioctl 包装（v0.2.3 起随包安装） |

`<s_id>` = 挂载时块设备名（如 `nvme0n1`），对应 `sb->s_id`。
计数器字段明细见 `ravenfs-linux-ko-perf-counters-v0.2.5.md`（版本绑死）。

## 4. 运维速查

```sh
# 看当前参数
for n in ttl_seconds reap_ms wb_age_seconds bitmap_sync_seconds idle_squeeze_seconds idp_compact_force_fail; do
  printf '%-24s %s\n' "$n" "$(cat /sys/module/ravenfs/parameters/$n 2>/dev/null)"
done

# 临时改（root；模块已加载时生效，卸载恢复默认）
echo 10 > /sys/module/ravenfs/parameters/bitmap_sync_seconds

# 带参数加载
modprobe ravenfs bitmap_sync_seconds=10 wb_age_seconds=30

# 看现场计数（非 root 亦可）
awk '!/^#/ && NF==2 {print $1, $2}' /proc/fs/ravenfs/<s_id>/stats | head
```

## 5. 机械复核（改代码后跑一遍）

```sh
# 1) 模块参数清单（名字 / 默认值 / 权限）
grep -n "module_param" linux/cache_ttl.c linux/allocator_adapter.c

# 2) 挂载选项清单
grep -n "fsparam_" linux/super.c

# 3) 现场参数与上表核对（模块已加载）
for n in ttl_seconds reap_ms wb_age_seconds bitmap_sync_seconds idle_squeeze_seconds idp_compact_force_fail; do
  printf '%-24s %s\n' "$n" "$(cat /sys/module/ravenfs/parameters/$n 2>/dev/null)"
done

# 4) stats 出口字段数（111 主 + 50 al + 2 state = 163）
awk '!/^#/ && NF==2 {print $1}' /proc/fs/ravenfs/<s_id>/stats | wc -l
```
