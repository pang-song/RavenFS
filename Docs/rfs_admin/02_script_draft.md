# rfs_admin script 扩展规格（草案）

> 状态：**draft — 已实现并自测（2026-11-15），待冷却升 spec**
> 实现：`tools/rfs_admin/rfs_admin.cpp`（`script_preflight` / `cmd_script_run` /
> `dispatch_command`）；回归：`tools/rfs_admin/selftest_script.sh`（79 项）
> 前置：`01_base_draft.md`（基础功能契约）
> 目标读者：实现者（AI）、设计方
>
> **一句话：纯写命令顺序执行引擎；一次挂载；fail-fast；不做原子性/回滚；
> 镜像废了就重新 mkfs。**
>
> 设计方口径（2026-11-15）：
> - 刻意剪枝为**单纯的写命令顺序执行引擎**，**读命令坚决不允许**；
> - 命令集合严格按 `01_base_draft.md` §3.2 的写命令，**不做 `pwrite` / `append`**；
> - 太复杂的业务，基于上帝类（`RavenFS_juvenile`）自己二次开发；
> - **fail-fast，不接受 continue**；
> - **没有真实原子性需求**：这是实验盘上的 hack 手段；盘废了重新 `mkfs`，
>   不做命令级/脚本级回滚，不做影子镜像；
> - **audit 不在 script 内部执行**，由外部（AI/CI）主动调用；
> - `#!rfs-script v1` 头部准；
> - host 路径基于进程 CWD；脚本目录相对路径本轮不支持；
> - 结果协议**恒 JSONL**，不提供人类文本模式。

---

## 1. 目标与非目标

### 1.1 目标

1. 一个进程、**一次挂载**执行整份写命令序列，消除 O(命令数) 次挂载；
2. 命令语法与现有 CLI **完全一致**，不发明第二套语言；
3. fail-fast：第一条失败命令之后不再执行；
4. 精确的错误定位：`line / cmd / argv / RC_* / error`；
5. 给 AI 客户端纯净的 JSONL 结果（stdout）；
6. 为未来 `serve` 留复用点：同一分词器 + 同一派发器，只换传输层。

### 1.2 非目标（本版明确不做）

- ❌ **任何读命令**：`ls / stat / df / info / tree / find / hash / get /
  cpout / cat / audit / vmcore` 一律禁止；
- ❌ **audit 内嵌**：script 不跑基线审计、不跑终审；审计是外部步骤；
- ❌ **原子性 / 命令级回滚 / 整脚本事务 / 影子镜像 / 回滚日志 / 快照**：
  统统不做。失败后镜像可能处于部分修改状态，**预期动作是重新 mkfs**；
- ❌ **内容补丁原语**：不做 `pwrite` / `append` / `zero`；
  内容修改只有整文件 `put`（含 `--force`）与 `truncate`；
- ❌ REPL、网络服务、Unix socket、多客户端；
- ❌ shell 能力：变量、通配符、命令替换、管道、重定向、循环、条件、
  `include`、函数；
- ❌ 并发写；
- ❌ 在脚本内嵌套 `script` 或 `serve`；
- ❌ 用 stdin 承载文件内容（stdin 是脚本源）。

### 1.3 设计原则：实验盘心态

script 是**实验工具**，不是生产事务引擎：

> 操作序列跑成功 → 继续实验；
> 跑失败/中断/盘面异常 → 丢弃实验盘，重新 `mkfs`，再来一次。

因此不引入任何为“失败后恢复原状”服务的机制；代码与语义保持最小。

---

## 2. 形态选择

| 方案 | 判定 | 理由 |
|---|---|---|
| 每条命令一次进程 | ❌ | 重复挂载是本次事故的主成本 |
| 交互式 REPL | ❌ | AI 跨工具调用保持 stdin 打开 = 事实上的常驻服务 |
| 网络/socket 服务 | ⏸ | 同机无收益；留给 `serve`，且必须先有真实跨端客户端 |
| 原子事务/影子镜像 | ❌ | 无真实需求；实验盘废了重做即可 |
| **一次性脚本文件 + 一次挂载** | ✅ | 简单、直接、与 CLI 同语义 |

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

- `script` 归类为**写命令**：以读写挂载；`--readonly` 与 `script` 组合直接拒绝；
- 镜像类型与普通写命令一致：普通文件或（离线的）块设备；
- **只有 fail-fast**：失败即停，不接受 `--keep-going`；
- `--uid/--gid` 是进程级身份，脚本内不允许再出现；
- 脚本文件为空：无操作，直接退出 0（不挂载写）。

### 3.1 退出码

| 码 | 含义 |
|---|---|
| `0` | 所有命令返回成功（**不代表 audit 一定过**；audit 由外部执行） |
| `1` | 命令执行失败或被中断 |
| `2` | 用法错误、脚本文件打不开/读失败、词法/命令白名单校验失败、shebang 版本不支持、挂载失败 |

> 命令自身返回 2（路径/用法错误）在脚本内记为**该行失败**，最终退出 1，
> 不升级为进程级 2。只有“还没开始执行”的错误才是 2。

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

- 存在时必须精确为 `#!rfs-script v1`；未知版本 → 执行前退出 2；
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
| 删除 | `rm [-r] [--shred] <path>`、`rm --batch <list> --fail-fast` |
| 导入 | `cpin <hostdir> <fspath> [--force]` |

即 `01_base_draft.md` §3.2 的全部写命令，**一条不多、一条不少**。

### 5.2 禁止

- 所有读命令（§1.2 列表），包括 `audit`；
- `pwrite` / `append` / `zero` 等未定义命令；
- `script` / `serve` / `--help`；
- 任何命令的 `--stdin`；
- 脚本内出现 `--uid / --gid / --json / --readonly`（进程级选项）；
- `rm --batch` **不带 `--fail-fast`**（脚本整体 fail-fast，禁止条目级 continue）。

违规在**预解析阶段**拒绝：退出 2，零写入、不挂载写。

### 5.3 内容修改的边界

- `put`：整文件创建/替换（`--force` 先 `truncate(0)`，非原子）；
- `truncate`：截断/扩展（扩展为稀疏零）；
- **没有部分改写**：要改 8 GiB 文件里的 512B，只能生成新的 8 GiB host
  文件再 `put --force`，或基于上帝类二次开发；
- 这是刻意剪枝的代价，换来实现简单、语义可审计。

---

## 6. 执行模型

### 6.1 总体流程

```
0. 预解析整份脚本：shebang/行/token/命令白名单   —— 任一错误 → 退出 2，零写入
1. 以读写挂载目标镜像（一次）
2. 逐行执行已校验的写命令（fail-fast）
3. 失败即停；close_fs 正常析构提交已落盘的部分
4. 退出；由外部执行 audit 判定
```

关键点：

- **先校验、后执行**：词法错误/未知命令/读命令在预解析阶段拒绝，
  此时还没有挂载、没有写入；
- **一次挂载**，与命令条数无关；
- **无回滚**：失败前已成功的命令保留；失败命令自身可能留下部分修改；
- **不跑 audit**：是否干净由外部主动执行；
- 失败/中断后的推荐动作：**丢弃实验盘，重新 `mkfs`，重新灌入。**

### 6.2 失败后的镜像状态

- **不保证**回到命令执行前，**不保证** audit 干净；
- 不清理半成品、不恢复目录项、不释放“理论上该释放”的块；
- `put --force` 中途失败 → 可能留下部分文件；
- `rm` 若回收失败 → 可能留下孤儿块/inode（audit 会报 leak）；
- `cpin` 中途失败 → 可能留下部分已导入的树；
- 这些都不是 bug：实验盘直接重建即可。

### 6.3 stdout / stderr

- **stdout 只承载 JSONL 结果**（§7）；
- 每条命令执行期间，把进程 stdout 临时重定向到 stderr
  （`dup` 保存协议 fd → `dup2(stderr, stdout)` → 执行 → 恢复）；
- 命令的人类可读输出、进度、错误都落在 stderr；
- `--json` 在 script 下是冗余开关（结果恒 JSONL），接受但不改变行为。

### 6.4 信号

- `SIGINT/SIGTERM` 只置 `sig_atomic_t` 标志；
- 脚本循环在**命令边界**退出；长命令（`put`/`cpin`/`rm -r`/`rm --batch`）
  在 1 MiB 块或条目边界检查标志，尽快返回失败；
- 不做回滚；正常 `close_fs()` 提交已落盘的部分；
- 结果 `interrupted=true`，退出 1；外部 audit 可选；
- 失败/中断后**重建实验盘**。

---

## 7. 结果协议（JSONL，恒开）

stdout 每行一个 JSON 对象，UTF-8，`\n` 结尾，逐条 flush。
**不提供人类文本模式**；脚本由 AI 写，结果由 AI 读。

### 7.1 `begin`

```json
{"v":1,"type":"begin","image":"/path/img","readonly":false,"pid":1234}
```

### 7.2 `result`（每条执行的命令一条）

成功：

```json
{"v":1,"type":"result","seq":3,"line":7,"cmd":"put",
 "argv":["/host/a.bin","/src/a.bin"],
 "ok":true,"rc":0,"error":null,"ms":0.42}
```

失败：

```json
{"v":1,"type":"result","seq":4,"line":9,"cmd":"cpin",
 "argv":["/host/tree","/src/tree"],
 "ok":false,"rc":12,"rc_name":"RC_ERR_STATE",
 "error":"cpin /host/tree → /src/tree: ...","kind":"exec","ms":1.03}
```

字段：`v/type/seq/line/cmd/argv/ok/rc/rc_name/error/kind/ms`；
`kind` ∈ `exec` / `interrupt`；**没有 rollback 字段**。

预解析/预执行错误（未挂载、未写入）：

```json
{"v":1,"type":"fatal","kind":"parse","line":9,"cmd":"ls","argv":["/"],
 "rc":2,"rc_name":"SCRIPT_PARSE","error":"命令 'ls' 不是写命令","ms":0}
```

`result` 只描述**实际执行过**的命令；预解析失败用 `fatal`，没有 `result`。

### 7.3 `summary`（最后一条）

```json
{"v":1,"type":"summary","total":10,"ok":9,"failed":1,"interrupted":false,
 "stopped_at_line":9,"partial":true,"ms":123.4}
```

- `total` = 预解析得到的命令行数（含失败行，不含注释/空行）；
- `ok` / `failed` 互斥；
- `stopped_at_line` 正常读完为 `null`；
- `partial` = `true` 表示镜像可能处于部分修改状态（有失败/中断）；
  这只提示“建议重建实验盘”，**不表示工具会修复**；
- **summary 不包含 audit 结果**：审计是外部步骤。

---

## 8. 失败与中断语义

### 8.1 fail-fast

- 执行阶段首个 `ok:false` 立即停止后续命令；
- 记录失败行号、命令、argv、`RC_*`、人类可读错误（stdout JSON + stderr 一行）；
- 正常析构提交已落盘的部分；退出 1；
- 不提供 `--keep-going`；`rm --batch` 在脚本内必须带 `--fail-fast`；
- 预解析阶段的词法/白名单错误不进入执行：直接退出 2，零写入。

### 8.2 中断

- `SIGINT/SIGTERM` → 当前命令边界退出（长命令在块/条目边界检查）；
- 不做回滚；正常析构；
- `summary.interrupted=true`、`partial=true`，退出 1；
- 建议重建实验盘。

### 8.3 重试

- 失败后**不要尝试断点续跑**；
- 推荐流程：`mkfs -f` 重建 → 重新灌入夹具 → 重跑完整脚本；
- 脚本作者（AI）按新的空盘状态重新生成计划即可。

---

## 9. 安全边界

- 脚本是可执行计划：能删/改目标镜像里的任意 RavenFS 路径，读调用者权限内的
  host 文件；不要执行不可信脚本；
- 没有 shell 展开 ⇒ 文件名不会变成命令；路径本身仍有破坏力；
- `--uid/--gid` 只影响 RavenFS DAC，不约束 host 文件访问；
- script 不提供任何回滚/恢复/安全承诺；实验盘请自行备份或重建。

---

## 10. 与现有能力的关系

| 能力 | 关系 |
|---|---|
| `cpin` | 整棵树导入仍最优（~4,955 文件/s）；script 内直接调用 |
| `rm --batch` | 单命令批量删除原语；script 内以 `--batch <file> --fail-fast` 调用 |
| 单条写命令 | 与 script 共用同一派发器与语义 |
| `audit` | **不能**作为脚本命令；由外部主动调用 |
| `serve` | 复用 script 的分词器/派发器/结果协议；只换传输层 |

---

## 11. 性能

| 项 | 目标 |
|---|---|
| 挂载次数 | **1 次**（读写），与命令数无关 |
| 10,000 条写命令 | 总耗时与 `cpin` 同量级；不重复装载元数据 |
| 内存 | 预解析命令驻留（上限 1M 条）；执行逐命令流式；不积累日志 |
| 失败成本 | 只损失本次已做的写操作；重建实验盘即可 |

---

## 12. 验收标准（实现后必须逐项通过）

1. **写命令白名单（预解析）**：脚本中出现 `ls/stat/df/info/tree/find/hash/
   get/cpout/cat/audit/vmcore/pwrite/append` 任一项 → 退出 2；原镜像不变、
   不挂载写；
2. **成功执行**：合法脚本执行完 → 退出 0；外部 `audit bad=0`；文件树/内容
   与预期一致；
3. **fail-fast**：第 N 行命令失败 → 退出 1；第 N+1 行及以后未执行；
   结果含正确的 `line/cmd/argv/rc_name/error`；
4. **失败后重建路径**：失败镜像（允许 audit bad）→ `mkfs -f` 重建 →
   重新灌入夹具 → `audit PASS`；证明“废了就重做”的闭环可行；
5. **SIGINT**：长脚本中途中断 → 退出 1、`interrupted=true/partial=true`；
   随后 `mkfs -f` 重建可用；
6. **shebang**：`#!rfs-script v1` 接受；`v2`/乱写 → 退出 2；
7. **JSONL 纯净**：stdout 每行可解析；命令输出只在 stderr；无人类文本模式；
8. **规模**：10,000 条写命令一次执行完成，挂载次数 1，外部 `audit` PASS；
9. **`rm --batch`**：脚本内不带 `--fail-fast` → 预解析退出 2；
10. **无回滚产物**：执行后目录里不出现 `.shadow`/临时镜像文件；
11. **回归脚本**：`tools/rfs_admin/selftest_script.sh` 入库，纳入里程碑出口。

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
| `cmd_script()` | 解析参数、一次挂载、逐行执行、fail-fast、结果协议 |
| `script_emit()` | JSONL `begin/result/fatal/summary` 写保存的 stdout fd |
| stdout 重定向 | `fflush` → `dup` 保存 → `dup2(stderr, stdout)` → 执行 → 恢复 |

### 13.3 不改动

- **不引入回滚/影子/快照代码**；
- **不为此修改 god**；
- 写命令语义：script 只是顺序调用；
- 盘面契约：不新增字段。

### 13.4 文档同步

- 实现与规格同 commit：更新本文件状态、`01_base_draft.md` §1.1、
  `README.md` 命令表；
- 新增 `selftest_script.sh` 并写进基础文档 §5.1。

---

## 14. 已定事项（无需再拍）

- 结果恒 JSONL，无人类文本模式；
- 无原子性/回滚/影子镜像；
- 一次挂载；
- 仅 fail-fast，`rm --batch` 必须带 `--fail-fast`；
- 预解析整份脚本，语法/白名单错误零写入；
- 空脚本直接退出 0；
- `--` 终止符本轮不支持；
- 镜像类型与普通写命令一致（普通文件或离线块设备）。

## 15. 仍需确认

1. 失败/中断后“重新 `mkfs`”作为标准恢复手段，是否写进 README 的推荐流程？
2. 是否允许外部 audit 在失败镜像上直接跑（不强制先重建），以便定位问题？
3. `rfs_admin script` 是否需要 `--progress N`（默认 1000，stderr），
   还是完全静默、只看最终 summary？

## 16. 实现备注（2026-11-15）

实现与规格的已知差异/补充，均属**呈现层**，不改变执行语义：

1. `rc` / `rc_name`：命令函数返回的是进程退出码（0/1/2），不是
   `result_code_t`。故 `rc_name` 映射为 `RC_OK` / `EXEC_FAIL`（1）/
   `RC_ERR_STATE`（2，路径/用法/I/O）；`error` 字段由 `errf` 捕获的命令
   首条诊断原文（命令自身的 `RC_*` 名称仍写在各命令的 stderr 输出里）。
2. 空脚本：只发一条 `summary`（`total=0`），不发 `begin`，不挂载。
3. `fatal.kind` 在规格示例的 `parse` 之外，补 `io`（脚本打不开/读失败）、
   `usage`（参数个数错）、`mount`（挂载失败）三种“还没开始执行”的错误。
4. `rm --batch` 的清单路径同样按进程 CWD 解析（与 `put` host 路径一致）。
5. 实现落点：`dispatch_command()` 单一派发器；`GracefulSignalGuard` 由原
   `RmSignalGuard` 泛化，`g_interrupted` 由 `rm --batch` 与 `script` 共用；
   `put` / `cpin` 的 1 MiB 块与条目边界也检查中断标志。
6. 实测（build_v20，Release，NVMe 上普通镜像文件）：
   - 10,000 put + 101 mkdir：一次挂载 181 ms，audit PASS；
   - 50,500 条写命令：915 ms，audit PASS；
   - 等价工作量逐条进程调用（400 次挂载）：1300 ms → script 13 ms（≈100×）；
   - `selftest_script.sh` 79 项全过；`selftest_batch_rm.sh` 23 项全过（无回归）。
