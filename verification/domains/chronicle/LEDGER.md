# chronicle 内容寻址版本控制 —— 验证台账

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

### M-CHRON-1 对象模型与内容寻址

- **模型文件**
  - `models/alloy/ChronicleObjectsSignatures.als` —— 词汇 + 11 条命题 + 3 个带参助手（唯一定义点）
  - `models/alloy/ChronicleObjects.als` —— 对真实 schema 检查（8 条，全部必须 UNSAT）
  - `models/alloy/ChronicleObjectsRefutability.als` —— 反空洞探针（23 条，全部必须 SAT）
  - `models/alloy/ChronicleObjectsFacts.als` —— **机器生成**，每次门禁重新抽取
- **工具与版本**：Alloy Analyzer 6.2.0（`alloy exec`，SAT4J）；抽取用 ast-grep 0.45.0（tree-sitter Rust）。

#### 头号命题：内容寻址依赖一个 chronicle 不拥有的假设

DESIGN.md §3b（s1 证出、监管者核实）：

> varint **编码器**规范，**解码器**不规范。`[0x80,0x00]` 与 `[0x00]` 都解出 0；
> 读路径不拒绝冗余零组，也不承担字节唯一性。

chronicle 的 tree 对象按其字节串的 sha256 作键，而那串字节里有 **3 个 varint**
（entry 路径长度、entry 内容长度、尾部条目计数——抽取得到，不是我说的）。
于是 chronicle 的**对象身份**建立在另一层拥有的假设上。

模型把这条假设做成**显式谓词** `EncoderIsCanonical`，而**被检查的命题不假设它**：

- **C4**（安全）：读取永远不会返回"不是所请求键的原像"的内容——
  在编码器完全自由的前提下检查，所以它的绿意思是
  **非规范编码器不破坏安全性**。
- **C5**（身份）：**当**编码器规范时去重成立——假设只以前件形式出现在这里。

然后探针给出撤销假设的代价：`DeduplicationSurvivesANonCanonicalEncoder`
**SAT**（有反例）。**去重与"unchanged"判定会破，安全性不破。** 这条不对称就是本模型的结论。

为什么安全性不破：每个内容寻址类在读路径上都重新哈希并比对
（`TreeReader` 在 end marker 处比 `expected_hash`；`read_blob_into` 与 `verify` pass 1 比键）。
C1 把这件事变成被检查的事实；夹具 1 证明它是承重的。

#### 抽取（输入面 = `src/bin/chronicle/*.rs`，仅此）

CONTRACT §7b：生成物必须恰好是本域输入的函数。抽取器**只**读
`src/bin/chronicle/repository.rs`，所以别的会话提交任何东西都红不了本域 check 5。
（这条规约来自我自己在 architecture 域踩的坑。）

方法：tree-sitter 定位函数体的**字节**区间（em dash 使字节偏移与字符下标漂移，
按字符切片会静默切进下一个函数——建模过程中实测），区间内只匹配**封闭的**语句形状；
碰到不认识的、触碰被研究缓冲区的语句就**报死**，不跳过。

抽取结果（HEAD `2cc4e8e`）：4 个对象类；tree 对象 **8 个被哈希覆盖的字段，其中 3 个 varint**；
commit 记录 **5 个字段，其中 3 个 varint，但 0 个被哈希覆盖**；
tree varint 解码器的拒绝集 = `['varint overflows u64']`；3 个被拒路径分量；restore 五道围栏步骤俱在。

#### 命题表

| 断言 | CHARTER 行 | 内容 |
| --- | --- | --- |
| C1 | 内容寻址不变量 | 凡以自身摘要为键的类，读路径必须校验内容地址 |
| C2 | 内容寻址不变量 | 规范性敏感面（被哈希覆盖的 varint）非空，且落在内容寻址类里 |
| C3 | 内容寻址不变量 | 读路径**不**强制规范性——身份不能靠它 |
| C4 | 内容寻址不变量 | 读取不会返回非原像内容（**不假设**编码器规范） |
| C5 | 内容寻址不变量 | 编码器规范时去重成立（假设只在此处作前件） |
| C6 | 内容寻址不变量 | 只有内容寻址类才有被哈希覆盖的字段（commit 的 3 个 varint 不承载身份） |
| C7 | GC 后可达集不变 | 只删、且保留全部可达对象的回收，可达集不变 |
| C8 | 无悬挂引用 | 同前提下，回收后仓库仍然良构（`verify` 仍能过） |

#### 绿证据

HEAD `2cc4e8e`（fixtures 提交），`verification/domains/chronicle/scripts/run-domain-gate.sh`
→ **6 checks run, 0 failed**，退出码 0（用 `cmd > log 2>&1; echo $?` 取的退出码，不接管道）。

- `ChronicleObjects.als`：8 条 check **全部 UNSAT**。
- `ChronicleObjectsRefutability.als`：23 条 check/run **全部 SAT**，实测 3 s。

判据取自 Alloy 自己的 `receipt.json`，不用管道下游的 grep；命令集双向对账。

**scope 是量出来的，不是想出来的**：C1–C6 在 `for 12 but 5 int` 上瞬间返回；
C7/C8 比较两张图的**传递闭包**，有陡崖——scope 6 用 11 s，scope 7 在 200 s 内不返回，
换 glucose / minisat 也一样（两者在 240 s 处同样超时）。所以 C7/C8 跑 6，并在模型正文里写明。
门禁断言 **Alloy 记录的 scope 与 `.als` 声明的一致**（CONTRACT §5：声称限制了什么的参数必须有生效证据）。

#### 反空洞（这条绿为什么不是自动的）

三层：

1. **命题层**：探针用**同一定义点**的谓词在开放宇宙里要求每条 schema 命题都有反例。
2. **语料层**：8 条断言各自合取 `CorpusIsNonVacuous`；抽取器另有自己的下限，
   拒绝写出它无法辩护的 schema（夹具 2 实测：删一个被拒分量，抽取器直接报死）。
3. **命题集合闭合**（R1）：Signatures 里每个谓词必须**从被检查模块和探针都可经谓词引用传递到达**。

**探针抓到我自己两个错误**，都记在出错的地方：

- **C7/C8 曾被当成"应可反驳"**——它们是**结构定理**，在任何模型里都成立，
  开放宇宙自然 UNSAT。探针报 UNSAT 是对的。已改为定理该有的两条反空洞检验：
  ①前提在**非平凡图**上可联合满足（`NonTrivialCollectionScenario`：可达对象 ≥ 3 且确实回收掉了东西）；
  ②**每条前提都是承重的**（去掉"保留可达"→可达集会变；去掉"只删"→良构会破，两者都 SAT）。
- **旧的 C6「同摘要必同内容」是装饰**——它被模型自己的抗碰撞理想化蕴含，
  是把理想化换个说法，而不是关于 chronicle 的事实。已换成关于 schema 的 C6。

#### 红证据（两类，都亲眼观察过，且**机械可复跑**）

门禁 check 9 = `scripts/chronicle-mutation-fixtures.py`，**14 个夹具**，全部在**沙箱副本**里做
（驱动骨架共享：`verification/scripts/domain_fixture_harness.py`）
（四会话共用一棵树，就地改 src/ 可能被兄弟会话 `git add` 捞走）；真实树 sha256 前后核对。
每个夹具先跑**对照**：未变异沙箱必须全绿，否则红不可归因。

| 夹具 | 类别 | 改了什么 | 观察到 |
| --- | --- | --- | --- |
| 1 | CODE | 删掉 tree 对象的内容地址校验（`if hasher.finalize() != self.expected_hash` → `if false`） | **C1 + C4 同时变红** |
| 2 | CODE | `validate_entry_path` 不再拒 `..` | **抽取器报死**（自身下限先于 Alloy 触发） |
| 3 | CODE | tree 键不再含内容哈希 | **抽取器报死**（"key schema changed"） |
| 4 | FACTS | 被拒路径分量数降到 2 | **全部 8 条变红**（`CorpusIsNonVacuous`） |
| 5 | FACTS | 解码器声称强制规范性 | **C3** |
| 6 | FACTS | 一个 commit 字段变成被哈希覆盖 | **C2 + C6** |

三个 CODE 夹具都过 `cargo check`：**不编译的夹具不是关于代码的证据**。

**两条期望值是按观察改的，不是按我猜的写的**：夹具 2 我原以为会经 `CorpusIsNonVacuous`
让 8 条全红，实际是抽取器先报死；夹具 3 我最初的写法根本不编译。
照原猜法登记，会得到两个"为错误理由而通过"的夹具。

夹具 1 的 **C1+C4 一起红**值得读：拿掉读路径的哈希校验，schema 性质与安全性一起破——
这正是 C4 的绿所断言的那条依赖。

#### 绑定形式

**`test-vector-corpus`**。语料 = 从 `src/bin/chronicle/*.rs` 机器生成的 schema 事实；
Alloy 用同一份语料跑断言。

绑定的红证据 = 三个 CODE 夹具（改真实 Rust → 普通抽取器 → 指定断言变红或抽取器报死）。
绑定不能空转的机制：门禁 check 1 每次**重新抽取**，从不读已提交的事实；
check 5 要求重新抽取结果与已提交副本**逐字节相同**。

#### 模型的理想化（诚实登记）

`HashIsCollisionFree`：sha256 被理想化为在编码上单射。全部命题相对于它成立。
这是本模型**唯一**的理想化，写成具名 fact 而不是默默假设。

### M-CHRON-2 restore 的符号链接围栏

- **模型文件**：与 M-CHRON-1 共用 Signatures / Facts / 探针，另加
  `models/alloy/ChronicleRestoreFenceRedundancy.als`（冗余分析，全部必须 UNSAT）。
- **命题**：CHARTER「restore 的符号链接围栏：任何还原路径不逃出目标根」。

#### 关键点：模型转在一个**顺序**上，不只是一组步骤

抽取器现在读 `restore` 体内 `create_dir_all(parent)` 相对于
「规范化父目录 vs 根」比较的**位置**，代码里前者在前。
于是围栏钉住的是**写**，而**建目录的副作用在围栏开火前就已经发生**。

| 断言 | 内容 | 结果 |
| --- | --- | --- |
| C9 | 内容永不写到根之外 | UNSAT |
| C10 | **在没有预置符号链接时**，目录永不建到根之外 | UNSAT |
| C11 | 抽取到的每个围栏步骤与每条拒绝都在执行 | UNSAT |

#### 承重 vs 纵深防御（机械区分）

- **承重**（探针里 SAT = 去掉就出反例）：根比较；O_EXCL 临时文件 + rename 这一对。
- **纵深防御**（`ChronicleRestoreFenceRedundancy.als` 里 UNSAT = 去掉仍成立）：
  拒绝 `.` 与空分量——它们在 POSIX 解析下会塌缩，本就逃不出去。
  而拒绝 `..` **是**承重的，因为 mkdir 在围栏之前。

冗余分析为什么单独一个文件：它是**全称**命题（"去掉这条仍然成立"），
命令必须 UNSAT，不能和探针的 SAT 命令同文件；也**不能**放进被检查模型——
事实文件把 `EnforcedRejection` 钉成四条全有，任何"更小集合"的前件在那里
**恒假**，蕴含式空洞为真。空洞的绿正是本 campaign 反复抓到的东西。

#### 红证据（本模型新增 2 个夹具，域内共 8 个）

| 夹具 | 类别 | 观察到 |
| --- | --- | --- |
| 删掉 `restore` 里 `starts_with(&canonical_root)` 比较 | CODE | **抽取器报死**（围栏步骤缺失） |
| 事实里去掉 `ComparesParentAgainstRootStep` | FACTS | **C9 + C11** |

### M-CHRON-3 崩溃后状态合法性（Promela）

- **模型文件**：`models/promela/chronicle-crash-states.pml`
- **工具**：Spin 6.5.2 + gcc（pan）
- **为什么需要它**：本域此前的 Alloy 模型**全是结构性的**——它们说"良构仓库长什么样"，
  不说"发布到一半被 SIGKILL 之后剩下什么"。而后者正是引擎的前提（the engineering notes）。

| 性质 | 内容 | 基线 |
| --- | --- | --- |
| P1 `PublishedCommitIsAlwaysSupported` | commit 记录绝不先于它引用的 tree 与 blob 变持久 | errors: 0 |
| P2 `TargetNameNeverHoldsPartialContent` | 最终文件名上永不出现半写文件 | errors: 0 |
| P3 `ReaperNeverDeletesALiveTemporary` | 回收器不会删掉另一个在跑的 restore 正在用的临时文件 | errors: 0 |

三个变异各自恰好打破一条：`PUBLISH_COMMIT_BEFORE_TREE` → P1；
`WRITE_DIRECTLY_TO_TARGET` → P2；`TWO_CONCURRENT_RESTORERS` → P3。

**未建模，写明以免绿被读宽**：并发 snapshotter。它们的互斥靠引擎的
`commit_at` / OCC，属 storage-engine 域。本模型只有一个 snapshotter。

#### 这个 runner 自己错过一次，机制记下来

**Promela 的预处理器由 spin 跑，不由 C 编译器跑。** 我第一版把 `-D` 传给 gcc，
于是编译的是**未变异**模型生成的 pan.c——三个变异全部报 `errors: 0`，
整套夹具看起来全绿而实际什么都没测。

现在 runner 有两条自检：

1. **define 真的到达了模型**：对生成的 pan.c 取 sha256，
   变异版与基线版**逐字节相同即硬失败**，与验证结果无关。
2. **判据交叉核对**：pan 无论有没有反例都退出 0，所以退出码不承载判据；
   `errors: N` 与 `.trail` 文件是否存在必须一致，不一致就报错而不是二选一。

#### 绑定形式（2026-08-20 补上——此前**这个模型根本没有绑定**）

本模型是**手写**的：它的 Snapshotter 先让 blob 持久、再 tree、最后 commit 记录。
这个顺序是一条**关于 `repository.rs` 的断言**，而在此之前**没有任何东西检查它**——
把 Rust 的发布顺序改掉，模型会继续愉快地验证一个代码已经离开的世界。
CONTRACT §3 说的「自洽但不约束代码的模型，价值为零」，说的就是这个形状。
台账此前写着「M-CHRON-3 绑的是发布顺序」，读起来像已经有绑定，其实没有。

**`test-vector-corpus`**。语料 = 从 `src/bin/chronicle/repository.rs` 抽取的**前件**，
由普通抽取器（`extract-chronicle-facts.py --crash-premises`）产出；
跑器在验证任何东西**之前**先重抽一次，并与「每条性质依赖哪些前件」的表**双向**对账。

| 前件 | 供给哪条性质 | 抽取自 |
| --- | --- | --- |
| `BlobsDurableBeforeCommitRecord` | P1 | `snapshot_directory_inner` 里 `commit(&blob_batch)` 的位置 |
| `TreeDurableBeforeCommitRecord` | P1 | 同上，`commit(&tree_batch)` |
| `NoBatchPublishedAfterCommitRecord` | P1 | 全部 `commit(&…)` 位点 vs 唯一的 `commit_at` |
| `ContentPublishedByTemporaryThenRename` | P2 | restore 围栏步骤（**派生行，见下**） |
| `TemporaryNameCarriesItsOwner` | P3 | restore 临时名里的 `std::process::id()` |
| `ReaperIgnoresTheOwnerInTheName` | P3 | `reap_restore_temps` 体内**没有** pid |

**前件不成立 = 抽取器报死**，不是发出一个 `false`。理由与围栏顺序那条不同：
围栏的两种顺序**都**在模型里，而发布顺序只有一种在模型里——另一种**就是**
变异 `-DPUBLISH_COMMIT_BEFORE_TREE`。代码走掉了，模型必须被**有意**修订。

**代理，写明它是代理**：这里的"顺序"是**函数体内的文本位置**，它等于执行顺序
仅因为三个发布位点落在 `snapshot_directory_inner` 唯一的直线路径上。检查按
「让这条假设可被测」而不是「假设它」来写：**全部** `database.commit(&…)` 位点
都被定位、批次名取自**封闭集**，所以第四个发布点出现在任何地方（包括 commit
记录之后）都是失败而不是一个没人注意的例外。围栏顺序用的是同一个代理。

#### 绑定的红证据（五条前件亲眼见红，第六条**够不到**——如实登记）

沙箱副本里改真实 Rust，控制组前后皆绿：

| 改了什么 | 观察到 |
| --- | --- |
| `Ok(_) =>` 分支里补一句 `database.commit(&blob_batch)?;` | `NoBatchPublishedAfterCommitRecord` |
| `database.commit(&tree_batch)?;` → `let _ = &tree_batch;` | `TreeDurableBeforeCommitRecord` |
| **两个** blob 提交位点都拿掉 | `BlobsDurableBeforeCommitRecord` |
| 临时名去掉 `std::process::id()` | `TemporaryNameCarriesItsOwner` |
| 回收器加一条 `name.contains(&std::process::id().to_string())` | `ReaperIgnoresTheOwnerInTheName` |
| 多提交一个 `extra_batch` | 批次名封闭集拒绝（解析完整性，不是前件） |
| 回收器的前缀字面量换成 `format!` | 前缀守卫拒绝（解析完整性，不是前件） |

**`ContentPublishedByTemporaryThenRename` 在这个位置永远红不了**：它的两个输入
（`create_new_write` 与 `fsops::rename`）是围栏步骤，抽取器**在更靠前的地方**
就为它们报死了。所以它是一条**派生行**，作用是写明 P2 依赖五个围栏步骤中的**哪两个**；
删掉它会让 P2 的前件元组变空，读起来像「P2 不依赖任何被抽取的事实」，那是假的。
**登记它够不到，而不是把它算进五条里。**

**三条前件计数里没有的红**，是给这条绑定本身的检查加的检查
（the engineering notes：给检查加检查时先问「它空转的时候什么会红」）——三个方向都实测：

- 跑器不再依赖某条前件 → 「抽取器立了、但没有性质认领」；
- 抽取器不再检查某条前件 → 「模型依赖、但没被立起来」；
- `.pml` 里加第四条 `ltl` → 「模型里有、这里不验」（此前会被静默漏验）。

其中第三条是我**先写了注释声称它存在、发现代码里并没有**才补上的：
凡写下「唯一/全部」都必须能指出执行它的那一行。

#### 前两个夹具（机械可复跑，域内共 14 个）

| 夹具 | 类别 | 观察到 |
| --- | --- | --- |
| 一个 blob 批次在 commit 记录**之后**才持久 | CODE（编译过） | 抽取器报死 `NoBatchPublishedAfterCommitRecord` |
| restore 回收器改为按自身 pid 限定 | CODE（编译过） | 抽取器报死 `ReaperIgnoresTheOwnerInTheName` |

第二个夹具值得单读：**它是 CH-5 被修好**。一个模型可以被修复淘汰，
和被回归淘汰一样彻底，而通常只有后一个方向有人盯着。

### M-CHRON-4 两个 varint 解码器（CH-2 建模）

- **模型文件**：与 M-CHRON-1 共用；命题 C12/C13 + 签名级充分性检查。

抽取到的事实（**只读本域文件**：`repository.rs` + 本域
`MODEL-CODE-BINDING.txt`；**刻意不读** storage-engine 的绑定表——
引擎那份解码器是否已验证是 s1 的事实，读它会让 s1 的毕业把本域门禁弄红，
违反 §7b）：

- tree 解析路径用 chronicle 自己的 `read_varint_hashed`（True）
- commit 解析路径用引擎的 `varint::decode_u64`（True）
- `repository.rs` 在本域绑定表里是 NONE（未绑定）

| 断言 | 内容 | 结果 |
| --- | --- | --- |
| C12 | 两条解析路径确实跑不同的解码器 | UNSAT |
| C13 | **解析内容地址原像那条路径上的解码器没有任何模型绑定** | UNSAT |

处理手法与编码器规范性（C5）**完全一致**：把"两份实现同语义"做成
**具名假设** `DecodersAgreeOnEveryInput`，被检查的命令**不假设它**。

- **充分性**（签名级模块，UNSAT）：假设两者同语义 + 引擎那份已验证
  ⇒ tree 解析路径继承该验证。
- **必要性**（探针，SAT）：撤销同语义假设 ⇒ 不再继承。

两者都**不能**放进被检查模型：事实把 `AssumedDecoderAgreement` 钉成 `none`，
以它为前件的蕴含式在那里**空真**。

**R5 推广到验证本身：一个被验证的实现，只有在它是唯一实现时才值钱。**

### M-CHRON-5 「仅写路径成立的保证」——一族，不是若干定制假设

- **规范面**：`write-path-only-guarantees.txt`（3 行）
- **钩子**：`scripts/assert-write-path-only-guarantee-registry.py`
- **命题**：C14 / C15 / C16（全 UNSAT）

#### 形状（写一次，不再每个实例重发明）

> 性质 P 成立，**仅因为写路径遵守了一条读路径既不强制也不承诺的约束 C**。
> 撤销 C，P 破；而由读路径真正执行的检查所承载的性质，不破。

**机械分离**就是这一族的全部内容：每行登记两条见证命令——
一条其 **SAT** 判决展示"什么破"，一条其 **UNSAT** 判决展示"什么立"。
把它写成散文，就等着每一轮重新争论一遍。

| 行 | 提供方 | 破（SAT） | 立（UNSAT） |
| --- | --- | --- | --- |
| `ByteUniquenessOfEqualRecords` | storage-engine:`src/varint.rs` | `DeduplicationSurvivesANonCanonicalEncoder` | `ChronicleC4_...` |
| `DecoderSemanticAgreement` | chronicle:`repository.rs` | `TreeParsePathIsVerifiedWithoutAssumingAgreement` | `ChronicleC12_...` |
| `BlockExtentDeterminedByLength` | storage-engine:`src/checksum.rs` | **—** | **—** |

第三行是 CRC-32 那条（`FF FF FF FF` + 任意尾零全为 `0xFFFFFFFF`，
所以显式长度字段承重而非冗余）。**它属于 storage-engine，本域一个字都不断言**——
只登记以使这一族完整。

#### 所有权边界从"习惯"变成"门禁规则"

**别域提供的行必须两条见证都写 `-`**，抽取器与钩子共同强制。
于是本域**在结构上无法**给自己不拥有的保证附上判决，
兄弟域的任何工作也无法经这张表触达本域门禁——CONTRACT §7b 被执行，不是被承诺。

反向也强制：**本域提供且依赖的保证不得留空**（夹具实测抽取器会报死）。

#### 钩子做什么（R1 双向）

- 行集 ↔ 生成事实里的 `WritePathOnlyGuarantee` 原子集，**两个方向**；
- 每条见证必须是对应文件里**真实存在**的命令；
- 每条见证在**本次运行**的 receipt 里的判决必须与声明极性一致。

**引用一条不存在的命令，与汇报一个解析不出来的提交哈希是同一类缺陷**，
所以给同样的待遇：机械拒绝。

#### 命题

| 断言 | 内容 | 结果 |
| --- | --- | --- |
| C14 | 家族成员都不被读路径强制（**从代码抽取**，不取自表格） | UNSAT |
| C15 | 本域提供且依赖的保证必须在本域建模 | UNSAT |
| C16 | 这一族跨越不止一个提供方（一族只有一个成员 = 披着通名的定制假设） | UNSAT |

新增两个夹具：删掉外部那行 → **C16 红**；把本域提供的行标成未建模 → **抽取器报死**。

#### 顺带修掉的一个证据缺陷

夹具报告器把抽取器的死亡消息截断到 160 字符，而那些消息**以绝对沙箱路径开头**——
可见的部分是路径，不是原因。一个夹具因此读起来像"死于文件缺失"，
实际死于**被测条件**。已改为回显完整原因（沙箱路径折叠成 `<sandbox>`）。

**这正是监管者刚立的那条规约的又一实例：一套不覆盖被汇报字段的读回仪式，不算读回。**

#### 最严 lint 通过后，红证据逐字节不变（2026-08-20）

全仓最严配置落地后本域清理：shellcheck 43→0、ruff 169→0、mypy(strict) 0、
markdownlint 0；11 处 noqa，每处带理由；0 处 shellcheck disable、0 处 type: ignore。

**验收判据是"输出逐字节相同"，不是"还能跑"**——格式化会悄悄改行为，而本域夹具的
判据依赖**抽取器死亡消息的文本**与 **Alloy 的 receipt**，两者都对格式化敏感。
lint 前后的夹具全量输出：185 行对 185 行、12 个夹具对 12 个夹具，
**除两行仓库摘要外无一行不同**（摘要必须变，被改的文件就在完整性路径里）。

**shell 自动修复逐条审过**（自动修复 ≠ 安全修复）：`shellcheck -f diff` 把三处
`[ ]` 改成了 `[[ ]]`。审计结论：脚本 shebang 是 bash（`[[ ]]` 合法）；三处分别用
`-n` / `-ne` / `-eq`，**没有一处用 `==` / `!=` / `=~`**——也就是本域根本不存在
`[[ ]]` 右侧被当作模式解释的面。其余改动全是 `${VAR}` 包裹与语句拆行。

## C13 轮：tree 解析器的行为层（2026-08-21 起，进行中）

**命题（监管者引用我自己的表述作为本轮题目）**：

> **钉住「两者一致」不是「那一个已被验证」。**

M-ARCH-2 把两个 varint 解码实现的决策核钉在一起，这有价值且仍然成立——
但真正解析 tree 对象字节的那一份**从未有过行为层模型**，而 chronicle 的
内容寻址整个压在它身上。引擎那份有 s1 的 Rocq oracle；chronicle 这份此前
只有「和那一份长得一样」。

### 切口的选择与理由

被测对象 = `TreeReader::next_entry` + `read_varint_hashed` 的**接受语言**
（`repository.rs:178-300`）。选它而不是选整个 restore/diff 流程，理由有三：

1. **它是内容寻址的原像解析器**。`blob/<sha256>` 的字节由引擎按内容寻址守住；
   `tree/<sha256>` 的**结构**只由这一个函数守。它错了，键与内容的对应就错了。
2. **注入点干净且已实测可达**：`verify` 第 2 遍枚举**每一个** `tree/` 键并把
   解析器驱动到底（`repository.rs:855-862`），所以一条语料向量不需要 commit
   记录就能到达解析器。`ashdb::{Database, WriteBatch, Op}` 是公开的，
   `tests/chronicle.rs`（本域所有）因此可以直接建库注入——**不必碰 `src/`**，
   绕开了绑定冻结。
3. **§7b 守得住**：语料的被测对象是 `repository.rs` 自己的读路径，
   抽取器**不读** `src/varint.rs`（自 round 4 起的纪律，继续）。

### 已实测的两条发现（不是读出来的，是跑出来的）

复现器：`scripts/demonstrate-tree-parser-findings.py`（需先 `cargo build --bins`；
**尚未进域门禁**，理由见下）。两条**都**在真实二进制、真实数据库上重现。

#### F1 效果先于验证被发出（本仓库第三次遇到「保证只在一侧成立」，且是**读**路径）

`TreeReader` 的文档说：每个字节都被哈希、末尾与树的键比对，
「所以被篡改的 tree 对象无法提供错误的清单」。**对返回值成立，对副作用不成立。**

实测：把 tree 对象里 `a.txt` 与 `b.txt` 的**内容哈希对调**（两个 blob 都是
真的、各自通过自己的内容寻址检查；只有 tree 被伪造），仍存回原键，于是
键 ≠ sha256(字节)。然后 `chronicle restore`：

```text
restore exit=1   error: tree object content hash mismatch
磁盘上：a.txt = BBBBBBBB    b.txt = AAAAAAAA
```

**检测确实发生了——在文件已经被 temp+rename 发布到最终名之后。**
`restore` 是边流边落盘的（`repository.rs:748-790`），而哈希比对只在
END marker 处发生。`diff` 同形（差异行在校验前已经打印）；`list` 不受影响
（它在循环**之后**才输出）。

攻击者能做的不是伪造内容（blob 各自被寻址守住），而是**重排映射**：
让路径 X 指向另一个合法 blob 的哈希。restore 会把它写到盘上再报错。

#### F2 接受语言允许非最小编码，于是编码不是单射

`read_varint_hashed` 的溢出守卫只在 `shift > 63` 时拒绝，**不检查最小性**。
把 `a.txt` 的 `path_length` 从 `05` 改写成 `85 00`（同样是 5，多一个冗余
续位字节），存到**它自己正确的键**下，`chronicle verify` **exit 0**：

```text
verified 1 commits, 4 tree entries, 2 blobs, 16 bytes — all hashes match
    同一份清单，两个地址：4e35c114e370365e...  与  bfd49e4d4cd6a528...
```

在一个内容寻址存储里，这意味着**一棵逻辑树有无穷多个合法编码、各占一个不同
地址**：去重失效，两个内容相同的 commit 不必共享 tree 哈希。

### 复现器为什么现在不进域门禁

它需要 `cargo build --bins`，而 chronicle 域门禁刻意不建 crate
（门禁头部写着「抽取来自 tree-sitter，不用 cargo build」）。
把它塞进门禁会让本域门禁从秒级变成分钟级。**本轮的真正交付物是语料 +
差分**（在 `tests/chronicle.rs` 里，解析器无需 CLI 即可到达），
执法落在那里。在那之前，这两条发现是**可复现的**，不是转述的。

### 复现器的判据方向（写明，免得下一个人误读）

它在**任一条发现不再重现时 exit 1**。那不一定是回归——**可能是缺陷被修好了**，
此时本节就过期了。消息里写了这句话。这与 architecture 域缺陷登记册的反向闭包
是同一个形状：**登记着的事实必须持续为真，否则有人必须来看一眼。**

### 下一步（本轮剩余）

1. 把接受语言写成声明式规约 + 由它生成的对抗语料
   （截断于每个偏移、超长/非最小 varint、溢出边界、marker 破坏、
   顺序违反、UTF-8 违反、count 不符、尾随字节、空路径、执行位越界）。
2. 差分测试进 `tests/chronicle.rs`：每条向量的真实判决必须与规约一致。
3. 红观察：故意改坏 Rust（去掉顺序检查、去掉溢出守卫）→ 差分必须变红。
4. F1/F2 依 architecture 域的做法登记为**带 remedy 的缺陷**，而不是散文。

## 发现

### CH-5 两个回收器的并发假设不一致（Promela P3 暴露）

`snapshot_directory` 的 spool 回收器**按 pid 限定**（`spool-{pid}-`），
注释明写"scoped to our own pid so a CONCURRENT snapshotter's in-progress
spool is never deleted"。

而 `reap_restore_temps` 删除输出树下**任意** `.chronicle-restore-*.tmp`，
不看 pid——尽管临时文件名里**有** pid。它依赖注释里那句
"A restore owns its output tree"，而这条**没有任何机械物强制**。

后果：两个 `chronicle restore` 并发写同一输出目录时，后启动那个的初始扫除会删掉
先启动那个**正在用**的临时文件；后者的 `rename(temp, target)` 随后以 ENOENT 失败。
不是内容损坏（写入的是已 unlink 的 inode，不会串到别的文件），是**虚假失败 + 半完成还原**。

同一个文件里两个回收器体现**互相矛盾的并发假设**——一个显式处理并发，
一个假设独占。严重度低（用户错误触发），但假设未被强制，登记不修（src/ 冻结）。
要修：把 restore 的扫除也按 pid 限定，或对输出目录加锁。

### CH-4 `restore` 会在围栏开火前把目录建到输出根之外

`src/bin/chronicle/repository.rs:753-758`：

```rust
create_dir_all(parent)          // 副作用，先发生
canonical_parent = parent.canonicalize()
if !canonical_parent.starts_with(&canonical_root) { return Err(...) }
```

若输出树里**已经存在**一个符号链接落在某条目的父分量上（例如 `out/a -> /tmp/evil`，
而树对象里有条目 `a/b/c.txt`），`create_dir_all(out/a/b)` 会**跟随**该链接，
在 `/tmp/evil/b` 建出目录；随后 canonicalize + 根比较才拒绝这次写入。

- **内容不会外泄**（C9 成立，UNSAT）；逃出去的只有**空目录**。
- `validate_entry_path` 挡不住这条：路径里没有 `..` 也不是绝对路径，
  逃逸完全来自输出树里既有的链接。

模型里这条不是散文而是一条命令：探针的
`RestoreCreatesNoDirectoryOutsideRootEvenWithPlantedSymlinks` **SAT**，
且加上 `no SymlinkedParentEntry` 后翻成 UNSAT——构造性地确认了成因。

严重度低（只建空目录、不覆盖不写内容），且需要输出树里预置链接。
src/ 冻结，**登记不修**。若日后要修：把 `create_dir_all` 挪到根比较之后，
或对父分量逐级用 `O_NOFOLLOW` / `mkdirat` 建。

### CH-1 commit 记录是对象图里唯一不做内容寻址的节点

`blob/<hex>`、`tree/<hex>` 的键是内容哈希且读路径校验；`commit/<seq:020>` 的键是序号，
`decode_commit` 不校验任何哈希。因此：

- commit 记录的 3 个 varint **不承载身份**（C6 检查这条，且夹具 6 证明它可红）——这是好事；
- 但**被篡改的 commit 记录在对象层面不可检测**：`verify` pass 3 只检查它引用的 tree 存在，
  不检查记录字节本身。tree_hash 被改成另一个**已存在**的 tree，`verify` 会通过。

不是本轮要修的东西（src/ 冻结），登记为架构事实。

### CH-2 chronicle 自带第二个 varint 解码器

`TreeReader::read_varint_hashed`（repository.rs:218）是 `ashdb::varint::decode_u64`
的一份独立实现——它必须边读边喂哈希，所以不能直接复用。两者的溢出判据目前逐字一致
（`shift > 63 || (shift == 63 && (byte & 0x7f) > 1)`），但这是**复制**，不是共享位点：
R5「咽喉点」的精神在这里没有被执行，两份实现可以各自漂移而没有任何门禁会红。

s1 的 Rocq varint 模型（extraction-oracle）**只绑定引擎那一份**。chronicle 这一份目前无模型绑定。

### CH-3 tree 对象的尾字节检查绕过哈希器（已核实是正确的）

`next_entry` 在 end marker 之后用 `self.reader.read(&mut extra)` 读一个字节判断 EOF——
这是唯一不经 `read_exact_hashed` 的读。核实：只要读到任何字节就立刻 `Err("trailing bytes
after tree object")`，所以它永远不会把未哈希的字节纳入对象内容。**不是缺陷**，
但它是"每个字节都进哈希器"这条不变量的唯一例外，续作时值得知道。

## 待办（本轮未完成，如实登记）

- ~~restore 符号链接围栏的 Alloy 模型~~ —— **已完成**（M-CHRON-2），并产出发现 CH-4。
- ~~Promela stage / commit / restore 崩溃状态机~~ —— **已完成**（M-CHRON-3，任务 B），
  并产出发现 CH-5。
- ~~CH-2 建模~~ —— **已完成**（M-CHRON-4，任务 C）。
- ~~"仅写路径成立的保证"抽成一族~~ —— **已完成**（M-CHRON-5）。原始条目留档：

- **（已完成）**
  varint 编码器规范性（C5）与 s1 在 `src/checksum.rs` 上证出的 CRC-32
  `FF FF FF FF` + 任意尾零全为 `0xFFFFFFFF`（witness 仅四字节）同形——
  **两个已毕业的原语都只在写路径上成立**。chronicle 直接暴露于前者；
  后者经引擎的块级完整性检查间接相关，本域**不越权断言**。
  下一步：在模型里把这一族抽成共用概念（"write-path-only guarantee"），
  而不是每次单独建一条假设。
- **repository.rs 毕业仍不够**：M-CHRON-1/2/4 绑的是 **schema 与结构**，
  M-CHRON-3 现在真的绑住了**发布顺序与回收器作用域**（2026-08-20 补，见该节），
  但那仍是前件不是行为语义。
  毕业需要行为级语料（对 CLI 跑的差分）。
- **CH-2 的绑定**：chronicle 自己的 varint 解码器应与 s1 的 Rocq 模型共用语料
  （CHARTER「起步顺序 2」：等 s1 的抽取链打通后复用，不要各建一套）。
- `MODEL-CODE-BINDING.txt` 四行仍全 NONE。M-CHRON-1 绑定的是 **schema**，
  不是 `repository.rs` 的行为语义；据此给 `repository.rs` 毕业**还不够**。
  毕业需要行为级语料（对 CLI 跑的差分），排在围栏模型与 Promela 之后。
