# rfs_admin script 扩展规格（草案）

> 状态：**draft — 规格先行，尚未实现**（2026-11-15 立，同日按设计方口径剪枝）
> 前置：`01_base_draft.md`（基础功能契约）
> 目标读者：实现者（AI）、设计方、未来的 `serve` 传输外壳
>
> **一句话：写命令顺序执行引擎。一次计划、影子镜像、失败即丢弃、审计过后才提交。**
>
> 设计方口径（2026-11-15）：
> - 刻意剪枝为**单纯的写命令顺序执行引擎**，**读命令坚决不允许**；
> - 命令集合严格按 `01_base_draft.md` §3.2 的写命令，**不做 `pwrite` / `append`**；
> - 太复杂的业务，基于上帝类（`RavenFS_juvenile`）自己二次开发；
> - 默认 **fail-fast**，必须给出错误位置与信息；
> - 失败必须**回滚**，并确认 `audit` 过关；
> - `#!rfs-script v1` 头部准；
> - host 路径基于进程 CWD；脚本目录相对路径本轮不支持。

---

## 1. 目标与非目标

### 1.1 目标

1. 一个进程内执行整份写命令序列，避免 O(命令数) 次挂载；
2. 命令语法与现有 CLI **完全一致**，不发明第二套语言；
3. 失败/中断时**原镜像字节不变**（影子镜像回滚）；
4. 提交前必须通过 `audit bad=0`，失败则丢弃影子；
5. 给 AI 客户端稳定、可定位的机器可读结果（JSONL）；
6. 为未来 `serve` 留复用点：同一分词器 + 同一派发器，只换传输层。

### 1.2 非目标（本版明确不做）

- ❌ **任何读命令**：`ls / stat / df / info / tree / find / hash / get /
  cpout / cat / audit / vmcore` 一律禁止（`audit` 由引擎在提交前后内部执行，
  不是脚本命令）；
- ❌ **内容补丁原语**：不做 `pwrite` / `append` / `zero`；
  内容修改只有整文件 `put`（含 `--force`）与 `truncate`；
- ❌ REPL、网络服务、Unix socket、多客户端；
- ❌ shell 能力：变量、通配符、命令替换、管道、重定向、循环、条件、
  `include`、函数；
- ❌ 事务嵌套 / 保存点 / 多版本快照；
- ❌ 并发写；
- ❌ 在脚本内嵌套 `script` 或 `serve`；
- ❌ 用 stdin 承载文件内容（stdin 是脚本源）。

### 1.3 设计原则：刻意剪枝

script 不是“rfs_admin 的脚本语言”，而是“把多条写命令塞进一次事务”。
任何“读一下再决定”“循环处理”“按条件跳过”的需求，都说明它不该进 script：

> **复杂业务 = 基于上帝类二次开发的独立工具。**
> script 只负责“把已经决定好的写操作，安全、批量、可回滚地落盘”。

这条原则用于防止 rfs_admin 从一等工具膨胀成半个 VFS。

---

## 2. 形态选择

| 方案 | 判定 | 理由 |
|---|---|---|
| 每条命令一次进程 | ❌ | 重复挂载是本次事故的主成本 |
| 交互式 REPL | ❌ | AI 跨工具调用保持 stdin 打开 = 事实上的常驻服务 |
| 网络/socket 服务 | ⏸ | 同机无收益；留给 `serve`，且必须先有真实跨端客户端 |
| **一次性脚本文件 + 影子镜像** | ✅ | 一次计划、固定挂载次数、失败不碰原镜像 |

```bash
rfs_admin img script plan.rfs
rfs_admin img script - <<'EOF'
...
EOF
```

`script -` 时 stdin 被脚本占用，因此脚本内禁止一切 `--stdin`。

---

## 3. 调用方式与退出码

```
rfs_admin <image> [--uid N] [--gid N] script <file|->
```

- `script` 归类为**写命令**；启动时以读写意图登记，`--readonly` 与
  `script` 组合直接拒绝（退出 2）；
- 无 `--keep-going`：**只有 fail-fast**；
- `--uid/--gid` 是进程级身份，脚本内不允许再出现；
- 脚本文件为空：**无操作，直接退出 0**（不创建影子、不挂载写）；
- **只接受普通文件镜像**：块设备、符号链接路径拒绝（退出 2）。

### 3.1 退出码

| 码 | 含义 |
|---|---|
| `0` | 所有命令成功，且终审 `audit bad=0`，影子已提交 |
| `1` | 命令失败、终审 `audit bad>0`、或被中断；影子已丢弃，原镜像未变 |
| `2` | 用法错误、脚本文件打不开/读失败、词法/命令白名单校验失败、shebang 版本不支持、镜像不是普通文件、挂载失败、基线 `audit bad>0`、影子创建/提交失败 |

> 命令自身返回 2（路径/用法错误）在脚本内记为**该行失败**，最终退出 1，
> 不升级为进程级 2。只有“还没开始执行/无法建立事务”的错误才是 2。

---

## 4. 词法与语法

### 4.1 行模型

- 一行 = 一条命令；物理行号从 1 开始，用于错误定位；
- 行尾 `\r` 自动去掉（兼容 CRLF）；
- 空行、仅空白行忽略；
- **整行注释**：首个非空白字节是 `#`；不支持行内注释
  （`#` 可能是文件名的一部分）；
- **无续行**：行尾 `\` 不跨行拼接；
- NUL 字节 → 解析错误；
- 单行上限 64 KiB；单行最多 256 token；单 token 上限 64 KiB；
- 整份脚本上限 64 MiB / 1,000,000 条命令（预解析后驻留内存；超限退出 2）。

### 4.2 shebang（准）

第一行允许：

```
#!rfs-script v1
```

- 存在时必须精确为 `#!rfs-script v1`；未知版本 → 挂载前退出 2；
- 不存在时按 v1 处理；
- 仅版本标记，不支持 `./plan.rfs` 直接执行。

### 4.3 分词（POSIX 子集，字节保真）

- token 之间用空格/制表符分隔；
- 单引号 `'...'`：内部全字面，不能包含 `'`；
- 双引号 `"..."`：内部字面，仅 `\"` 与 `\\` 是转义，其余反斜杠字面保留；
- 引号外 `\x`：转义下一个字节；行尾孤立 `\` → 解析错误；
- **零展开**：`$VAR`、`~`、`*`、`?`、`[`、`` ` ``、`$(...)` 全部按字面；
- `;`、`&&`、`||`、`|`、`>`、`<` 不是操作符，按普通字节处理；
- 引号内的空格/制表符/`#` 均为字面。

> 结果：路径可含空格、引号、`#`、`$`；没有 shell 注入面。

### 4.4 路径

- RavenFS 路径语义同基础层：根相对、`..` 拒绝、`rm /` 拒绝；
- **host 路径按 rfs_admin 进程的 CWD 解析**；不展开 `~`/环境变量；
- 脚本文件所在目录**不作为** host 路径基准（本轮不支持脚本目录相对路径）；
- 当前 CLI 无 `--` 终止符：以 `-` 开头的路径分量本轮不能表达（已知限制）。

---

## 5. 命令集（严格等于基础写命令）

### 5.1 允许（且仅允许）

| 类别 | 命令 |
|---|---|
| 元数据 | `mkdir [-p] <path>`、`chmod <octal> <path>`、`chown <uid>:<gid> <path>` |
| 内容 | `put <hostfile> <fspath> [--force] [--mkdirs]`、`truncate <path> <size>` |
| 删除 | `rm [-r] [--shred] <path>`、`rm --batch <list>`（**禁止 `--stdin`**） |
| 导入 | `cpin <hostdir> <fspath> [--force]` |

即 `01_base_draft.md` §3.2 的全部写命令，**一条不多、一条不少**。

### 5.2 禁止

- 所有读命令（§1.2 列表）；
- `pwrite` / `append` / `zero` 等未定义命令；
- `script` / `serve` / `--help`；
- 任何命令的 `--stdin`；
- 脚本内出现 `--uid / --gid / --json / --readonly`（进程级选项）。

违规在**预解析阶段**拒绝：退出 2，零写入、不创建影子、不挂载写。

### 5.3 内容修改的边界

- `put`：整文件创建/替换（`--force` 先 `truncate(0)`，非原子）；
- `truncate`：截断/扩展（扩展为稀疏零）；
- **没有部分改写**：要改 8 GiB 文件里的 512B，只能生成新的 8 GiB host
  文件再 `put --force`，或基于上帝类二次开发；
- 这是刻意剪枝的代价，换来实现简单、语义可审计、回滚干净。

---

## 6. 执行模型：影子镜像事务

### 6.1 总体流程

```
0. 预解析整份脚本：shebang/行/token/命令白名单   —— 任一错误 → 退出 2，零写入
1. 打开原镜像（只读）→ 基线 audit               —— bad=0 才继续，否则退出 2
2. 在同目录创建影子镜像（reflink 优先）          —— 失败 → 退出 2
3. 以读写挂载影子 → 逐行执行已校验的写命令（fail-fast）
4. close_fs（提交影子内部状态）
5. 以只读挂载影子 → 终审 audit                  —— bad=0 才允许提交
6. 终审通过 → fsync → rename(shadow, image)     —— 原子替换
   任一步执行失败/中断 → 丢弃影子，原镜像字节不变
```

关键点：

- **先校验、后执行**：词法错误/未知命令/读命令在预解析阶段就拒绝，
  此时还没有挂载、没有影子、没有写入；
- **原镜像全程只读打开一次**（仅基线审计），从不写；
- 写操作只落在影子；
- 挂载次数是**常数 3 次**（原镜像只读、影子读写、影子只读终审），
  与命令条数无关；
- 终审在 `close_fs` 之后、独立只读挂载进行，看到的是**真正落盘后**的状态，
  不是缓存里的逻辑状态；
- 终审通过后才 `rename`，因此“提交”与“审计过关”是同一个原子边界。

### 6.2 影子镜像

- 位置：与原镜像同目录，`<basename>.rfs-script.<pid>.shadow`；
  同目录保证 `rename` 不跨文件系统；
- 创建方式优先级：
  1. `FICLONE`（reflink）：O(1) 元数据克隆，btrfs/XFS 等支持；
  2. 回退：稀疏感知复制（`SEEK_DATA`/`SEEK_HOLE` + `copy_file_range`），
     保留空洞，不把 20 GiB 稀疏卷复制成 20 GiB 实体；
- 复制前检查目标目录可用空间；不足 → 退出 2，不创建半成品；
- 克隆后复制原文件的 mode / uid / gid（root 时）；
- 影子文件用 `O_CREAT|O_EXCL` 创建，避免覆盖已有文件；
- `begin` 记录 `shadow_mode = "reflink" | "copy"` 与实际路径。

### 6.3 提交

- 终审 `bad=0` 后：
  1. 关闭只读审计挂载；
  2. `fsync(shadow)`；
  3. `rename(shadow, image)`；
  4. 记录 `commit`。
- `rename` 是原子替换目录项；**已知限制**：若原镜像存在硬链接，其他链接
  仍指向旧 inode（内容不变）。需要保 inode 的场景请显式复制回写（本轮不做）。
- `rename` 失败：**保留影子**并在结果/ stderr 报告路径，原镜像不变，退出 2
  （已完成的写操作不丢失，用户可手动处理）。
- 原镜像若是符号链接：直接拒绝（退出 2），避免替换链接本身。

### 6.4 回滚

- 任何命令失败、终审失败、SIGINT/SIGTERM：关闭挂载（不提交或提交影子均可，
  反正要丢弃）→ `unlink(shadow)`；
- 原镜像从未被写，因此**字节级不变**；
- 结果中记录 `rollback`，包含原因、失败行、`original_intact=true`；
- `SIGKILL`/掉电：原镜像同样不变；影子文件可能残留，按命名模式人工清理
  （本轮不做自动 stale 清理，避免误删并发实例）。

### 6.5 基线审计

- 原镜像基线 `audit bad != 0` → 拒绝执行（退出 2），不做影子、不写任何东西；
- 理由：script 的承诺是“提交后 audit 过关”；允许脏基线会把“新坏”与
  “旧坏”混在一起，无法给出清晰保证；
- 脏卷需要先修复（或基于上帝类写专用工具），而不是绕过 script 的闸门。

---

## 7. 结果协议（JSONL，恒开）

脚本模式的 **stdout 只承载 JSONL 结果**；所有命令的普通输出（`put`/`rm`/
`cpin` 的状态行、进度）重定向到 **stderr**。`--json` 在 script 下是冗余开关
（结果协议恒为 JSONL），接受但不改变行为。

> 之所以恒 JSONL：客户端是 AI；再维护一套人类文本结果会分裂契约，
> 且 stdout 必须保持单一行协议。人类可读性用 `| jq` 解决。

### 7.1 `begin`

```json
{"v":1,"type":"begin","image":"/abs/img","shadow":"/abs/img.rfs-script.1234.shadow",
 "shadow_mode":"reflink","readonly":false,"pid":1234}
```

### 7.2 `result`（每条执行的命令一条）

```json
{"v":1,"type":"result","seq":3,"line":7,"cmd":"put",
 "argv":["/host/a.bin","/src/a.bin"],
 "ok":true,"rc":0,"error":null,"ms":0.42}
```

失败示例：

```json
{"v":1,"type":"result","seq":4,"line":9,"cmd":"cpin",
 "argv":["/host/tree","/src/tree"],
 "ok":false,"rc":12,"rc_name":"RC_ERR_STATE",
 "error":"cpin /host/tree → /src/tree: ...","kind":"exec","ms":1.03}
```

解析/白名单错误（预解析阶段，未执行任何命令、未挂载）：

```json
{"v":1,"type":"fatal","kind":"parse","line":9,"cmd":"ls","argv":["/"],
 "rc":2,"rc_name":"SCRIPT_PARSE","error":"命令 'ls' 不是写命令","ms":0}
```

字段：`v/type/seq/line/cmd/argv/ok/rc/rc_name/error/kind/ms`，语义同前版。
`result` 只描述**实际执行过**的命令；预解析失败用 `fatal`，没有 `result`。
镜像类型不合法、基线审计 `bad>0`、影子创建失败等**预执行拒绝**同样用
`type:"fatal"`、`kind:"precondition"`、`rc:2`。

### 7.3 `rollback` / `commit`

失败或中断：

```json
{"v":1,"type":"rollback","reason":"command_failed","line":9,
 "shadow":"/abs/img.rfs-script.1234.shadow","original_intact":true,
 "audit_baseline":0,"audit_final":null,"ms":12.3}
```

终审失败：

```json
{"v":1,"type":"rollback","reason":"audit_failed","line":null,
 "shadow":"...","original_intact":true,
 "audit_baseline":0,"audit_final":3,"ms":45.6}
```

成功：

```json
{"v":1,"type":"commit","shadow":"...","original_intact":false,
 "audit_baseline":0,"audit_final":0,"ms":50.1}
```

### 7.4 `summary`（最后一条）

```json
{"v":1,"type":"summary","total":10,"ok":9,"failed":0,"interrupted":false,
 "stopped_at_line":null,"committed":true,"ms":123.4}
```

- `total` = 实际读到的命令行数（含失败行，不含注释/空行）；
- 失败时 `stopped_at_line` 指向首个失败行；
- `committed` 只有在终审通过并 `rename` 成功后才为 `true`。

---

## 8. 失败与中断语义

### 8.1 fail-fast

- 执行阶段首个 `ok:false` 立即停止读取后续已校验命令；
- 记录失败行号、命令、argv、`RC_*`、人类可读错误（stdout JSON + stderr 一行）；
- 丢弃影子，原镜像不变，退出 1；
- 预解析阶段的词法/白名单错误不进入执行：直接退出 2，零写入（§6.1 步骤 0）；
- **不提供 `--keep-going`**：失败后继续写只会产生更多需要回滚的中间态。

### 8.2 中断

- `SIGINT/SIGTERM` 只置 `sig_atomic_t` 标志；
- 脚本循环在命令边界退出；`rm -r` / `rm --batch` 内部在条目边界检查；
- 丢弃影子，原镜像不变；`summary.interrupted=true`，退出 1；
- `SIGKILL` 无法捕获：原镜像仍不变，影子可能残留（见 §6.4）。

### 8.3 幂等性

- 命令本身不承诺幂等：`mkdir` 已存在目录=成功；`rm` 缺失=失败；
  `put` 覆盖需 `--force`；
- 因为失败不提交，重试是安全的：重跑整个脚本即可，不需要“从断点继续”。

---

## 9. 安全边界

- 脚本是可执行计划：能删/改影子里的任意 RavenFS 路径，读调用者权限内的
  host 文件；不要执行不可信脚本；
- 没有 shell 展开 ⇒ 文件名不会变成命令；路径本身仍有破坏力；
- `--uid/--gid` 只影响 RavenFS DAC，不约束 host 文件访问；
- 原镜像在事务期间保持字节不变；这是 script 唯一的安全承诺，不是沙箱。

---

## 10. 与现有能力的关系

| 能力 | 关系 |
|---|---|
| `cpin` | 整棵树导入仍最优（~4,955 文件/s）；script 内直接调用 |
| `rm --batch` | 单命令批量删除原语；script 内以 `--batch <file>` 调用 |
| 单条写命令 | 与 script 共用同一派发器与语义 |
| `audit` | **不能**作为脚本命令；由引擎在基线/终审内部执行 |
| `serve` | 复用 script 的分词器/派发器/结果协议；只换输入输出传输层 |

---

## 11. 性能

| 项 | 目标 |
|---|---|
| 挂载次数 | 常数 3（原镜像只读基线、影子读写、影子只读终审），与命令数无关 |
| 10,000 条写命令 | 总耗时与 `cpin` 同量级；不重复装载元数据 |
| 影子创建 | reflink O(1)；回退复制 O(已用空间)，稀疏感知、有空间预检 |
| 内存 | 逐命令流式；不积累全量日志；结果逐条 flush |
| 审计成本 | 基线 + 终审各一次全盘 DFS；不可避免，是提交契约的一部分 |

> 性能验收不追求“比 cpin 更快”，而是消除 O(命令数) 次挂载，
> 并把回滚/审计成本固定为常数。

---

## 12. 验收标准（实现后必须逐项通过）

1. **写命令白名单（预解析）**：脚本中出现 `ls/stat/df/info/tree/find/hash/
   get/cpout/cat/audit/vmcore/pwrite/append` 任一项 → 退出 2；原镜像不变、
   不创建影子、不挂载写；
2. **成功提交**：合法脚本执行完 → 终审 bad=0 → 原路径内容被影子替换；
   重挂载 `audit bad=0`，文件树/内容与预期一致；
3. **失败回滚**：中途命令失败 → 退出 1；原镜像的 SHA-256 **逐字节不变**；
   影子被删除；对原镜像重挂载 audit 仍 PASS；
4. **终审回滚**：注入 `audit` 坏状态（测试钩子）→ 退出 1；原镜像不变；
   结果含 `rollback.reason="audit_failed"` 与 `audit_final>0`；
5. **错误定位**：失败结果包含正确的 `line`、`cmd`、`argv`、`rc_name`、`error`；
6. **fail-fast**：执行阶段失败行之后的命令未执行（可用“创建唯一文件”的命令验证）；
7. **SIGINT**：长脚本中途中断 → 退出 1、原镜像不变、影子清理、重挂载 audit PASS；
8. **shebang**：`#!rfs-script v1` 接受；`v2`/乱写 → 退出 2；
9. **镜像类型**：块设备/符号链接 → 退出 2；普通文件正常；
10. **影子模式**：reflink 与 copy 两条路径都能成功；copy 路径保留稀疏；
11. **JSONL 纯净**：stdout 每行可解析；命令输出只在 stderr；
12. **规模**：10,000 条写命令一次执行完成，挂载次数常数，audit PASS；
13. **回归脚本**：`tools/rfs_admin/selftest_script.sh` 入库，纳入里程碑出口。

---

## 13. 实现计划（规格冻结后）

### 13.1 必要重构

- 把 `main()` 的 `if (cmd == ...)` 派发抽成
  `int dispatch_command(RavenFS_juvenile &fs, const std::string &cmd,
                        const std::vector<std::string> &args)`；
  argv / script / 未来 serve 共用；
- `command_is_write()` 增加 `"script"`；
- 复用 D1 的 `RmSignalGuard` → `GracefulSignalGuard`，全局中断标志共用。

### 13.2 新增模块

| 位置 | 职责 |
|---|---|
| `tokenize_script_line()` | 行 → argv（§4.3），返回解析错误 |
| `script_validate()` | 预解析整份脚本：shebang、行/token、命令白名单；失败零写入 |
| `cmd_script()` | 解析参数、基线审计、影子事务、逐行执行、fail-fast、结果协议 |
| `script_emit()` | JSONL `begin/result/rollback/commit/summary` 写保存的 stdout fd |
| stdout 重定向 | `fflush` → `dup` 保存 → `dup2(stderr, stdout)` → 执行 → 恢复 |
| `shadow_create()` | `FICLONE` / 稀疏复制、空间预检、mode/uid/gid |
| `shadow_audit()` | 只读挂载影子 + `audit_dfs_root` + 汇总 bad 数 |
| `shadow_commit()` | `fsync` + `rename` + 清理 |
| `shadow_discard()` | 关闭 + `unlink` |

### 13.3 不改动

- `juvenile_god/*`、`include/ravenfs/*`：script 是工具层事务，不改 god；
- 写命令语义：script 只是顺序调用；
- 盘面契约：不新增字段。

### 13.4 文档同步

- 实现与规格同 commit：更新本文件状态、`01_base_draft.md` §1.1/§2.1、
  `README.md` 命令表；
- 新增 `selftest_script.sh` 并写进基础文档 §5.1。

---

## 14. 待设计方拍板

1. **基线脏卷策略**：基线 `audit bad>0` 一律拒绝（本规格默认），
   还是允许脏基线并在终审只比较“新增 bad”？
2. **影子创建回退**：允许“稀疏复制”回退（可能很慢/占空间），
   还是要求 reflink，否则直接拒绝？
3. **提交方式**：`rename` 原子替换（本规格默认，硬链接会指向旧 inode），
   还是成功后再把影子内容复制回原 inode（保硬链接但 O(size)）？
4. **影子命名/清理**：`<image>.rfs-script.<pid>.shadow` 是否可接受？
   是否需要 `--shadow <path>` 指定位置？
5. **终审故障注入**：是否允许一个仅测试用的环境变量/隐藏参数
   （如 `RFS_SCRIPT_TEST_FORCE_AUDIT_BAD`）来验证回滚路径？
6. **退出码**：基线脏卷/镜像类型不合法归 2（本规格默认），是否同意？
7. **`--` 终止符**：本轮不支持（已知限制），是否接受？
8. **预解析策略**：整份脚本预解析（词法/白名单错误零写入，本规格默认），
   还是流式解析（错误在行到达时才算，可能已执行前序命令）？
