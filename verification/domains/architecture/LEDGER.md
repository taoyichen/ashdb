# 宏观架构边界与依赖 —— 验证台账

R3：**绿必须带来源，红必须被观察过**。没红过的模型视同不存在；
没有绑定的模型视同不约束代码。

## 登记格式

每个模型一节，必须写全：

- **模型文件**：路径（文件名 = 模型名，机械对应）
- **工具与版本**
- **命题**：它证明什么（引用 CHARTER 的行）
- **绿证据**：状态数 / scope / 定理名 + 跑参 + HEAD 哈希
- **红证据**：变异夹具是什么、观察到哪条断言变红
- **绑定形式**：`extraction-oracle` / `test-vector-corpus` /
  `argued-correspondence`（后者必须附到期日）
- **绑定的红证据**：故意改坏代码后，哪条检查变红

## 模型

### M-ARCH-1 模块依赖图

- **模型文件**：
  - `models/alloy/ModuleDependenciesSignatures.als` —— 词汇 + 八条命题（唯一定义点）
  - `models/alloy/ModuleDependencies.als` —— 对真实图检查（全部必须 UNSAT）
  - `models/alloy/ModuleDependenciesRefutability.als` —— 反空洞探针（全部必须 SAT）
  - `models/alloy/ModuleDependenciesFacts.als` —— **机器生成**，每次门禁重新抽取
  - `acknowledged-back-edges.txt` —— 允许成环的边的规范面（当前 1 行）
- **工具与版本**：Alloy Analyzer 6.2.0（`alloy exec`，SAT4J）；
  抽取用 ast-grep 0.45.0（tree-sitter Rust）+ `cargo clippy` 名称解析。

#### 事实从哪来（没有一条是手写的）

`scripts/extract-module-graph.py`，四个可观察面：

| 面 | 取什么 | 为什么是它 |
| --- | --- | --- |
| `Cargo.toml` | crate target 集（隐含 `[lib]` + 每个 `[[bin]]`）、`[*dependencies]` 表 | crate 边界的规范面 |
| `Cargo.lock` | 解析出的包集合 | 依赖可以绕过 manifest 表进到 lock |
| ast-grep（tree-sitter） | `mod` / `use` 声明、`scoped_identifier`、`scoped_type_identifier` | 本仓库的 use 形式含别名、嵌套组、`self`；按行正则会读错，而"拼写集合不封闭"是本仓库最常复发的教训（R5） |
| `cargo clippy --force-warn clippy::disallowed_methods` | 哪些模块调用了 `scripts/choke-primitives.txt` 里的原语 | **名称解析事实**，对导入形式、别名、拼写、以及任何 `allow`/`expect` 压制免疫；与 `scripts/liveness-choke-check.sh` 同一机制、同一理由 |

抽取结果（HEAD `503b674`）：**3 个 crate target、19 个模块、51 条依赖边、
2 个模块调用被禁原语（两个 `fsops`）、0 个外部 crate**。

根级 re-export 会被跟到定义模块（`crate::Result` → `error`，
`ashdb::Database` → `database`）。不这样做的话每个根级条目都会落到 facade 上，
凭空造出一圈经过 crate root 的假环——模型就会在报告它自己的产物。

#### 命题（对应 CHARTER「验证目标」）

| 断言 | CHARTER 行 | 内容 |
| --- | --- | --- |
| A1 `ModuleGraphHasNoUnregisteredCycle` | 模块环 | 除注册的回边外无环 |
| A2 `AcknowledgedBackEdgesAreRealEdges` | 模块环 | 注册表只能命名真实存在的边 |
| A3 `EngineDependsOnNothingAbove` | 分层方向 | 引擎模块不依赖引擎之外任何东西（chronicle → 引擎的反向依赖数 = 0） |
| A4 `ApplicationsDependOnlyOnEngineOrThemselves` | 分层方向 | 应用层只依赖引擎或自己那层，不依赖兄弟应用 |
| A5 `FilesystemPrimitivesOnlyViaChokeModules` | 咽喉点唯一性 | 只有 choke 模块调用被禁文件系统原语 |
| A6 `ChokeModuleIsUniquePerCrate` | 咽喉点唯一性 | 碰文件系统的 crate 恰好一个 choke 模块（两个 = 两个实现位点） |
| A7 `NoExternalCrates` | 零外部依赖 | 无 ForeignCrate 原子 |
| A8 `ContainmentIsAForest` | —— | `mod` 包含关系是以 crate root 为根的森林 |

#### 绿证据

HEAD `503b67432560fa1a6eab97a8a3a7b74a527432ae`，
`verification/scripts/run-all-domain-gates.sh architecture` → **6 checks run, 0 failed**，
退出码 0（域门禁自身同样 6/6、退出码 0）。

- `ModuleDependencies.als`：8 条 `check`，scope `for 64 but 10 int`，**全部 UNSAT**。
- `ModuleDependenciesRefutability.als`：8 条 `check` + 8 条 `run`，
  scope `for 24 but 10 int`，`#ProbeModule >= 12`，**全部 SAT**，实测 7.0 s。

绿不是靠"没报错"：判据取自 Alloy 自己的 `receipt.json`（`solution[].instances`
存在 = SAT），不用管道下游的 grep——用 grep 判红绿正是本仓库记录过两次的
翻车方式。`assert-alloy-verdicts.py` 还做双向对账：`.als` 里写的每条命令必须
出现在 receipt 里，receipt 里的每条命令必须出现在 `.als` 里，命令数不得低于声明下限。

#### 反空洞（这条绿为什么不是自动的）

三层，缺一不可：

1. **命题层**：`ModuleDependenciesRefutability.als` 用**同一个定义点**导入的
   同一批谓词，在 24 原子开放宇宙里要求每条都能找到反例。恒真式也会 UNSAT——
   这一层把"关于 ashdb 为真"和"关于任何图都为真"分开。另外 8 条 `run` 要求每条
   谓词可满足（矛盾式会让门禁永远红，原因与代码无关）。
2. **语料层**：8 条断言每条都合取 `CorpusIsNonVacuous`（模块数、`some dependsOn`、
   `some CallsFilesystemPrimitive`…）。抽取器退化就变红，而不是让命题空洞地成立。
   抽取器自己也拒绝写出它无法辩护的文件（模块数、边数、报出原语的文件数下限；
   clippy 非零退出即死——不编译的树没有可观察的 choke 面）。
3. **命题集合闭合**（R1）：`assert-every-proposition-is-checked.py` 断言
   Signatures 里每个 `pred` 都被真实图检查过**且**被反空洞探针探过；
   两个消费文件里的本地 `pred` 只允许是"整个函数体就是一个共享命题名"的纯别名，
   否则必须列进 EXEMPT 并写理由。这样"加了谓词忘了检查"不再是零成本。

#### 红证据（两类，都亲眼观察过）

**类别二（绑定证据）—— 真实代码，在真实工作树上跑真实门禁**：

改 `src/bin/chronicle/repository.rs:780` 一行
（`crate::fsops::remove_file(&temp, "…")` → `std::fs::remove_file(&temp)`，
改完 grep 确认命中）。域门禁退出码 **1**：

```text
extract-module-graph: … 3 module(s) calling banned primitives …
FAIL check ArchitectureA5_FilesystemPrimitivesOnlyViaChokeModules  expected unsat, got sat
```

生成的事实里 `CallsFilesystemPrimitive = Ashdb_Fsops + ChronicleBinary_Fsops +
ChronicleBinary_Repository`；A1–A4、A6–A8 保持 UNSAT，所以这条红可归因。
还原：预先留字节副本，`cp` 回去后 sha256 前后一致
（`9e15695a7e1b9dd2427a353c2c3d8ab85b58e20ed9782ba1dae7fafbc0e72017`），
`git status --porcelain -- src/bin/chronicle/repository.rs` 为空，门禁复跑 6/6 绿。

**类别一（模型会算）**：直接改生成的事实，让引擎模块依赖 chronicle 模块
（`Ashdb_Error.dependsOn = ChronicleBinary_Sha256`）→ A3 变 SAT。

两类现在都是**机械可复跑的**（门禁 check 6，
`scripts/architecture-mutation-fixtures.py`，6 个夹具，实测 ~70 s；
驱动骨架是共享的 `verification/scripts/domain_fixture_harness.py`）：

| 夹具 | 类别 | 改了什么 | 要求变红的断言 |
| --- | --- | --- | --- |
| choke bypass | CODE | `chronicle::repository` 直接调 `std::fs::remove_file` | A5 |
| module cycle | CODE | `chronicle::sha256` 引用 `crate::repository::DynError` | A1 |
| external crate | CODE | `Cargo.toml` 加一条 path 依赖（沙箱内自带被依赖 crate，全离线） | A7 |
| reverse dependency | FACTS | 引擎模块依赖 chronicle 模块 | A3 |
| empty registry | FACTS | `acknowledgedBackEdge = none` | A1 |
| vacuous corpus | FACTS | `CallsFilesystemPrimitive = none` | 全部 8 条 |

`empty registry` 那条是**豁免自身的红观察**：撤回注册后 A1 必须变红，
否则注册表可能压根没在遮任何东西——"没人见它干过活的豁免"和"根本不需要的豁免"
在门禁上不可区分。它同时是发现 A-1 的机械证据。

每个夹具先跑**对照**：未变异的沙箱必须全绿，否则红不可归因（红对了原因不对
仍然不算观察到机制）。夹具一律在**沙箱副本**里做：四个会话共用一棵工作树，
就地改 src/ 哪怕几秒，也可能被兄弟会话的 `git add` 捞走。真实树的 sha256
在夹具前后核对，不一致即失败。

#### 绑定形式

**`test-vector-corpus`**。语料 = 从真实代码机器生成的事实文件；Alloy 用同一份语料
跑断言。覆盖面 = 全部 19 个模块 / 51 条边 / 全部被禁原语调用点。

绑定的红证据 = 上面三个 CODE 夹具：改真实 Rust / 真实 `Cargo.toml`，
经**普通抽取器**重新抽取，指定断言变红。这是"抽取→Alloy→红"整条链连着的唯一证据；
只改事实的夹具只证明检查器会算。

**绑定不能空转的机制**：门禁 check 1 每次**重新抽取**，从不读已提交的事实文件；
check 5 再要求重新抽取的结果与已提交副本**逐字节相同**——代码漂移了模型还报绿，
正是本项目反复抓到的装饰性挂钩。（为此生成物里**不写 HEAD 哈希**：写了就会
每次提交都变，check 5 永远绿不了；这一条是第一次跑绿时观察到的。）

#### 最严 lint 通过后，红证据逐字节不变（2026-08-20）

shellcheck 32→0、ruff 153→0、mypy(strict) 0、markdownlint 0；11 处 noqa 各带理由；
0 处 shellcheck disable、0 处 type: ignore。

lint 前后夹具全量输出 77 行对 77 行、6 个夹具对 6 个夹具，**除仓库摘要外无一行不同**。

其中三条 mypy 发现是**真类型缺陷**而非缺注解：`parse_cargo_manifest` 声明的返回
类型它自己的中间列表满足不了，另两处 `dict.get()` 结果被绑到同作用域内已是 `str`
的名字上。修它们又暴露出第四条——我把收窄赋值放进了 guard 块**内部**、在
`die`/`continue` 之后，mypy 正确地报了不可达。

`shellcheck -f diff` 同样把三处 `[ ]` 改成 `[[ ]]`，审计同 chronicle：bash shebang，
操作符只有 `-n` / `-ne` / `-eq`，无模式解释面。

### M-ARCH-2 一条横切规则的两个实现位点（CH-2 的落地）

- **规范面**：`decode-implementation-sites.txt`（2 行）
- **钩子**：`scripts/assert-decode-cores-agree.py`，域门禁 **check 7**
- **命题**：CHARTER「咽喉点唯一性：每条横切规则恰好一个实现位点」——
  这是 A5/A6 的同一条命题换一条规则：**LEB128 u64 解码**。

#### 为什么在这个域，而不在 chronicle

chronicle 的发现 CH-2：`TreeReader::read_varint_hashed` 是
`ashdb::varint::decode_u64` 的第二份实现（它必须边读边喂哈希，所以不能调那一份）。
chronicle 把「两者同语义」建成**具名假设** `DecodersAgreeOnEveryInput`，
并**刻意不读** `src/varint.rs`——读了就会让 s1 的正常工作弄红 chronicle 的门禁
（CONTRACT §7b）。**代价是那条假设在 chronicle 里只能被命名，不能被兑现。**

台账此前把兑现它的计划写成「等 s1 的抽取链打通后复用语料」，那条计划**卡在 §7b 上**：
不管语料谁生成，读两个位点的检查器都不能归任何一个位点的域所有（§7c）。
放在**架构域**就解开了：跨模块重复本就是本域的命题，而本域不拥有任何源码，
两个位点对它是对称的。

#### 检查的是「决策核」，不是函数体

两个函数体**理应**不同（切片+游标 vs `Read`+哈希器）。不可以不同的是**判定哪些
字节串被接受、以及它们denote什么值**的四条表达式。规则**只写一次**，写在
`CORE_TEMPLATES` 里，每个登记位点必须**恰好包含它一次**，用该位点自己的变量名拼写：

| 角色 | 规范文本（规范化变量名后） |
| --- | --- |
| 溢出守卫 | `if SHIFT > 63 \|\| (SHIFT == 63 && (BYTE & 0x7f) > 1) {` |
| 累加 | `VALUE \|= u64::from(BYTE & 0x7f) << SHIFT;` |
| 续位判定 | `if BYTE & 0x80 == 0 {` |
| 移位步进 | `SHIFT += 7;` |

**「恰好一次」就是这里的解析**：0 次 = 规则被改写或该行的变量名过期；
≥2 次 = 这个文件长出了第二个登记表不知道的解码器。两者都是失败，
不是「模式挪了个位置」。于是漂移不是被事后检测到的——**登记着的位点做不到漂移**。

#### 结论（本轮实测的事实，不是转述）

两个位点的决策核**当前逐字相同**，四条全部命中，各恰好一次。也就是说
`DecodersAgreeOnEveryInput` 在**决策核这一层**今天成立，并从今天起被门禁钉住。

唯一的**真实差异**：截断。引擎返回 `Error::Corrupt("varint truncated")`，
chronicle 让 `read_exact` 的 io 错误冒上来。两者都**拒绝**，错误**身份**不同。
决策核不含它，因为「哪些字节串被接受」不受影响；如实登记以免这条绿被读宽。

#### 绿证据

`verification/domains/architecture/scripts/run-domain-gate.sh` →
**7 checks run, 0 failed**，退出码 0（`cmd > log 2>&1; echo $?` 取的，不接管道）。
跑的时候 HEAD = `1898922dadcf81520c77936b8b79409201c99971`，本节所述的文件在工作树里
（门禁检查的就是它们）；同一次运行里 check 1-6 也全绿，所以 check 7 的绿可归因。
check 7 自报：**2 个登记位点、四条核心角色各恰好命中 1 次**。

同一时刻 chronicle 域门禁 **9 checks run, 0 failed**（同一 HEAD），
所以 CH-2 的两侧——本域钉决策核、chronicle 保持 §7b 的输入面隔离——同时成立。

#### 红证据（四条，沙箱内，控制组前后皆绿）

| 改了什么 | 观察到 |
| --- | --- |
| chronicle 的守卫 `63` → `62` | 该位点溢出守卫命中 **0** 次 |
| `varint.rs` 里再加一份同样的解码器 | 该位点溢出守卫命中 **2** 次 |
| 删掉一行登记 | 剩 1 个位点 < 下限 2（一个位点没有漂移问题） |
| 登记里把 `byte` 写成 `octet` | 命中 **0** 次，消息指出变量名可能过期 |

#### 绑定形式

**`test-vector-corpus`**——语料 = 两个真实源文件的文本本身，判据是它们**必须**
包含唯一那份规则。四条红证据里前两条改的是真实 Rust。

#### 这个检查器第一版有一半是死代码（自己记下来）

第一版先把每个位点的核**规范化**、再把各位点**互相比较**。那些比较**永远不会失败**：
规范化把每个位点映到**同一段字面文本**，比较循环是装饰，真正干活的是「恰好一次」。
按「给检查加检查时先问它空转时什么会红」，死的那一半被删掉而不是留着壮胆。

#### 本域知情承担的风险（写明，不粉饰）

**这张表证明不了自己完整。** 要发现第三份未登记的实现，得搜索「长得像 LEB128
循环的代码」，而任何这种搜索都是**拼写集**——`& 0x7f` 能抓到照着抄的那一份，
抓不到写成 `& 127` 的那一份。R5 明说拼写集补不完，所以这里**不声称**完整性。
本表保证的严格更弱、也确实值钱：**登记着的位点不能漂移、也不能丢掉规则**。
第三份实现是本域知情承担的风险。

### A-1 `batch` 与 `database` 互相依赖（真实环，唯一一个）

- `src/batch.rs:6` `use crate::database::StagedValue;`
- `src/database.rs:13` `use crate::batch::{Op, WriteBatch};`

19 个模块 51 条边里**只有这一个环**（跟到定义模块之后；不跟 re-export 的话
还会多出一圈经过 crate root 的假环，那些是产物不是发现）。Rust 允许模块成环，
所以它不是编译错误，也没有正确性后果——但它意味着 `batch` 与 `database`
不能各自单独理解或单独测试。

campaign 期间 src/ 冻结，因此**登记不修**：`acknowledged-back-edges.txt` 记这一行，
A1 检查的是"图**减去**注册回边"无环。所以新引入的环会变红，而这一条已知的不会
让门禁永远红（永远红的门禁等于没门禁）。抽取器对**指向不存在的边**的注册行直接
报死，注册表因此不会积攒历史。

### A-2 咽喉点唯一性在非测试代码里成立

以名称解析（不是 grep）观察：`#[cfg(test)]` 区域之外，只有 `src/fsops.rs`（14 处）
和 `src/bin/chronicle/fsops.rs`（10 处）调用被禁原语。`src/database.rs`（10 处）
与 `src/vlog.rs`（8 处）也报出，但全部落在各自的 `#[cfg(test)] mod tests` 里，
是 choke 规则自己认可的位置。这是复核，不是新发现——但它现在是一条被
Alloy 检查、且有夹具证明可红的断言，而不只是 `liveness-choke-check.sh` 的一次输出。

## 待办

- CH-2 的**其余部分**：本域钉住了决策核，chronicle 的 C13（tree 解析路径上的
  解码器无任何模型绑定）**依然为真**——钉住「两份一样」不等于「那一份被验证过」。
  引擎那份有 s1 的 Rocq 绑定；chronicle 那份的行为级语料仍未建。
- A-1 的修法（拆出 staging 类型，切断 `batch → database`）等 src/ 解冻后再议；
  本域只负责让它可见且不再增长。
- 抽取器只建模**文件支撑的模块**：遇到非测试的内联 `mod x { … }` 会直接报死
  而不是猜。真要加内联模块，先扩抽取器。
