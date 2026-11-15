# rfs_admin 基础功能契约（草案）

> 状态：**draft** — 2026-11-15 立
> 实现：`tools/rfs_admin/rfs_admin.cpp`（已编译、已有自测；未冷却，未升 spec）
> 定位：RavenFS 四件套之一，不是“临时小工具”
>
> 四件套分工：
> **上帝类**（参考实现 / 原型工厂）· **Linux KO**（生产实现）·
> **audit 族**（契约裁判）· **rfs_admin**（离线镜像运维 + 造盘/改盘）。
>
> 本文件是基础功能的**契约层**；`README.md` 是快速用法层；
> `02_script_draft.md` 是 script 扩展规格（已实现，待冷却升 spec）。

---

## 1. 为什么 rfs_admin 是一等工具

历史把 rfs_admin 当“运维小工具”：看镜像、拷文件、删旧 dump。2026-11 的脏卷
压测暴露出它已经承担了更多角色：

- **造盘**：`cpin` 138,772 文件 / 17.9 GB，一次挂载 28.0 秒（~4,955 文件/s）；
- **改盘**：批量删除、截断、权限/属主修改、内容替换；
- **取证**：`audit` / `tree` / `vmcore` / `find` / `hash` 不依赖内核挂载；
- **裁判前置**：写操作结束后直接 `audit`，是每个里程碑的出口判据之一。

因此它的功能面会持续膨胀。膨胀本身不是问题，**没有契约层的膨胀才是问题**。
本文件的作用：把“基础命令的语义、边界、退出码、扩展纪律”钉住，避免 README、
`--help`、实现、测试四份真值各自漂移。

### 1.1 当前状态（2026-11-15）

| 能力 | 状态 |
|---|---|
| 单命令（读/写） | ✅ 实现并有回归 |
| `rm --batch` / `--stdin`（一次挂载批量删） | ✅ 实现，`tools/rfs_admin/selftest_batch_rm.sh` 23 项 |
| `--uid/--gid` 可选身份层 | ✅ 实现；契约见 `Docs/rfs_admin_cred_draft.md` |
| `script`（写命令顺序执行，无原子性） | ✅ 实现并自测（`selftest_script.sh` 79 项），待冷却；规格见 `02_script_draft.md` |
| `serve`（网络/本地 socket 外壳） | ⛔ 未启动；仅在 script 稳定后评估 |

> 定位已由设计方确认（2026-11-15）：rfs_admin 是与上帝类 / Linux KO /
> audit 族并列的一等工具，不再按“临时运维小工具”维护。

---

## 2. 运行模型（所有命令共享）

### 2.1 一次调用 = 固定挂载次数（与命令数无关）

- 普通命令：每个进程只打开镜像一次，所有操作在同一个 `RavenFS_juvenile` 上执行；
- 读命令以只读 + mmap 挂载（`is_readonly=true`），析构不刷盘；
- 写命令以读写挂载，**唯一提交点 = 正常析构**：
  `all_sycn` + block 位图/fr 回写 + SB 卸载时间戳。
- 进程被 `SIGKILL`/掉电 → 未提交的位图/fr 变更会表现为 audit 泄漏；
  这是“无 journal”的直接后果，不是 bug。工具在批量/脚本模式对
  `SIGINT/SIGTERM` 做优雅收尾（命令边界退出并正常提交）。
- **script 模式**：仍是 1 次读写挂载；fail-fast，失败即停，**不做回滚**；
  已成功命令的修改保留，失败命令可能留下部分修改；镜像是否干净由外部
  `audit` 判定。实验盘失败/中断后的标准动作是重新 `mkfs`。

### 2.2 离线独占

- 镜像/块设备必须离线；块设备被内核挂载时 ctor 返回 `RC_ERR_BUSY`；
- rfs_admin **不做** `mount(2)` / `losetup` / 设备状态 ioctl；
- 普通文件仅 `open/read/write/pread/pwrite/mmap/fsync`；
- 没有并发锁协议：不要与内核挂载、其他 rfs_admin/fsck/compact 同时写同一镜像；
- `script` 与普通写命令使用同一镜像类型（普通文件或离线块设备），
  不做整脚本影子复制。

### 2.3 路径语义

- 路径一律按 **RavenFS 根**解释；前导 `/` 可省略（`foo` ≡ `/foo`）；
- 折叠重复 `/`，跳过 `.`；任何分量含 `..` → 拒绝；
- 路径分量长度上限 = `RAVENFS_MAX_NAME_LEN`（552B，长名走名字数据面）；
- `rm /` 一律拒绝（包括 `rm -r /`）。

### 2.4 身份层

- 默认 `uid=gid=0`，**不做任何 DAC 检查**（刻意：离线运维不应被权限位挡住）；
- 显式给 `--uid/--gid` 才启用 Linux VFS DAC 表演层；
- 该层**不是安全边界**（镜像物理持有者可直接改盘）；
- 完整契约见 `Docs/rfs_admin_cred_draft.md`。

### 2.5 输出与诊断

- **stdout**：命令数据/结果；
- **stderr**：错误、进度、汇总、诊断（`errf`）；
- `--json` 覆盖 `df/info/ls/stat/hash/audit/vmcore/find`；其余命令保持文本；
- 进度类输出（`cpin`/`cpout`/`rm --batch`）必须走 stderr，不污染 stdout。

### 2.6 退出码（基础）

| 码 | 含义 |
|---|---|
| `0` | 成功 |
| `1` | `audit` 有 bad；`vmcore --verify` 校验失败；`rm --batch` 有失败条目或被中断 |
| `2` | 用法 / 参数 / 挂载 / 路径 / I/O 错误 |

> `script` 扩展的退出码另有约定，见 `02_script_draft.md` §7。

---

## 3. 命令面（契约层）

命令的完整选项以 `--help` / `README.md` 为准；本节只钉语义类别与边界。

### 3.1 只读命令（只读挂载）

| 命令 | 语义 | 备注 |
|---|---|---|
| `info` / `df` | SB / 几何 / 位图 / 空闲统计 | `--json` |
| `ls [-l] [-R] [path]` | 目录枚举 | 自行沿 dentry 叶链 DFS；不调用未实现的 readdir |
| `stat <path>` | inode 详情（含目录名字面/树根） | `--json` |
| `tree [path] [--depth N]` | dentry B+tree / extent 内部结构 | 只读诊断 |
| `cat` / `get` | 原始字节输出 / 流式导出 | `get` 默认 1 MiB 块，支持 8 GiB+ |
| `hash` | XXH64(seed=0) | `--json` |
| `audit [--verbose]` | 全盘可达性/契约审计 | bad>0 → 退出 1 |
| `vmcore [--verify]` | ELF/PT_LOAD/SPARROW note/digest | verify 失败 → 退出 1 |
| `find [path] [--name S]` | 递归按子串找名字 | `--json` |
| `cpout <fspath> <hostdir>` | 递归导出目录内容 | 只读挂载，写 host |

> `get` / `cpout` 会写 host 文件，但不写镜像，因此仍按只读挂载。

### 3.2 写命令（读写挂载）

| 命令 | 语义 | 边界 |
|---|---|---|
| `mkdir [-p] <path>` | 逐级创建；已存在且是目录 = 成功 | 同名文件 = 错 |
| `put <hostfile> <fspath> [--force] [--mkdirs]` | 1 MiB 块流式整文件写 | `--force` = 先 truncate(0)，非原子 |
| `rm [-r] [--shred] <path>` | 文件直接删；目录须 `-r`（后序递归） | `--shred` 释放前清零 |
| `rm --batch <list>` / `--stdin` | 一次挂载循环删；`-r` 可整棵删 | 父子路径跳过语义见 §3.3 |
| `cpin <hostdir> <fspath> [--force]` | 递归导入 hostdir 的**内容** | symlink/特殊文件跳过并告警 |
| `truncate <path> <size>` | 截断/扩展（扩展为稀疏零） | 仅普通文件 |
| `chmod <octal> <path>` | 改 `mode_xattr` 低 12 位 | enforce 时需属主/root |
| `chown <uid>:<gid> <path>` | 改 inode 属主 | enforce 时仅 root |

### 3.3 `rm --batch` 的既有契约

- **一次挂载**内循环，复用单条 `rm` 的校验/权限/递归；
- 父目录已被 `-r` 整棵删除后，后续子路径按 `NOT_FOUND` **静默跳过**并计入
  `skipped`；其余失败逐条打印 `path: RC_*`；
- 默认 `continue`，`--fail-fast` 首个失败即停；
- `--progress N` 默认 1000（0=关闭），输出走 stderr；
- 结束汇总 `total / ok / failed / skipped / free_blocks`；
- `SIGINT/SIGTERM` 在条目边界优雅退出并正常提交；
- 退出码：0 全成功；1 有失败或被中断；2 用法/挂载失败。

> 该命令是“批量删除”原语，不是通用命令流；通用命令流见 script 规格。

---

## 4. 明确不做（基础层）

- **不做 journal / 事务 / 回滚**：写操作不是崩溃安全的；重要镜像先备份；
- **不做 fsck 修复**：`audit_fsck_root` 仍是骨架；发现异常保留镜像并用 audit 定位；
- **不实现 VFS/FUSE**：不提供挂载点语义；不替代内核 KO；
- **不做并发写**：没有锁协议，没有多客户端；
- **不做权限安全边界**：身份层只表演 DAC；
- **不复制 symlink**：`cpin` 跳过、`cpout` 报错；
- **不继承 host 的 uid/gid/mode**：新建 inode 固定 god 默认（0644/0755），
  再 `chmod/chown` 调整；
- **不改上帝类核心**：工具侧通过 `#define private public` 复用私有接口；
  除非盘面契约变更，不为工具便利修改 god。

---

## 5. 测试与验收

### 5.1 已有回归

| 测试 | 覆盖 |
|---|---|
| `tools/rfs_admin/selftest_batch_rm.sh <build>` | 批量 vs 逐条等价、父先删跳过、fail-fast/continue、SIGINT 提交、audit 全净 |
| `tools/rfs_admin/selftest_script.sh <build>` | script 白名单/成功/fail-fast/重建闭环/SIGINT/shebang/JSONL 纯净/10,000 条规模/`rm --batch`/无回滚产物 |
| 手工/里程碑流程 | mkfs → cpin → audit → rm → audit → 重挂载 audit |

### 5.2 新增命令的验收门槛

1. 同一镜像上“新命令”与“等价旧路径”结果逐字节一致（`ls -lR` / `df` /
   `audit` / `hash` 至少两项）；
2. 写命令结束与重挂载后 `audit bad=0`；
3. 失败路径有明确 `RC_*` 与退出码；
4. 中途 `SIGINT`（若支持）后镜像可挂载且 audit 无新增 bad；
5. 回归脚本入库，不靠“我记得跑过”。

---

## 6. 扩展纪律

rfs_admin 后续会继续长功能（script、可能的 serve、更多内容原语）。
以下规则用于防止“功能膨胀 = 语义漂移”：

1. **单一派发器**：所有命令最终走同一个 `dispatch(cmd, args)`；argv、batch、
   script、未来的 serve 共享它，不允许各自复制一份 if-else。
2. **先定规格再写代码**：新命令/新模式先更新本文档或对应扩展 draft，再实现。
3. **命令分类必须显式**：读命令只读挂载；写命令读写挂载；
   新模式（如 script）在 `command_is_write` 中显式登记。
4. **stdout/stderr 契约不破**：机器可读结果走 stdout，诊断/进度走 stderr。
5. **每个新模式配一个自测脚本**，并纳入里程碑出口（audit 必须参与）。
6. **不为单一场景造新语言**：能复用现有命令语法就复用；
   需要序列化时优先“逐行命令”，不发明 DSL。
7. **script 刻意只做写命令顺序执行**：不加入读命令、循环、条件、变量、
   内容补丁原语、原子性/回滚。需要复杂业务（读后决策、部分改写、跨对象
   编排、失败恢复）时，**基于上帝类（`RavenFS_juvenile`）二次开发独立工具**，
   不要往 rfs_admin 里堆业务逻辑。实验盘失败就重新 `mkfs`。

---

## 7. 实现落点

| 文件 | 职责 |
|---|---|
| `tools/rfs_admin/rfs_admin.cpp` | 全部命令、挂载生命周期、身份层、batch rm、未来 script/serve |
| `tools/rfs_admin/README.md` | 用法、示例、快速参考 |
| `tools/rfs_admin/selftest_batch_rm.sh` | 批量删除回归 |
| `tools/rfs_admin/selftest_script.sh` | script 顺序执行回归 |
| `Docs/rfs_admin/01_base_draft.md` | 本文（契约层） |
| `Docs/rfs_admin/02_script_draft.md` | script 规格（未实现） |
| `include/ravenfs/*` | 只读契约，不因工具扩展而改 |

---

## 8. 待设计方拍板

1. 退出码是否需要更细（如区分“命令失败”和“审计失败”）？当前沿用 0/1/2。
2. `--json` 是否要覆盖全部命令（含 `cat/get` 的流式输出）？
   当前只覆盖结构化查询命令。
3. 是否引入 advisory `flock` 防止并发写？当前只依赖内核挂载检查。
4. `rm --batch` 的 `continue` 默认是否保留（与 script 的 fail-fast 默认不同）？
