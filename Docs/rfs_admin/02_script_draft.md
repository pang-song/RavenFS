# rfs_admin script 扩展规格（草案）

> 状态：**draft — 规格先行，尚未实现**（2026-11-15 立）
> 前置：`01_base_draft.md`（基础功能契约）
> 目标读者：实现者（AI）、设计方、未来的 `serve` 传输外壳
>
> 一句话：**一次挂载、一次提交、逐行命令、内容可改**。
> 不是 shell，不是 REPL，不是网络协议，不引入第二套文件系统语义。

---

## 1. 背景与目标

### 1.1 真实需求

`ses_e21b1bb6dffeG0RxmWlQZS5P5s` 暴露的需求不是“缺一个服务器”，而是：

- 一次挂载下执行**大量、异构**的文件操作；
- 不只路径操作，还要**改文件内容**（造盘、打补丁、截断、替换）；
- 避免“一条路径一次挂载”的线性成本（48,570 次 `rm` = 18 分 55 秒）。

D1（`rm --batch`）解决了“批量删路径”，但它是**单一命令**。造盘/改盘还需要
`mkdir → put → pwrite → truncate → chmod → rm → audit` 这样的**混合序列**。

### 1.2 目标

1. 一个进程内完成整份操作序列，只挂载/卸载一次；
2. 命令语法与现有 CLI **完全一致**，不发明新语言；
3. 内容修改走流式原语（`pwrite` / `append` / `put` / `truncate`），不整文件回读；
4. 给 AI 客户端稳定的机器可读结果（JSONL），可定位失败行；
5. 失败/中断后镜像仍可挂载、`audit` 无新增 bad（正常提交已完成的命令）；
6. 为未来 `serve` 留出复用点：**同一派发器 + 同一命令语法**，传输层另接。

### 1.3 非目标（本版明确不做）

- ❌ REPL / 交互式会话（AI 的每次工具调用是一次进程，脚本文件正好一拍即合）；
- ❌ 网络服务 / Unix socket / 多客户端（留到 `serve`，且必须先有真实客户端）；
- ❌ shell 能力：变量、通配符展开、命令替换、管道、重定向、循环、条件、
  `include`、函数；
- ❌ 事务 / 回滚 / 快照；
- ❌ 并发写；
- ❌ 在脚本内嵌套 `script` 或 `serve`；
- ❌ 在脚本内用 stdin 承载文件内容（stdin 是脚本源/协议通道）。

---

## 2. 形态选择（为什么是“一次性脚本文件”）

| 方案 | 判定 | 理由 |
|---|---|---|
| 每条命令一次进程 | ❌ | 重复挂载是本次事故的主成本 |
| 交互式 REPL | ❌ | AI 跨工具调用保持 stdin 打开 = 事实上的常驻服务，复杂度陡增 |
| 网络/Unix socket 服务 | ⏸ | 客户端与镜像同机时没有收益；留到有跨端需求 |
| **一次性脚本文件** | ✅ | 一次调用、一次挂载、天然适配 AI 的“生成计划 → 执行 → 看结果” |

脚本可以是文件，也可以是 stdin 管道：

```bash
rfs_admin img script plan.rfs
rfs_admin img script - <<'EOF'
...
EOF
```

> `script -` 时 stdin 被脚本占用，因此脚本内禁止一切 `--stdin` 选项。

---

## 3. 调用方式

```
rfs_admin <image> [--uid N] [--gid N] script [--keep-going] <file|->
```

- `script` 归类为**写命令**：以读写挂载；`--readonly` 与 `script` 组合直接拒绝；
- `--uid/--gid` 是进程级身份，必须在启动时给出，脚本内不允许再出现；
- `--keep-going`：命令失败后继续执行后续行；默认 **fail-fast**；
- 不接受位置路径与脚本文件混用；脚本文件为空是合法的（0 条命令，退出 0）。

### 3.1 退出码

| 码 | 含义 |
|---|---|
| `0` | 所有命令成功，脚本读完 |
| `1` | 至少一条命令失败（含 `audit` bad / `rm --batch` 部分失败）；或被中断 |
| `2` | 脚本文件打不开/读失败、shebang 版本不支持、全局用法错误、挂载失败 |

> 单个命令返回 2（用法/路径错误）在脚本内视为**该行失败**，脚本最终退出 1，
> 不升级为进程级 2。只有“还没开始执行”的错误才是 2。

---

## 4. 词法与语法

### 4.1 行模型

- 一行 = 一条命令；物理行号从 1 开始，用于结果定位；
- 行尾 `\r` 自动去掉（兼容 CRLF）；
- 空行、仅空白行忽略；
- **整行注释**：首个非空白字节是 `#`；不支持行内注释
  （`#` 可能是文件名的一部分）；
- **无续行**：行尾 `\` 是字面反斜杠或转义，不做跨行拼接；
- NUL 字节 → 该行解析错误；
- 单行上限 64 KiB，单行最多 256 个 token，单 token 上限 64 KiB。

### 4.2 可选 shebang

第一行允许：

```
#!rfs-script v1
```

- 存在时必须是这个精确形式（`v1`）；未知版本 → 挂载前退出 2；
- 不存在时按 v1 处理；
- 仅作为版本标记，不支持直接 `./plan.rfs` 执行。

### 4.3 分词（POSIX 子集，字节保真）

- token 之间用空格/制表符分隔；
- 单引号 `'...'`：内部全部字面，不能包含 `'`；
- 双引号 `"..."`：内部字面，仅 `\"` 与 `\\` 是转义，其余反斜杠字面保留；
- 引号外 `\x`：转义下一个字节（含空格、引号、反斜杠）；行尾孤立 `\` → 解析错误；
- **不展开**任何东西：`$VAR`、`~`、`*`、`?`、`[`、`` ` ``、`$(...)`
  全部按字面字节保留；
- `;`、`&&`、`||`、`|`、`>`、`<` 不是操作符，按普通字节处理；
- 引号内的空格/制表符/`#` 均为字面。

> 结果：`argv` 可无损表达含空格、引号、`#`、`$` 的路径；
> 拒绝一切 shell 注入面。

### 4.4 命令语法

```
<command> [arg ...]
```

- `<command>` 必须是基础层已存在的命令名（见 §5）；
- 参数与选项规则**与 argv 调用完全一致**，由同一个派发器解析；
- 路径语义同基础层：根相对、`..` 拒绝、`/` 拒绝删除；
- 当前 CLI 没有 `--` 终止符：以 `-` 开头的路径分量暂不能表达（见 §14）。

---

## 5. 命令集

### 5.1 允许

| 类别 | 命令 |
|---|---|
| 元数据写 | `mkdir` / `chmod` / `chown` |
| 内容写 | `put` / `pwrite` / `append` / `truncate` |
| 删除 | `rm`（含 `--batch <file>`；**禁止 `--stdin`**） |
| 批量导入 | `cpin` |
| 读/校验 | `df` / `info` / `ls` / `stat` / `tree` / `find` / `hash` / `get <path> <hostfile>` / `cpout` / `audit` / `vmcore` |

- 读命令允许出现（尤其 `audit` 作为收尾闸门），但其**普通输出走 stderr**，
  不进入结果协议（见 §6.3）；
- `get` 只允许写 host 文件；`get --stdout`、`cat` 禁止（二进制会污染协议通道）。

### 5.2 禁止

- `script`（禁止嵌套）、`serve`（未来）、`--help`；
- 任何命令的 `--stdin`；
- 脚本内出现 `--uid / --gid / --json / --readonly`（进程级选项）；
- 空命令名。

违规按**该行失败**处理（不是进程级 2）。

---

## 6. 执行模型

### 6.1 一次挂载、顺序执行

- 启动时挂载一次，读完整个脚本后才析构；
- 严格按行顺序执行，无并行、无流水线；
- 命令之间不重置 cwd（没有 cwd 概念）、不保留 shell 状态；
- 每条命令执行前检查中断标志。

### 6.2 提交与失败

- 唯一提交点仍是 `close_fs()`（正常结束、失败结束、SIGINT 收尾都会走到）；
- **不是事务**：第 N 行失败时，前 N-1 行的修改已经生效并会提交；
- 单条命令内部若承诺回滚（如 `put` 新建目标的半成品回滚），按基础层语义；
  跨命令不回滚；
- 推荐用法：在**一次性镜像副本**上跑脚本；失败就丢弃副本重来，
  成功则以 `audit` 收尾。

### 6.3 stdout / stderr 分工

脚本模式下：

- **stdout 只承载结果协议**（§7 的 JSONL）；
- 每条命令执行期间，把进程 stdout 临时重定向到 stderr
  （`dup` 保存协议 fd → `dup2(stderr, stdout)` → 执行 → 恢复）；
- 因此 `ls/stat/df/audit` 的人类可读输出出现在 stderr；
- `--json` 是进程级开关，但**不影响**结果协议：脚本模式的结果记录恒为 JSONL；
  命令自身的 JSON 输出（若带 `--json`）也会落在 stderr。

> 这样 AI 只需解析 stdout 的一行一条 JSON，不会被命令输出插花。

### 6.4 信号

- 复用 D1 的优雅信号收尾：`SIGINT/SIGTERM` 只置 `sig_atomic_t` 标志；
- 脚本循环在**命令边界**退出；`rm -r` / `rm --batch` 内部也在条目边界检查；
- 退出前正常 `close_fs()`，提交已完成命令；
- 结果汇总标记 `interrupted=true`，退出码 1；
- `SIGKILL` 仍不安全（无 journal），文档必须写清。

---

## 7. 结果协议（JSONL）

stdout 每行一个 JSON 对象，UTF-8，`\n` 结尾，逐条 flush。

### 7.1 `begin`

```json
{"v":1,"type":"begin","image":"/path/img","readonly":false,"pid":1234}
```

### 7.2 `result`（每条执行的命令一条）

```json
{"v":1,"type":"result","seq":3,"line":7,"cmd":"pwrite",
 "argv":["/src/blob.bin","4096","/tmp/patch.bin"],
 "ok":true,"rc":0,"error":null,"ms":0.42}
```

失败示例：

```json
{"v":1,"type":"result","seq":4,"line":9,"cmd":"put",
 "argv":["/tmp/a.bin","/src/a.bin"],
 "ok":false,"rc":12,"rc_name":"RC_ERR_STATE",
 "error":"put /src/a.bin: ...","kind":"exec","ms":1.03}
```

解析错误示例（该行未执行）：

```json
{"v":1,"type":"result","seq":4,"line":9,"cmd":null,
 "argv":[],"ok":false,"rc":2,"rc_name":"SCRIPT_PARSE",
 "error":"unterminated double quote","kind":"parse","ms":0}
```

字段约定：

| 字段 | 说明 |
|---|---|
| `v` | 协议版本，固定 `1` |
| `type` | `begin` / `result` / `summary` |
| `seq` | 已执行命令序号（解析失败也占一个 seq） |
| `line` | 脚本物理行号（1 基） |
| `cmd` | 命令名；解析失败为 `null` |
| `argv` | 分词后的参数（不含命令名） |
| `ok` | `rc == 0` |
| `rc` | 命令返回值；解析错误固定 2 |
| `rc_name` | `RC_*` 名称；解析错误为 `SCRIPT_PARSE` |
| `error` | 人类可读错误；成功为 `null` |
| `kind` | `exec` / `parse` / `interrupt`（仅失败时出现） |
| `ms` | 该条耗时（毫秒，浮点） |

### 7.3 `summary`（最后一条）

```json
{"v":1,"type":"summary","total":10,"ok":9,"failed":1,"interrupted":false,
 "stopped_at_line":9,"keep_going":false,"ms":123.4}
```

- `total` = 实际读到的命令行数（含失败行，不含注释/空行）；
- `ok` / `failed` 计数互斥；
- `stopped_at_line` 正常读完为 `null`；
- 中断时 `interrupted=true`，`kind` 的最后结果可为 `interrupt`。

---

## 8. 内容修改原语

### 8.1 `put`（已有，整文件写）

```
put <hostfile> <fspath> [--force] [--mkdirs]
```

- 语义不变：1 MiB 块流式写；目标存在时必须 `--force`；
- `--force` 先 `truncate(0)`，非原子；覆盖失败可能留下半成品（基础层已声明）。

### 8.2 `pwrite`（新增，原地补丁）

```
pwrite <fspath> <offset> <hostfile> [--src-offset N] [--length N]
```

- 从 host 文件偏移 `--src-offset`（默认 0）读最多 `--length` 字节
  （默认 = host 文件剩余长度），写入 RavenFS 文件 `fspath` 的 `offset`；
- 语义对齐 POSIX `pwrite`（底层即 `direct_file_pwrite`）：
  - `length == 0` → 无操作；
  - `offset` 可大于当前 EOF → 空洞补零，文件扩展；
  - `offset + length` 溢出 → 错误；
  - 目标必须是普通文件；
- 1 MiB 分块流式，不整文件驻留内存；
- 失败语义与 `put` 相同：已写入的部分不回滚（无 journal）。

数字参数：十进制；允许 `0x` 前缀十六进制（便利 AI 计算）。

### 8.3 `append`（新增，尾部追加）

```
append <fspath> <hostfile>
```

- = 读目标当前 `size` → `pwrite` 到 EOF；
- 目标必须存在且是普通文件；不存在则失败（不隐式创建）；
- 并发下非原子，但本工具离线单写者，不引入锁。

### 8.4 `truncate`（已有）

```
truncate <path> <size>
```

- 截断/扩展；扩展为稀疏零；目标必须是普通文件；
- 与 `pwrite` 越界扩展语义一致。

### 8.5 内容来源

- 一律来自 **host 文件**；host 路径按 rfs_admin 进程的 CWD 解析，
  **不是**脚本文件所在目录；
- 不展开 `~`、环境变量；建议 AI 用绝对路径；
- 不支持 `put --stdin` / `pwrite -` / `get --stdout`（协议通道冲突，见 §1.3）。

### 8.6 组合示例：造盘 + 改内容

```
#!rfs-script v1
mkdir -p /src
cpin /host/tree /src/tree
put /host/header.bin /src/blob.bin
pwrite /src/blob.bin 4096 /host/patch0.bin
pwrite /src/blob.bin 131072 /host/patch1.bin --length 512
append /src/blob.bin /host/tail.bin
truncate /src/blob.bin 8589934592
chmod 600 /src/blob.bin
audit
```

---

## 9. 失败与中断语义

### 9.1 默认 fail-fast

- 首个 `ok:false` 即停止读取后续行；
- 已执行命令正常提交；`summary.stopped_at_line` 指向失败行；
- 退出 1。

理由：脚本是依赖序列（`mkdir` 失败后 `put` 只会级联报错）；
与 `rm --batch` 的默认 `continue` 不同，后者的条目彼此独立。

### 9.2 `--keep-going`

- 失败后继续；最终有任何失败即退出 1；
- 用于“清理/探测”型脚本；不建议用于造盘主流程。

### 9.3 幂等性

- 命令本身不承诺幂等：`mkdir` 已存在目录 = 成功；`rm` 缺失 = 失败
  （`rm --batch` 的父目录覆盖跳过除外）；`put` 覆盖需 `--force`；
- 脚本要可重放，需由作者（AI）自己保证前提，或在脚本开头清理。

### 9.4 中断

- `SIGINT/SIGTERM` → 当前命令边界退出（`rm -r`/batch 内部条目边界）；
- 结果记录 `kind:"interrupt"`，`summary.interrupted=true`，退出 1；
- 已完成命令提交；重挂载后 `audit` 必须仍为 `bad=0`（D1 已验证同款收尾）。

---

## 10. 安全边界

- 脚本是**可执行计划**，不是数据：能删/改任意 RavenFS 路径、读写调用者
  权限内的任意 host 文件；不要执行不可信脚本；
- 没有 shell 展开 ⇒ 文件名不会变成命令；但路径本身仍有完整破坏力；
- `--uid/--gid` 只影响 RavenFS DAC，不约束 host 文件访问；
- 不提供沙箱、不提权、不改变镜像独占前提。

---

## 11. 与现有能力的关系

| 能力 | 关系 |
|---|---|
| `cpin` | 批量**整棵树导入**仍然最优（~4,955 文件/s）；script 负责混合操作与内容补丁 |
| `rm --batch` | 仍是单命令批量删除原语；script 内可直接调用（`--batch <file>`） |
| 单条命令 | 与 script 共用同一派发器和语义；script 不是第二实现 |
| `audit` | script 的收尾闸门；`audit` 失败即脚本失败 |
| 未来 `serve` | 复用 script 的分词器/派发器/结果协议；只替换输入输出传输层 |

---

## 12. 性能目标

| 场景 | 目标 |
|---|---|
| 10,000 条混合命令（mkdir/put/pwrite/rm） | 一次挂载；总耗时与 `cpin` 同量级，不随命令数重复装载元数据 |
| 8 GiB 文件 `pwrite` 补丁 | 常驻内存不随文件大小增长（1 MiB 块流式） |
| 结果输出 | 每条 flush，AI 可流式消费；不积累全量日志 |
| 挂载次数 | 恒为 1（`begin.image` + 进程生命周期可验证） |

> 性能验收不追求“比 cpin 更快”，而是**消除 O(命令数) 次挂载**。

---

## 13. 验收标准（实现后必须逐项通过）

1. **单挂载证明**：脚本执行 N 条命令，`strace -f -e trace=openat` 只打开镜像
   一次（或 `begin` 记录 + 进程内计数器 = 1）；
2. **等价性**：script 序列 vs 等价逐条命令，在孪生镜像上
   `ls -lR` / `df` / `audit` / `hash` 逐字节一致；
3. **内容语义**：`pwrite` 中间覆盖、越过 EOF 扩展（空洞读回为 0）、
   `--src-offset/--length`、零长 no-op、`append` 与 `put --force` 对拍；
4. **fail-fast**：第 N 行失败 → 停在 N，`summary.stopped_at_line=N`，退出 1；
   `--keep-going` 继续执行并正确计数；
5. **解析错误**：未闭合引号、`..`、`rm /`、嵌套 `script`、`--stdin` →
   该行 `kind:"parse"`/`kind:"exec"` 失败，退出 1；
6. **stdout 纯净**：所有 stdout 行可被 JSON 解析；命令输出只在 stderr；
7. **SIGINT**：长脚本中途中断 → `interrupted=true`、退出 1、重挂载 audit PASS；
8. **audit 闸门**：末行 `audit` 在坏镜像上使脚本退出 1；
9. **大文件**：8 GiB 稀疏/流式 `pwrite` 不 OOM（RSS 上限可观测）；
10. **回归脚本**：`tools/rfs_admin/selftest_script.sh` 入库，纳入里程碑出口。

---

## 14. 实现计划（规格冻结后再动代码）

### 14.1 必要重构

- 把 `main()` 的 `if (cmd == ...)` 派发抽成
  `int dispatch_command(RavenFS_juvenile &fs, const std::string &cmd,
                        const std::vector<std::string> &args)`
  argv / `script`（未来 `serve`）共用；
- `command_is_write()` 增加 `"script"`；
- 复用并重命名 D1 的 `RmSignalGuard` → `GracefulSignalGuard`，全局中断标志共用。

### 14.2 新增模块

| 位置 | 职责 |
|---|---|
| `tokenize_script_line()` | 行 → argv（§4.3），返回解析错误 |
| `cmd_script()` | 读文件/stdin、逐行执行、fail-fast、计数、信号检查 |
| `script_emit()` | JSONL 结果记录（begin/result/summary），写保存的 stdout fd |
| stdout 重定向 | `fflush` → `dup` 保存 → `dup2(stderr, stdout)` → 执行 → 恢复 |
| `pwrite` / `append` | 基于 `direct_file_pwrite` + `InodeSession` 读 size；1 MiB 分块 |

### 14.3 不改动

- `juvenile_god/*`、`include/ravenfs/*`：script 是工具层能力；
- `rm --batch` 语义：script 只是调用它；
- 盘面契约：不新增字段。

### 14.4 文档同步

- 实现与规格同 commit：更新本文件状态、`01_base_draft.md` §1.1、
  `README.md` 命令表；
- 新增 `selftest_script.sh` 并写进基础文档 §5.1。

---

## 15. 待设计方拍板

1. **默认失败策略**：fail-fast（本规格建议）还是 continue？
2. **结果协议**：脚本模式恒 JSONL（本规格建议），还是仅 `--json` 时 JSONL、
   否则人类文本？
3. **读命令输出**：允许读命令（输出到 stderr）参与脚本，还是 v1 只允许写命令，
   读/校验靠独立只读调用？
4. **命令命名**：`pwrite` / `append` 是否合适？是否需要 `zero <path> <off> <len>`？
5. **shebang**：`#!rfs-script v1` 是否需要（版本化），还是完全不要头部？
6. **host 路径基准**：进程 CWD（本规格建议）还是脚本文件目录？
7. **`--` 终止符**：是否本轮就支持以 `-` 开头的路径？
8. **`serve` 时机**：确认“script 稳定 + 真实跨端客户端”之前不启动？
