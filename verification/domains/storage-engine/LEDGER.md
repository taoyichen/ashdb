# 本地存储引擎 —— 验证台账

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

### 1. Varint —— LEB128 u64 编解码

- **模型文件**：`verification/domains/storage-engine/models/rocq/Varint.v`
  （899 行；抽取指令 `models/rocq/Extraction.v`；oracle 胶水 `oracle/oracle.ml`）
- **被约束代码**：`src/varint.rs`（`encode_u64` / `decode_u64`）
- **工具与版本**：The Rocq Prover 9.2（`coqc`，homebrew）；OCaml 5.5.0
  （`ocamlfind ocamlopt`，无 dune/opam）；Rust 差分走 `cargo test --release`。
- **命题**（对应 CHARTER「验证目标」第 1 行 "varint 编解码 … Rocq … extraction-oracle"）：

  | 定理 | 内容 |
  | --- | --- |
  | `roundtrip` | `v < 2^64` ⇒ `decode (encode v ++ 任意后缀) = Decoded v (length (encode v))`。后缀任意 ⇒ 该编码自定界，是前缀码 |
  | `roundtrip_exact` | 同上，空后缀 |
  | `encode_injective` | `encode` 在 `< 2^64` 上单射 |
  | `encode_length_le_maximum` / `encode_length_ge_one` | 编码长度 ∈ [1, 10] |
  | `encode_bytes_are_bytes` | 编码产出的每个元素 < 256 |
  | `decode_is_total` | 任意输入都落进三个分类结果之一（Rocq 函数全函数性 ⇒ 不会 panic、不会不终止） |
  | `decoded_value_fits_in_u64` | 任何 `Decoded value _` 都有 `value < 2^64`（即 Rust 的 `shift > 63` 卫兵确实封住了溢出） |
  | `decode_consumes_at_most_maximum` | `Decoded` 时 `1 ≤ consumed ≤ 10` 且 `consumed ≤ length bytes` |
  | `decode_of_truncated_encoding` | 编码的任意真前缀 ⇒ `TruncatedInput k`，**不是**猜一个值 |
  | `canonical_decoding_is_the_encoding` | 规范字节串唯一：若 `decode bytes = Decoded v n` 且被消费的前缀是规范的（长度 1，或末组非零），则该前缀 **= `encode v`** |
  | `encode_has_canonical_continuation_bits` | 编码器自己的输出规范：continuation 位恰好落在非末字节上 |
  | `encode_final_group_is_nonzero` | `v ≠ 0` ⇒ 编码末组非零（无冗余零组） |
  | `decoder_accepts_redundant_encoding` | **反向事实**（见下「发现」）：`[128;0]` 与 `[0]` 都解出 0 ⇒ 解码器在字节串上**不**单射 |
  | `decode_efficient_equals_decode` | oracle 实际运行的快版 = 规范版；这条是"oracle 算的就是定理说的那个东西"的机械保证 |
  | 9 条 `Example` | `encode 0 = [0]`、`encode 300 = [172;2]`、`u64::MAX` 占 10 字节并往返、第 10 字节 payload=2 ⇒ `OverflowedU64 10`、第 11 字节 ⇒ `OverflowedU64 11`、`decode [] = TruncatedInput 0`、尾随字节不被消费 |

  另有 40 条 `Lemma` 支撑上述结论。

- **绿证据**：
  - `verification/domains/storage-engine/scripts/run-domain-gate.sh`，
    HEAD `7ea3052353632ff287a1b363e65317a1e330f596`，9/9 检查通过，74 s。
  - 检查 2：**64 条 `Theorem`/`Lemma`/`Example` 全部 `Closed under the global context`**
    （名字是从 `Varint.v` 里 grep 出来的，不是手写清单 ⇒ 新加的证明无法靠"忘了登记"逃过）。
    `Axioms:` 行数 = 0。
  - 检查 6：语料头由 python 独立读出 = **5,065,760 encode + 25,849,152 decode = 30,914,912 例**
    （≥ 声明下限 30,000,000）。这是"样本量参数真的生效"的断言，不信生成器自报。
  - 检查 8/9：差分 0 失配，digest `b01887e603159058`；decode 每例在 Rust 侧跑两遍
    （游标 0 与游标 3）⇒ Rust 侧共 51,698,304 次 `decode_u64` + 5,065,760 次 `encode_u64`。
  - 语料构成：0..=65535 穷尽 + 2^k±1（k=0..63）+ 128^k±1 + 5 M 随机（位宽随机）作为
    encode 输入；**全部 1/2/3 字节串穷尽（16,777,216）** + 每种长度 1..12 的
    `0x80`/`0xff` 前缀 × 全部 256 个末字节 + 1 M 个值派生出的 5 M 例
    （截断 / 补悬空 continuation / 非规范补零组 / 尾随垃圾）+ 4 M 随机串
    （continuation 位 85 % 加权，专打 10/11 字节溢出边界）作为 decode 输入。
  - `verification/scripts/run-all-domain-gates.sh storage-engine`：6/6 全绿，同一 HEAD。
  - `scripts/check.sh` 的 fmt / clippy(`--all-targets -D warnings`) / `cargo test` /
    未跟踪文件门禁 / `spec-conformance.sh` / `liveness-choke-check.sh`
    （141 个调用点全部落在受认可位置）在同一 HEAD 全绿。
    check.sh 整体在该 HEAD 是**红**的，但红在 `distributed/scripts/tlc-resource-quota.sh`
    的 shellcheck 发现上——domain `distributed`，非本域，本批提交未触碰。
- **红证据**（模型自身）：见下「绑定的红证据」——模型与代码的分歧正是靠差分暴露的。
  另外，开发期实测 `coqc` 会因 `lia` 在 N 的 `mod` 上找不到 witness 而拒绝编译
  （多处），即 `Varint.v` 的绿不是空转：它确实会红。
- **绑定形式**：`extraction-oracle`
  （`verification/domains/storage-engine/MODEL-CODE-BINDING.txt` 第 46 行）。
- **绑定的红证据**：
  `verification/domains/storage-engine/scripts/selftest-varint-binding.sh`，
  HEAD `7ea3052353632ff287a1b363e65317a1e330f596`，7 m 57 s，
  基线 GREEN + **6/6 变异全部 RED**。判据是**域门禁自身的退出码**，
  日志只用来核对"红得对不对"：

  | # | 变异 | 门禁退出 | 变红处 |
  | --- | --- | --- | --- |
  | 1 | `out.push(b \| 0x80)` → `\| 0x40` | 1 | encode mismatch @ case 128, value 128 |
  | 2 | 第 10 字节卫兵 `> 1` → `> 2` | 1 | decode `[80×9,02]`：`(0,0,10)` vs `(2,0,10)` |
  | 3 | `shift += 7` → `+= 8` | 1 | decode 得 `(0,256,2)` |
  | 4 | `v & 0x7f` → `v & 0x3f`（编码侧） | 1 | encode mismatch @ case 64, value 64 |
  | 5 | `*pos += 1` 移到溢出检查之后 | 1 | decode `[80×9,02]`：`(2,0,9)` vs `(2,0,10)` |
  | 6 | 差分测试自己静默 skip | 1 | 检查 9：`no receipt … the differential did not run` |

  第 5 行是这张表里最值钱的一条：它**不改变任何返回值**，只改游标，
  因此任何"只比对值"的差分都会放它过去——它是"`consumed` 真的被比对了"的证人。
  第 6 行打的是 harness 而不是代码：`tests/varint_differential.rs` 在环境变量缺失时
  **通过**（好让没有 Rocq 的机器上 `cargo test` 不红），所以 `cargo test` 在该变异下
  仍是绿的；唯一挡住这条假绿路径的就是检查 9 的收据核对，现已实测其挡住。

- **绑定行本身的双极性实测**（不是沙箱，是真表文本）：在 HEAD 的本地克隆里
  （`git clone --local --no-hardlinks`，不碰共享工作树）对 `src/varint.rs` 追加一行后提交：
  行 = `NONE NONE` ⇒ `commit-msg` 退出 1 并报 "these source files have no verified
  model bound to them"；行 = `… Varint.v extraction-oracle` ⇒ 退出 0。
  即这一行确实是解冻 `src/varint.rs` 的那一行。
  （绑定表的封闭性由 `verification/scripts/assert-model-code-binding-is-total.sh` 检查。）

- **发现（登记，未修）**：解码器接受非规范编码。`decode [128;0] = Decoded 0 2`，
  而 `encode 0 = [0]`。两条记录逻辑相等时字节相等，**只**因为编码器规范
  （`encode_final_group_is_nonzero`），读路径上没有任何检查在保证它。
  对内容寻址的 chronicle 来说这条值得知道：内容哈希的稳定性依赖写路径而非读路径。
  当前不构成 bug（段内 varint 只由本引擎产生），因此按引擎冻结政策只登记不改。
  这条同时纠正了一个常见的错误命题：「同一个数只有一种合法编码」对本编解码器
  **是假的**；真命题是 `canonical_decoding_is_the_encoding` 的条件形式。

### 2. Checksum —— CRC-32/ISO-HDLC

- **模型文件**：`verification/domains/storage-engine/models/rocq/Checksum.v`
  （抽取指令 `models/rocq/ChecksumExtraction.v`；oracle 胶水 `oracle/checksum_oracle.ml`）
- **被约束代码**：`src/checksum.rs`（`crc32_ieee` / `crc32_update`）
- **工具与版本**：Rocq 9.2；OCaml 5.5.0（裸 `ocamlfind ocamlopt`）；`cargo test --release`。
- **为什么这个模型的价值不在差分上**：差分只能说「这两个实现在我试过的输入上一致」。
  对一个为损坏而设计的存储引擎，真正要的命题是「这一类损坏**不可能**溜过去」——
  它对所有消息、所有位置全称量化，**任何抽样都建立不了**。这类命题只能证。

- **命题**（对应 CHARTER「验证目标」最后一行「抗数据损坏：位翻转、截断、错序、重放」）：

  **已证（全称，无抽样）**

  | 定理 | 内容 |
  | --- | --- |
  | `crc32_difference_is_the_error_pattern` | 等长消息的 CRC 差 = `raw_update 0 (两者 XOR)`。**检出与否只取决于错误图样，与底层数据无关**。下面所有检出结论都是它的推论 |
  | `crc32_equal_iff_error_pattern_undetected` | 上式的等价形式 |
  | `every_single_bit_flip_is_detected` / `flipping_one_bit_of_any_message_changes_the_crc` | **任意消息、任意长度、任意字节、任意比特位**的单比特翻转必改变 CRC。前后有多少完好数据都不影响 |
  | `advance_injective` | 吸收一个零字节是 32 位寄存器上的**双射**。用显式逆证明，不是穷举 2^32：对 `c < 2^32`，`advance c` 的最高字节恰等于 `c` 低字节选出的表项的最高字节，而那个选择的单射性是 256 个值的有限验算 |
  | `trailing_zero_bytes_are_invisible_when_the_register_is_zero` | **否定结论**，见下「发现」 |
  | `chunking_does_not_change_the_checksum` | 流式契约：任意切分点下分块折叠 = 一次算完。这正是 `src/checksum.rs` 文档注释承诺的、也是 vlog footer 定长读校验（§10, F23）依赖的性质 |
  | `crc32_fits_in_32_bits` | 结果永远在 32 位内 |
  | 4 条发布检查向量 | 空串 / `"a"` / `"abc"` / `"123456789"`，由独立定义重算，首次编译即全部对上 |

  **突发检出与零填充：2026-08-20 由「已验算」升级为「已证」**（桥接的做法见下
  §2b；`Checksum.v` 末尾的 REGISTER 已同步改写）

  | 定理 | 内容 |
  | --- | --- |
  | `every_burst_error_of_at_most_32_bits_is_detected` | 任意消息、任意对齐、任意位置：落在 **32 个连续比特位置**内的任意非零错误图样必被检出。不是"一位"也不是"两位"，是那 2^32 − 1 种图样的全体 |
  | `corrupting_a_message_with_a_burst_of_at_most_32_bits_changes_the_crc` | 同一件事的消息级形式：拿任意消息、在任意处打一发 ≤32 比特的突发，CRC 必变 |
  | `appending_up_to_64_zero_bytes_changes_the_register` / `..._changes_the_crc` | 追加 1..64 个零字节**只有在运行寄存器已为 0 时**才不可见。与既有的否定结论 `trailing_zero_bytes_are_invisible_when_the_register_is_zero` 合成**一个二分法**，不再是两句各说一半的话 |
  | `two_messages_differing_in_thirty_three_bits_share_a_crc` | **33 比特这一档有反例**：两条 5 字节消息，差分落在 33 个连续比特位内，CRC 相同。见证由证书机器**构造**、由 `crc32` **求值核对**——构造不被信任，核对才是判据 |

  旧的两条布尔事实（`all_burst_windows_are_independent`、
  `zero_padding_visible_up_to_64_bytes`）**保留但降级为佐证**：它们出自一条
  未验证的高斯消元，而新的证明链一步也不依赖它们。两套互不相干的算法给出
  同一个答案，比其中任何一套单独说话更有说服力，所以不删。

  **反空洞对照**（独立性判定器不是恒真函数——本项目出过这种检查）：
  接受标准基；拒绝 `[1;2;3]`；拒绝重复向量；拒绝 `[0]`；
  **并且在真实 CRC 向量上判别**——窗口放宽到 33 比特即判为相关
  （`thirty_three_bit_window_is_dependent`）。33 不是随手取的数，
  正是 32 次生成多项式挡不住突发的那一档。
  新的证书检查器有它**自己**的反空洞对照（判定器换了，对照就得换）：
  `the_certificate_check_rejects_a_dependent_matrix`（相关矩阵无逆）、
  `the_certificate_check_rejects_a_wrong_inverse`（把正确的逆改一位即拒）、
  `a_degree_sixteen_generator_has_no_certificate`（换成 CRC-16/ARC 的生成多项式
  同样拿不到证书）。**33 比特这一档不能用证书拒绝**——证书只能谈 32 行，
  33 个向量的相关性它表达不了——所以那一档改用反例见证，见上表末行。

  **生成多项式本身是否承重**（参数化后同一算法重跑）：
  `parameterised_agrees_at_the_real_generator`（先证参数化版与开发用的是同一个函数）、
  `a_degree_sixteen_generator_fails_the_same_check`（0xA001 = 反射 CRC-16/ARC → false）、
  `the_zero_generator_fails_the_same_check`（0 → false）。
  即：这项检查**不是**换任何多项式都能过。

- **绿证据**：
  - 域门禁 `verification/domains/storage-engine/scripts/run-domain-gate.sh`
    现为 **18 项检查覆盖两个模型**（1–9 varint、10–18 checksum），已重构成
    「加第三个模型只需三行」的形状。
  - 检查 11：**Checksum.v 的 66 条 `Theorem`/`Lemma`/`Example` 全部
    `Closed under the global context`**（名字从文件里 grep 出来，不是手写清单，
    所以新加的证明无法靠"忘了登记"逃过）；`Axioms:` 行数 = 0。
    检查 2 同样对 Varint.v 的 64 条断言同一件事。
  - 检查 15：语料**逐记录走一遍**（python，不信生成器自报，也没有任何 header 记录
    字节数）——471,143 条消息 + 400,800 条链式用例 = **59,555,314 消息字节**
    （≥ 声明下限 50,000,000）。
  - 检查 17/18：差分 0 失配；另有**穷尽单比特扫描 16,640 例**与
    **随机突发抽样 2,000,000 例**。两者**现在都是已证类**（2026-08-20 起，
    见 §2b）；收据字段随之从 `burst_cases_sampled_not_proved` 改名为
    `burst_cases_sampled_proved_class`。抽样没有因此变成证明——它买的是
    **slicing-by-8 快路径的覆盖**，数学settled之后实现缺陷仍然住在那里。
  - 上述数字全部取自 HEAD `ac6ea19f4b63a955e0a93fff0ef7318732bc0d18` 的门禁运行
    （即下面那次红观察的基线），18/18 全绿，约 2 分 20 秒；
    varint 侧同一次运行报 30,914,912 例、digest `b01887e603159058`，
    checksum 侧 digest `d56e04383073fd1d`。
  - 语料构成：全部 1、2 字节消息穷尽；长度 0..80 每档 64 个新随机负载
    （跨 slicing-by-8 边界）；同档全 0 与全 0xFF；4 条 ASCII 检查向量；
    40 万条随机消息（长度 0..256）。**链式段**：任意初始寄存器 + 长度 0..40，
    长度 0..24 每档 32 例加密集覆盖——`crc32_ieee` 永远无法把寄存器驱动到
    任意初值，而任意初值正是 `crc32_update` 每个非首块看到的东西。
    Rust 侧还对每个链式用例做**任意切分点的分块折叠一致性**断言。
- **绑定形式**：`extraction-oracle`
  （`verification/domains/storage-engine/MODEL-CODE-BINDING.txt` 第 37 行）
- **绑定的红证据**：
  `verification/domains/storage-engine/scripts/selftest-checksum-binding.sh`，
  **最新一次：HEAD `986cfa000aebe8c452e35230f05842d0f9ada9df`，基线 GREEN +
  9/9 变异全部 RED**（2026-08-20，桥接落地后整套重跑并新增两条变异）。
  更早：HEAD `ac6ea19f4b63a955e0a93fff0ef7318732bc0d18` 与 `a41a194` 各 7/7。
  判据是**域门禁自身的退出码**，日志只用来核对红得对不对：

  | # | 变异 | 门禁退出 | 变红处 |
  | --- | --- | --- | --- |
  | 1 | 生成多项式 `0xEDB8_8320` → `0xEDB8_8321` | 1 | crc32_ieee mismatch @ case 0（1 字节） |
  | 2 | 逐字节余项路径 `crc >> 8` → `>> 7` | 1 | crc32_ieee mismatch @ case 0 |
  | 3 | slicing-by-8 的 `TABLES[7]` → `TABLES[6]` | 1 | crc32_ieee mismatch @ **case 66304，8 字节** |
  | 4 | 去掉末尾取反 | 1 | crc32_ieee mismatch @ case 0 |
  | 5 | **模型**多项式改成 0xA001（反射 CRC-16/ARC） | 1 | `coqc` 在 **Checksum.v:93 `check_vector_a`**：`Unable to unify "3904355907" with "4278233217"` |
  | 6 | **模型**突发窗口 32 → 33 比特 | 1 | `coqc` 在 **Checksum.v:618 `all_burst_windows_are_independent_computed`**：`Unable to unify "true" with "false"` |
  | 7 | **模型**`window_byte_count` 的 `(r+31)/8` → `(r+32)/8`（窗口错一个字节） | 1 | `coqc` 在 **Checksum.v:1156 `a_burst_at_offset_zero_occupies_four_bytes`**：`Unable to unify "[255; 255; 255; 255]" with "[255; 255; 255; 255; 0]"` |
  | 8 | **模型**未验证搜索的增广矩阵由单位阵改为全零 | 1 | `coqc` 在 **Checksum.v:1263 `every_burst_window_is_certified`**：`Unable to unify "true" with "false"` |
  | 9 | 差分测试自己静默 skip | 1 | 检查 18：`no checksum receipt at … the differential did not run` |

  第 3 行是这张表里最值钱的一条：它**只影响 ≥8 字节的快路径**，前 66,303 个用例
  （全部 1、2 字节消息等）照样通过，直到第一条 8 字节消息才红——它是
  「语料真的驱动了长输入，不只是短输入」的证人。
  **第 7、8 行是本轮为新桥接加的**，各打一个不同的东西。
  第 8 行是这两条里更重要的：它把**未验证的搜索**改坏，而门禁在
  `every_burst_window_is_certified` 上变红——即"搜索出错只会让检查失败、
  不会造出假定理"这句设计主张，是被观察过的，不是被声称的。
  第 7 行有一处**我预测错了**：我以为它会在交叉核对
  `the_burst_basis_matches_everywhere` 上变红，实际先在更靠前的可读性样例
  `a_burst_at_offset_zero_occupies_four_bytes` 上炸。两者都会抓到它，
  只是样例排在前面。**记下来是因为"预测的红处"不是证据，"观察到的红处"才是。**

  第 5、6 行是监管者要求的「针对检出能力本身」的变异：它们打的是**模型**，
  且各自精确命中预期的那一条——发布检查向量拒绝换多项式，
  突发独立性事实拒绝放宽窗口。第 6 行同时证明 32 这个界是**紧的**。
  第 7 行打的是 harness 而不是代码：`cargo test` 在该变异下仍绿，
  唯一挡住这条假绿路径的是检查 18 的收据核对。

- **同批回归（重要）**：域门禁从「9 项检查、一个模型」重构成「18 项、两个模型」后，
  **varint 的红观察整套重跑**确认没被改坏：`selftest-varint-binding.sh`，
  HEAD `8c37bd92d6ca5086411dd83603c7c4a66cd213c3`，基线 GREEN + **6/6 变异全部 RED**，
  含那条只改游标不改返回值的第 5 行与那条打 harness 的第 6 行。
  重构一个被别的证据引用的门禁，就必须重跑那些证据——否则台账里的红证据
  指的是一个已经不存在的门禁。

- **发现 1（登记，未修；已写进 DESIGN.md §3b）**：
  **CRC-32 不负责截断/补零。** 一旦运行寄存器归零（等价于该消息 CRC = 0xFFFFFFFF），
  追加任意多个零字节完全不改变 CRC。证人只有四字节：`FF FF FF FF` 的 CRC 就是
  0xFFFFFFFF，所以 `FF FF FF FF` 与 `FF FF FF FF 00 00 …` **CRC 完全相同**
  （`four_ones_have_the_all_ones_crc` + `zero_padding_after_four_ones_is_invisible`，
  均机器验算）。ashdb 不依赖 CRC 做这件事——每个结构都带显式长度字段——
  这条定理正是「长度字段是承重的，不是冗余的」的理由。

- **发现 2（方法论）**：`lia` 在 N 的 `/`、`mod` 上会把它们抽象成不透明原子后失败
  （varint 那轮已踩过一次，这轮又踩到）。凡涉及 N 的除法/取模，显式重建等式，别指望 lia。

- **发现 3（方法论，2026-08-20，代价 ~1 小时）**：**Rocq 的 `Qed` 会因为定义的
  形状而指数爆炸，而 elaboration 全程 0.0 秒**。递归定义写成

  ```text
  if 条件 then N.lxor (f m) (递归 rest) else (递归 rest)
  ```

  时递归调用**出现两次**；掩码是符号量则两个分支都不可约，32 个下标的项
  在失去共享后有 2^32 个叶子，内核转换根本停不下来（实测：一条 elaboration
  用时 0.0 s 的引理，`Qed` 跑了 4 分钟仍未结束，RSS 519 MB 且在涨）。
  改成 `N.lxor (if 条件 then f m else 0) (递归 rest)`——**只留一次递归出现**
  ——项就是线性的，全文件编译 0.2 秒。诊断方法值得记：把证明体逐条 `Time`，
  发现每一步都是 0 秒，然后把 `Qed` 换成 `Admitted` 对比——**慢在哪一侧，
  `Time` 是看不见的**。

- **发现 4（方法论，同日，代价 ~70 秒/次编译）**：把一个 `forallb ... (seq 0 64)`
  藏在具名 `Definition` 后面，会让内核在"必须看穿这个常量"的那一刻**选择用普通
  求值器展开那 64 项**，而不是把常量 delta 掉：同一个 `vm_compute` 0.75 秒算完的
  检查，`Qed` 要 70 秒。把引理直接**以 `forallb` 的形态陈述**（具名常量只放在
  单项判据上），70 秒回到 5 秒。两条发现同源：**内核的转换策略对定义形状敏感，
  而 `Time`/elaboration 计时对此完全无感**。

### 2b. 桥接：把「验算过的布尔值」变成 crc32 的定理（2026-08-20）

- **模型文件**：同 `Checksum.v`（新增约 450 行，位于生成多项式对比一节之后、
  末尾 REGISTER 之前；文件从 819 行长到 1537 行）。
- **它还的是哪笔债**：本台账「待办 → 欠账」里那条最大的
  ——`all_burst_windows_are_independent = true` 已验算、三条桥接引理未写
  （窗口分解、高斯消元正确性、整字节因子化）。

**关键决定：中间那条引理不是写出来的，是删掉的。**
原计划要证「高斯消元正确」。改成：**消元降级为搜索，输出被检查**。

- `search_for_an_inverse`（未验证）在 GF(2) 上做 Gauss-Jordan，给出一个候选逆矩阵；
- `inverse_certificate_is_valid`（**已验证的检查器**）用 32 次求值判定这个逆是不是真的；
- `certified_rows_have_a_trivial_kernel`：证书有效 ⇒ 该矩阵核平凡。
  证明只用到线性映射由 32 个基像决定（`a_linear_map_is_its_basis_images`）
  与 32 位字等于自身比特的选择（`a_word_is_the_selection_of_its_own_bits`）。

**搜索有 bug 只能让检查失败，不可能造出假定理**——这比"证明消元正确"更强，
因为它连"我的消元实现和我证的那个算法是不是同一个"这层缝都不留。
代价是约 450 行，而不是"证 Gauss-Jordan 正确"那个量级。

三条桥接引理的现行归宿：

| 原欠条 | 现在由谁承担 |
| --- | --- |
| 窗口分解 | `burst_image_is_the_window_matrix`（+ `window_bytes_linear`、`raw_update_linear`）：把 32 位掩码摊成 32 个基像的 XOR |
| 高斯消元正确性 | **不再需要**。`certified_rows_have_a_trivial_kernel` 取代之 |
| 整字节因子化 | `every_burst_error_of_at_most_32_bits_is_detected` 里对 `advance_iterate_preserves_nonzero` 的那一步（尾随整字节是双射，不改变非零性） |

**一条独立的交叉核对**：`the_burst_basis_matches_everywhere` 逐条验算
「`burst_window_vectors` 这条**手推**公式 = 对应单比特错误的真实 CRC 像」，
8 种对齐 × 32 个位置全覆盖。手推公式此前从没有任何东西核对过。

**红证据（本轮实测，见 §2 的变异表第 7、8 行）**：
`selftest-checksum-binding.sh`，HEAD `986cfa0`，基线 GREEN + **9/9 全部 RED**。
变异 7 把 `window_byte_count` 的 `(r+31)/8` 改成 `(r+32)/8`（窗口错一个字节）；
变异 8 把未验证搜索的增广单位阵换成全零——后者正是"搜索坏了只会使检查失败、
不会造出假定理"的证人，它在 `every_burst_window_is_certified` 上变红。

**绿证据**：域门禁 HEAD `e31d97d`，**27 项检查 0 失败**；
检查 11 报 **114 条证明全部 `Closed under the global context`、`Axioms:` 行 0**
（改动前是 66，见下"检查 11 曾经看不见 `Corollary`"）；
检查 18 的差分摘要 `d56e04383073fd1d` 与语料计数
471,143 / 400,800 / 59,555,314 **与改动前逐字节相同**——即 Rust 侧一个字节没动，
本轮全部是模型侧的增长。

**仍未做（诚实登记，已写进 `Checksum.v` 的 REGISTER）**：

- 零填充 **> 64 字节**：证书只验到 64，k = 65 既未证也未否证；
- **2^-32 计数结论**：机器现在有了（它要的是"末四字节到寄存器的满射"，
  同一套证书论证），但那是关于损坏**分布**的陈述，而这个文件里没有分布。
  **故意不做**，不是忘了；
- 两比特错 / 汉明距离界、重排重放、截断——理由与原先相同，未变。

### 2d. 单语言的 needle 在双语仓库里是结构性盲区（2026-08-20，我自己踩的）

改机制时要把它的**散文描述当作受辖位点集合做 R2 全枚举**——这条规约我照做了，
用的是 `git grep -i 'burst'`。它找出 5 处（`tests/`、门禁脚本、自检脚本、
本台账、监管台账），**全是英文**，然后我据此提交了机制改动。

漏掉的是 `DESIGN.md` ——**它写的是「突发」**。规范正文里那条
「未证（不要当成已证）：长度 ≤ 32 比特的突发错必被检出」就这样比机制多活了一个提交
（补在 `c8e285a`）。

「零发现」在这里的意思不是「规范没讲这件事」，而是**「我的 needle 看不见半个
haystack」**。与 the engineering notes 里那条 round-6 的坑同族，但换了张脸：
**本仓库是双语的**，所以单语言检索是一种结构性的看不见。
规约：机制关键词的 R2 枚举必须**同时用中英两组词**跑，
或者先用一个宽到必然命中已知位点的模式做阳性对照。

### 2c. 检查 11 曾经看不见 `Corollary`（2026-08-20，本轮顺带修掉）

公理自由检查抓的是 `^(Theorem|Lemma|Example)`。`Checksum.v` 里有三条 `Corollary`，
其中 `flipping_one_bit_of_any_message_changes_the_crc` **是本台账当作已证引用的
头条结论之一**——它从落地那天起就没被 `Print Assumptions` 看过。
门禁打印的 "66 proofs" 对它抓到的名字是真话，对它没抓到的名字保持沉默。

**把清单加宽不是修法**，加宽后的清单还是清单。现在的形状是**封闭**：
文件里每一个行首 vernacular 必须落进三个集合之一
（证明类 / 假设类 / 无证明义务类），**落不进去就是红**；
`Axiom|Parameter|Conjecture|Hypothesis|Variable|Admitted` 出现在行首直接红。
两份重复实现（通用模型一份、Format 一份）合并为一个函数。

**红观察**（在 `git archive` 出来的临时树里做，绝不碰共享工作树）：
给 `Varint.v` 追加 `Locate N.lxor.` → `Varint.v uses vernacular(s) this gate
cannot classify: Locate`；给 `Format.v` 追加 `Axiom zz_probe_assumption : True.`
→ `Format.v declares an assumption: 531:Axiom zz_probe_assumption`；
门禁 exit 1、27 项中 2 项失败。**两个探针都仍能通过 `coqc`**，
所以这两条红是新检查报出来的，不是编译失败穿着它的衣服。

**R2 兄弟位点全扫**：`git grep -c 'Print Assumptions' -- .` 全仓**只此一处**
（本域门禁）。另一处 Rocq 模型 `distributed/formal-models/rocq/ClockWindowArithmetic.v`
的判据只有 `coqc` 退出码，没有公理检查——已写进 `a cross-domain proposal` 转 s2，
并注明那里没有活缺陷（无 `Admitted`；`Variable`/`Hypothesis` 在 `Section` 内属合法用法）。

### 3. Format —— 段记录层（`test-vector-corpus`，已毕业）

- **模型文件**：`verification/domains/storage-engine/models/rocq/Format.v`
- **目标代码**：`src/format.rs` 的 `encode_record` / `decode_record_view` / `decode_tail`
- **绑定形式**：`test-vector-corpus`（CHARTER 指定），**已毕业**。
  本域第三行出 NONE，也是**第一个用较弱形式绑定**的文件。
  绑定门禁：`3/19 source files bound (2 via extraction-oracle)`。

- **已证（18 条，全部 `Closed under the global context`；门禁第 20、21 项）**：

  | 定理 | 内容 |
  | --- | --- |
  | `take_span_ok_shape` | 所有对敌意 buffer 的读都经过 `take_span`；它成功即蕴含 `next ≤ length buf` 且切片长度恰为请求长度。**「不会读过缓冲区末尾」就落在这里** |
  | `decode_record_never_reads_past_the_buffer` | 解析成功时 `consumed ≤ length buf` |
  | `no_allocation_exceeds_the_input` | **`length key + length value ≤ length buf`**：敌意长度字段不可能让拷贝大于喂进来的输入 |
  | `decode_length_ok_shape` | 长度字段的性质**直接用 Varint 的已证合同当前提**（`decode_consumes_at_most_maximum`、`decoded_value_fits_in_u64`），不重新推导。这是先绑 varint 的回报 |
  | `length_conversion_never_fails` | `decode_len` 里的 `usize::try_from` 在 64 位目标上不可能失败——那条错误路径是死的。以定理形式登记，不是注释 |
  | `unknown_flags_are_rejected` | 任何落在 TOMBSTONE\|EXTERNAL 之外的 flag 位必被拒 |
  | `decode_record_is_total` / `decode_tail_is_total` | 任意输入都落进「解析成功」或「已分类错误」，无第三种 |
  | `timestamp_roundtrip` + 小端引理 | 8 字节小端往返 |

- **语料与覆盖（`test-vector-corpus` 非装饰性的关键设计）**：
  语料不是手写清单，是**枚举**；而且**覆盖率本身是 Rocq 里的机器验算命题**
  （`corpus_covers_every_outcome_class_computed`），不是 shell 脚本里数个数。
  - 核心语料 **1,053** 条，六个结果类的实测分布 `[14; 499; 504; 20; 8; 8]`
    （`core_class_populations` 钉住），门槛 `minimum_per_class = 8`。
  - 扩展语料 **66,589** 条 = 核心 + **全部长度 ≤ 2 的字节串穷尽**。
    覆盖率只在核心上验算（66k 条的 `vm_compute` 实测跑不完，>10 分钟），
    所以诚实的划分是：**覆盖率在核心上已证，广度在扩展上叠加**。
  - **反空洞对照**：`coverage_checker_rejects_a_degenerate_corpus`——
    单条语料必须被判为未覆盖。
  - **过程事实**：`core_class_populations` 第一版写的是我**猜**的数字，
    结果覆盖率命题直接变红——实测有两个类各只有 2 条。
    处置是**加宽语料**（把敌意用例在四个合法 flag 值上各来一遍），
    **不是降门槛**；随后门槛反而从 4 提到 8。检查器抓住了语料，记录在案。

- **阻塞已解除（上一轮的发现，本轮落地）**：
  `src/lib.rs:49` 曾是 `mod format;`（私有），`tests/` 够不到解析函数，
  66,781 条向量无处可去。监管者据此加了一条**被证明的可见性豁免**：
  `assert-staged-diff-is-visibility-only.sh` 取零上下文 staged diff、
  剥掉可见性前缀后要求增删两个多重集相等，相等才放行。
  于是 `mod format;` → `pub mod format;` 得以单独提交（提交 `1f2ddf0`）。
  **够不着的实现是绑不上的实现**——唯一性之外还要可达性，两者都是模块边界的性质。

- **可见性豁免的一个缺口（已上报）**：我想写 `#[doc(hidden)] pub mod format;`
  （为验证而公开、不对外宣传），豁免脚本也明确支持该属性——但它**过不了 `cargo fmt`**：
  rustfmt 把属性挪到单独一行，一换一就变成一删两增，多重集相等随即失败。
  即豁免接受一种格式化器不会保留的写法。已写进提案；本轮用的是朴素 `pub`，
  **更大的 API 面是这条路的真实代价，不是偏好**。

- **可达性的二阶代价（实测）**：`pub` 之后 `src/format.rs` 的 clippy 发现从
  **11 涨到 25**，代码一个字没改——pedantic 的 `missing_errors_doc` /
  `missing_panics_doc` / `must_use_candidate` **只对公开项生效**。
  让一个东西可绑定，不是免费的。已清零（提交 `8dd9c22`）。

- **语料与绑定证据**：
  - 模型生成 **66,781 条向量**（`corpus_extended`），Rust 侧逐条回放，
    **首次运行即全部一致**——模型是两轮前独立写的。
  - 门禁 22–27 项：抽取 → 建 writer → 产语料 → **python 独立走一遍文件**
    校验条数与六个类的分布（写者自己的汇总不作为关于写者的证据）→ 回放 → 核收据。
  - Rust 侧**也**重数自己回放到的类分布，任一类低于 8 即失败：
    语料与回放两侧都得承认覆盖发生过。
  - **一个靠看数字才发现的真实弱点**：初版语料 66,589 条里**只有 14 条解析成功**
    （穷尽的 2 字节块几乎构不成合法记录），也就是说"接受路径"上的缺陷几乎无人拦。
    补了一组系统化的合法记录（四个 flag 值 × 跨一/二字节 varint 边界的键值长度），
    parsed 类 **14 → 206**；钉住的样例数字是**重新测量**的，不是手改的。
    自检的变异 5（时间戳被旋转）**只有接受路径看得见**，它就是这条覆盖的证人。

- **绑定的红证据**：`verification/domains/storage-engine/scripts/selftest-format-binding.sh`，
  HEAD `4c547eb`，基线 GREEN + **7/7 变异全部 RED**：
  未知 flag 卫兵放宽、`take` 边界差一、`checked_add` 变 `wrapping`、
  键值长度字段互换、时间戳旋转、**模型**删掉 hostile 语料（Rocq 覆盖率命题拒绝编译）、
  回放测试静默 skip（检查 27 的收据挡住）。
  编辑 `src/format.rs` 清 lint 后**按我自己立的规矩重跑**：
  HEAD `8dd9c22`，基线 GREEN + **7/7 全部 RED**，且七个靶串在编辑后仍各命中一次。

- **两条操作教训（本轮新增）**：
  1. **`git commit -m "…"` 里的反引号会被 shell 执行。** 我的一条提交信息里
     `` `consumed` `` 被当成命令跑掉了，正文留下一个空洞（`27d79ef`）。
     `git commit --amend` 修好了本地，但那条提交**已经推送**——
     改写已发布历史需要 force push，而这是一棵四会话共用的树。
     处置：`git reset --soft` 退回已发布的那次提交（`--soft` **完全不碰工作树**，
     不会像 `--hard` 那样毁掉别人未提交的改动），保留正文里的空洞，
     把更正写在这里。**为一个词改写共享历史，代价大于收益。**
     规约：提交信息一律用**引号 heredoc**（`-F -` + `<<'EOF'`），不用 `-m "…"`。
  2. **门禁与自检仍然不能并发**（上一轮登记的锁尚未做）。本轮全部串行执行。

- **未做**：`decode_index`、`decode_descriptor`（含 span 重叠检测与 `MAX_SPANS`）
  尚未建模。descriptor 那块的敌意性质（重叠 span 伪造巨大 `total_len`）
  是下一轮最值钱的目标。

## 重复实现普查（2026-08-20）

**为什么要有这一节**：s3 发现 chronicle 自带第二份 varint 解码器
（`src/bin/chronicle/repository.rs` 的 `read_varint_hashed`，溢出守卫与
`src/varint.rs` 逐字符相同，**是副本不是共享位点**）。我的 Rocq oracle
只绑住引擎那一份；真正解析 tree 对象的那份未被验证，两者漂移时没有任何东西会红。
监管者把这条概括为：**一个被验证的实现，只有在它是唯一实现时才值钱**——
即 R5 咽喉点原则推广到验证本身。

**工具**：`verification/domains/storage-engine/scripts/census-duplicate-implementations.sh`，
已接为域门禁第 19 项检查。

**它是什么、不是什么（诚实）**：**基于拼写的探测器**。the engineering notes 已经记着拼写黑名单
原理上补不完（round-3 实测三种拼法绕过）。所以它**不能证明不存在**，也不这么声称。
它能做的是证明**自己还在看**：四条阳性对照必须持续命中，掉一条就红。
强形式（按名称解析，如 clippy `disallowed-methods` 之于 R5 咽喉）在这里**用不了**——
重新实现的人是**定义自己的函数**，没有可解析的被调用方路径。这条不对称正是
它是「普查」而不是「不存在门禁」的原因。

### 本域结果（storage-engine）

| 位点 | 性质 | 后果 | 处置 |
| --- | --- | --- | --- |
| `src/writer.rs:13-19` `varint_length` | **重新推导** varint 的 7 比特分组长度规则，未调用 `varint::encode_u64` | 与 `src/varint.rs` 漂移时**没有任何东西会红**。后果是**块切分的尺寸会计**算错（决定"超大记录是否独占一块"），不是数据损坏——真正的编码仍由 `format::encode_record` 调 `varint::encode_u64` 完成 | **登记不修**（src/ 冻结）。它是 `fn`（私有），tests/ 够不着，所以**目前无法在不动 src/ 的前提下机械钉死**。解冻后的正确做法是删掉它、改用已绑定原语 |
| `src/writer.rs:96-101` `record_length` | **重新推导**记录布局 `1 + varint(klen) + varint(vlen) + 8 + klen + vlen`，与 `format::encode_record` 写出的布局是两份知识 | 同上：漂移只影响块切分决策 | **部分钉死了，但不是靠定理**：`Format.v` 至今**没有**给出记录长度的闭式定理（`decode_record_success_shape` 只给了 `consumed ≤ length buf` 一类的界）。真正钉住布局的是**语料**——206 条合法记录里每一条的 `consumed` 都由模型算出、由 Rust 逐条比对，所以规范面这侧现在是经验性钉死的。`src/writer.rs` 那份私有副本仍然没有任何挂钩 |
| CRC-32 | **零重新实现**。`manifest.rs` / `segment.rs` / `vlog.rs` / `writer.rs` 的每一处都走 `crate::checksum::crc32_ieee` 或 `crc32_update` | — | 无需处置。这是本次普查唯一一个"确实只有一个实现"的原语 |

**域外（登记，不属本域处置范围）**：`src/bin/chronicle/repository.rs`
的 `read_varint_hashed`（domain = chronicle，s3 已知悉）。
本域普查把它当**阳性对照**用——storage-engine 报「零同类重复」这句话，
只有在同一条检索**确实命中**这一处时才有意义。

**已知误报（登记，勿追查）**：`tests/checksum_differential.rs` 在 varint-ENCODE
形状下命中一次，来源是其中 xorshift 随机数发生器的 `>> 7`。误报的代价是读一行；
漏报才是这个脚本要防的失效，所以正则保持宽松。

**跨引擎一致性（round-4 新增）**：`git grep`（POSIX ERE）与文件系统 `grep`（BSD）
必须对同一个模式选出同一批文件，不一致即红。加这条是因为它**真的不一致过**：
原正则里的 `>> 7\b` 在 git grep 下 `\b` 未定义、在 BSD grep 下是词边界，
于是同一个普查在两种引擎下答案不同（文件系统侧多出上面那条 xorshift 命中）。
the engineering notes 的「BSD sed 不支持 `\b`」记的是同一个陷阱，它不是 sed 专有的。
现已去掉 `\b`，并让两种引擎互为对照。

**红证据**：把 varint-decode 正则改瞎 → 两条对照丢失、退出 1；
把 CRC 正则改瞎 → 一条对照丢失、退出 1；两次都按字节还原
（sha256 `a6cf9b888abb0e878a602ddc7dc11d270a688f4c15f83cb4a543fd3cb5c8602f`）。
跨引擎检查另有独立红观察：在 `tests/` 放一个**未跟踪**的 varint 解码副本，
git grep 看不见而文件系统 grep 看得见 → 退出 1 并点名该文件；删除后回绿。

**round-4 实测（重要）**：普查作为域门禁第 19 项，**第一次在自检的
`git archive` 解压树里跑就红了——四条阳性对照全丢**。原因是那棵树没有 `.git`，
`git grep` 根本不是"没匹配"而是"搜索失败"，而失败被 `|| true` 吞成了空结果。
**对照抓住了它**：这正是它们存在的理由。现已改为按是否在 git 仓库内选择搜索方式，
且退出码 >1（搜索工具自身失败）一律红，不再伪装成"干净"。
**过程教训**：第一次跑探针时 shell 函数里用了只读变量名 `status` 而中途崩溃，
**把变异留在了文件里**——而该文件当时**未被 git 跟踪**，`git checkout` 救不回来。
这正是 the engineering notes「破坏性工具会毁掉未提交工作」那一条，在"未跟踪文件"上更凶：
连回退的余地都没有。之后是靠"文件里不许出现探针文本 + 三条正则逐条读回"
确认内容正确的，不是靠"它现在跑绿了"。

## 最严格 lint 清理（2026-08-20）

配置面（`.shellcheckrc` / `.markdownlint-cli2.yaml` 等）归 build-config，本域只清自己的文件。

| 面 | 前 | 后 | 压制 |
| --- | --- | --- | --- |
| shellcheck（4 个 `.sh`） | 254 | **0** | **0** |
| markdownlint（4 个 `.md`） | 96 | **0** | **0** |
| python | 本域无 `.py` | — | — |

`markdownlint-cli2` 必须加 `--no-globs`，否则 CLI 路径与配置里的 `globs` **取并集**、
实际 lint 整个仓库（s2 实测，监管者已更正）。本域正确命令下：
`Linting: 4 files / Summary: 0 issues`，退出 0。

**手册说本域的 markdown 只有 `DESIGN.md`，实际有四个**
（`DESIGN.md`、`CHARTER.md`、`LEDGER.md`、`a cross-domain proposal`），
另外三个合计 66 处发现，差点因为没人数而整批漏掉。

### 自动修复之后的验收判据（照抄 s2，比"还能跑"强得多）

格式化是会**悄悄改行为**的改动，所以判据是**与 lint 前基线逐字节相同**：

- 域门禁检查 1–18、20–21 的输出与 lint 前（HEAD `a59d04c`）**逐字节相同**
  （第 19 项按设计变了：新增跨引擎对照）。
- `selftest-varint-binding.sh` 的判定行（基线 GREEN + 6 条 RED 及其 reason 串）
  与 lint 前（HEAD `8c37bd9`）**逐字节相同**；
  `selftest-checksum-binding.sh` 同理与 HEAD `ac6ea19` 逐字节相同。
  这两个自检的判据是**被测门禁自身的退出码**，所以它们尤其需要这种验法。
- 两个自检里的**变异表是逐字节快照比对过的**：13 条目标串在格式化前后完全一致，
  且仍然逐条精确命中 HEAD。若 shfmt 把某个引号内的续行重排了，
  所有变异都会静默不命中，而自检会**报告成功却什么也没测**。
- 三个表格文件的**列数与单元格内容**与 lint 前逐行比对无变化——
  这条是冲着 s2 那个 MD056 去的：它的 §7.3 有一行在三列表里写了四格，
  **多出来的一格被渲染丢弃，丢的正是 `retire` 的节点侧效果**。
  我的 MD060 修法是按 `---` 出现次数重建分隔行，
  对 `|------|` 这种宽分隔行会**把一列拆成两列**——所以必须验，不能假设。
  实测本域没有宽分隔行，列数序列前后完全一致。

## clippy 棘轮清零（2026-08-20）

`Cargo.toml` 打开了 clippy 全部组（all + pedantic + nursery + cargo）。
冻结规则与最严指令在此冲突，监管者用棘轮解：逐文件钉死、只许降，
**且已绑定文件必须为零**。第一次跑就打在本域唯一两个可编辑文件上。

| 文件 | 前 | 后 | 冻结？ |
| --- | --- | --- | --- |
| `src/varint.rs` | 3 | **0** | 否（已绑定） |
| `src/checksum.rs` | 10 | **0** | 否（已绑定） |
| `tests/varint_differential.rs` | 10 | **0** | 否（`tests/` 从不冻结） |
| `tests/checksum_differential.rs` | 14 | **0** | 否 |

后两行没人要求我做。`tests/**` 不在冻结范围内，那 24 个发现和 `src/` 里的 13 个
一样"没有借口"——只是没有任何子句这么说。**冻结与否才是那条线，
绑定与否只是它的特例**（已写进提案）。而且它们是本 campaign 我自己写的文件：
一边报"最严档、零压制"一边在自己刚写的代码里留 24 个发现，
正是我刚提醒过监管者的那种"数字比它度量的东西干净"。

**行为未变，这不是断言**：差分摘要与改动前**逐字节相同**——
varint `b01887e603159058`（30,914,912 例）、
checksum `d56e04383073fd1d`（59,555,314 消息字节）。
域门禁 21/21；两个红观察自检重跑：varint **6/6 RED**（HEAD `4565371`）、
checksum **7/7 RED**（HEAD `997c3c6`）。棘轮从 371 降到 347。

**耦合，差点没注意到**：`crc32_update` 余项路径那行
（`byte as u32` → `u32::from(byte)`）**正是 checksum 自检的变异 2 的靶串**。
同提交改了变异表，并**重验全部 13 条靶串**：各出现恰好一次且仍能精确命中。
若漏掉，变异 2 会静默不命中，自检会报 7/7 而实际只测了 6 条。
**改被绑定的代码时，先问"哪个变异表引用了这一行"。**

**`rust-allow` 口径**（监管者数到 20、我先报 13，都对但denominator不同）：
同一条命令下全仓库 20、本域 **16**、chronicle 4；
我上一版漏了 `src/` 里的三处。该模式只认两种拼写，本域另有 4 处别的 allow
（`too_many_arguments` ×3、`len_without_is_empty` ×1）它看不见；
若口径改成"所有 allow/expect、仅活代码"，本域是 20。详见提案。

## 测试文件 clippy 清零 + 两条操作教训（2026-08-20）

棘轮的零要求从"已绑定"扩到"**未冻结**"（我上一轮提的推广）之后，
落在 13 个既有测试文件上。本域 54 处，chronicle 3 处（s3 的，我改不了）。

**本域 54 → 0。** 仓库总数 347 → 293。本域现在**没有任何可编辑文件带发现**——
剩下 12 个带发现的文件全部是 `MODEL-CODE-BINDING.txt` 里绑定为 NONE 的冻结文件。

验证：`cargo test` 21/21、域门禁 21/21、差分摘要 `b01887e603159058` 与
`d56e04383073fd1d` **与改动前逐字节相同**、`gate-selftest.sh` 13 对全部仍 red-capable、
`tests/fixtures/mutations/` 13 个夹具全部仍能干净施用、
两个绑定红观察在 HEAD `efbf6a0` 重跑：varint **6/6 RED**、checksum **7/7 RED**。

### 教训一：`cargo clippy --fix` 的爆炸半径是编译单元，不是你点名的文件

我用 `--fix` 做机械批量。按 test target 逐个跑是安全的，跑之前我还做了 `src/` 的
哈希快照并核对通过。然后我为了排查"它为什么什么都没改"**多跑了一次**
`--fix --test protocol`——**那一次重写了 10 个冻结的 `src/` 文件**
（batch、database、directory、error、format、fsops、segment、view、vlog、writer），
因为 `--fix` 作用于该 target 编译到的**全部**源文件。

`git status` 抓住了它；**我的哈希核对没有**，因为我在多跑那一次之前就已经核对过了，
之后没有再核对。已逐个路径精确还原，并用四条独立证据确认还原是**逐字节**的而不是"大致的"：
`git status -- src/` 干净、两个已绑定文件未动、13 个夹具锚点仍全部命中
（每个都锚在 `src/` 的上下文行上，还原不精确会立刻表现为 stale anchor）、差分摘要不变。

**规约**：`src/` 冻结期间本仓库禁用 `cargo clippy --fix`。
"只改 lint 的工具"仍然是破坏性工具。这条与 the engineering notes 里
`git checkout -- <file>` / `git apply -R` 那两条同族，只是换了件衣服。

### 教训二：域门禁不能并发跑，而目前没有任何东西阻止你这么做

门禁与两个自检共用 `storage-engine-domain-gate` 构建目录，且门禁开头就
`rm -rf` 它。我今天**两次**并发运行：一次让 `run-all` 报了 5 个假红，
一次让 varint 自检的**基线**变红（于是那一轮 5 个 RED 全部作废——
自检的 fail-closed 规则"基线不绿则下面什么都不算数"正确地生效了）。
两次都是我自己造成的，且我在更早的输出里已经写过"它们共用构建目录，不能重叠"。

**欠账（本域，未做）**：给 `run-domain-gate.sh` 加一把锁（`/usr/bin/lockf`，
broker 已有先例），让并发调用排队而不是互相毁。**本轮没加**，因为门禁是所有红证据
指向的那个对象，改它就要按我自己立的规矩重跑两个自检（约 40 分钟）——
所以它是登记的欠账，不是顺手的改动。在锁存在之前，操作规约是：
**门禁与自检严格串行，一次只跑一个。**

## 抑制项清零（2026-08-21，零容忍政策）

用户 2026-08-21 明示：**不允许任何 suppression / ignore / 跳过检查**。
本域在 `27d79ef` 的登记是 `0 0 0 21`：三个文本 lint 列为零，
21 条 Rust `#[allow]`。**权威定义是 `verification/scripts/count-rust-suppressions.sh`
打印什么就是什么**，与它不一致是那个脚本的 bug 而不是措辞之争。

### 21 条的全枚举（本轮做的第一件事）

| # | 位置 | lint | 类别 |
| --- | --- | --- | --- |
| 1-3 | `src/database.rs` 1295 / 1380 / 1481 | `too_many_arguments` | 冻结 src/，**无强制扫描** |
| 4 | `src/database.rs` 2127 | `disallowed_methods` | 冻结 src/，`#[cfg(test)] mod tests` |
| 5 | `src/fsops.rs` 22 | `disallowed_methods` | 冻结 src/，**引擎咽喉点自身** |
| 6 | `src/view.rs` 51 | `len_without_is_empty` | 冻结 src/，**空转**（见下） |
| 7 | `src/vlog.rs` 397 | `disallowed_methods` | 冻结 src/，`#[cfg(test)] mod tests` |
| 8-19 | `tests/` 下 12 个文件的 crate 级 | `disallowed_methods` | **已删** |
| 20-21 | `tests/common/mod.rs` 36 / 39 | `dead_code` | **已删** |

### 14 → 1：测试侧咽喉点（提交 `87f0b3f`）

12 条 `#![allow(clippy::disallowed_methods)]` 覆盖着 **44 个被禁调用点**
（数字来自 `--force-warn` 的强制扫描，不是 grep）。做法不是给它们写理由，
而是**让理由不存在**：44 个调用点全部改走 `tests/common/mod.rs` 的六个函数，
那个模块之于测试就是 `src/fsops.rs` 之于引擎。

**为什么不能直接用引擎的咽喉点**（这条值得记住）：`src/fsops.rs` 存在是为了
**执行** §6b 活性规则，而这些测试存在的目的正是**违反**它们——写半截的 manifest、
孤儿段、翻了位的 vlog。两个咽喉点分开是必然，不是图方便。

两条 `dead_code` 的理由（"每个集成测试二进制各编译一份"）也被删掉了原因：
该模块现在自带两个测试，把每个条目都用上了。**耦合是对的**——删掉其中一个
自测，它盖住的那条警告就回来（实测：`tests/common/mod.rs` 0 → 3）。

### 这比原状**更严**，而且是实测出来的双极性

| 观察 | 判据（被测脚本自己的退出码） |
| --- | --- |
| 往 `tests/crash.rs` 塞一条裸 `std::fs::write` | `RATCHET FAIL: tests/crash.rs rose from 0 to 1`，exit 1 |
| 拿掉探针 | `RATCHET PASS: 279 clippy findings`，exit 0 |
| 删掉 `common` 的一个自测 | `RATCHET FAIL: tests/common/mod.rs rose from 0 to 3`，exit 1 |

crate 级 allow 存在时，第一条**看不见**——棘轮把这 12 个文件钉在 0，
而 allow 让任何直接调用都不计数。现在它们计数。

其余证据：`cargo fmt --check` exit 0；`cargo test` exit 0，22 个二进制 120 项；
`liveness-choke-check.sh` exit 0，`165 call site(s), all sanctioned`；
`count-rust-suppressions.sh` → `storage-engine 8`。

### `src/view.rs:51` 是一条**空转**的抑制（已提案，等裁决）

`#[allow(clippy::len_without_is_empty)]`，而 `is_empty` 就在八行之下。
沙箱副本 + 冷 target 目录实测：删掉它，`len_without_is_empty` 发现数 **0**。
**阳性对照**（否则这个 0 不值钱）：把 `is_empty` 也删掉，clippy 立刻在
同一行报出该 lint（两次）。所以 0 是条件不满足，不是 lint 睡着。

三条 `too_many_arguments` 相反，**确实在压制**：9/7、8/7、9/7，
删掉后棘轮 `src/database.rs rose from 91 to 94`。清它们要把参数收进上下文
结构体，动的是冻结的提交协议与归并路径——按「模型先行」登记为欠账。

### 一条平台事实（差点让我把成功的还原报成失败）

同一个 `CARGO_TARGET_DIR` 里「改坏 → 编译 → 还原 → 编译」，还原之后 clippy
**连续两趟**都重放了属于被改坏那一版的 6 条 `dead_code`。冷目录：0 条；
热目录里 `touch` 一下源文件：0 条。**变异探针的判据必须来自冷 target 目录，
或者还原后先 touch。** 已提案进 the engineering notes 的平台事实节。


## 待办

### 欠账（本域自己欠的，不是别人的）

- ~~**突发检出的桥接引理**~~ —— **2026-08-20 已还清**，见 §2b。
  三条欠条里有两条被写出来，第三条（高斯消元正确性）被**取消**：
  消元降级为未验证搜索 + 已验证证书检查。那条曾经的常设禁令
  （「在它写出来之前，任何地方都不许把突发检出说成已证」）**现已解除**，
  且解除的依据是 `Checksum.v` 里名字叫得出的定理，不是这句话本身。
  `verification/the supervision log` §3m 记录着这条禁令的下达（那是历史，不改），
  监管者若要更新其现状描述，材料在 §2b。
- **零填充 > 64 字节**：证书只验到 64 字节。k = 65 既未证也未否证。
  代价很小（ashdb 不在 footer 之外做填充，且每个结构都带显式长度），
  但它是一条真实的边界，写在这里而不是含糊过去。
- **2^-32 计数结论**：机器已经有了（它要的是「末四字节到寄存器满射」，
  和证书是同一套论证），但它是关于损坏**分布**的陈述，而 `Checksum.v` 里
  没有分布。**故意不做**，不是没想到。

**尚无模型**（CHARTER「验证目标」第 2 行起）：段内键序 / 二分 / range 迭代器、
manifest→run→vlog 引用图与 GC、八步 link-CAS 提交协议、崩溃恢复、
归并与并发 GC。（"格式解析"一行已由 `Format.v` 覆盖记录层；
`decode_index` / `decode_descriptor` 仍未建模，见下。）

**建议的下一个目标**：`src/format.rs` 的 `decode_index` 与 `decode_descriptor`
（含 span 重叠检测与 `MAX_SPANS`）。理由：

1. 文件已经绑定、已经可达、语料生成器与回放 harness 已经在跑——**边际成本最低
   而边际覆盖最高**的一格。§3 结尾早就把它标成"下一轮最值钱的目标"，
   本轮没做它是因为选了还债（理由见下）。
2. 描述符是**外置大 value 的读路径**：伪造的 `total_len`、互相重叠的 span、
   超过 `MAX_SPANS` 的条目——这是敌意输入能变成"按攻击者给的长度去分配/去读"
   的唯一位置。`Format.v` 已有的 `no_allocation_exceeds_the_input` 是记录层的
   同型命题，描述符层还没有。
3. 现有 66,781 条向量是**为记录层造的**；它们对描述符路径的覆盖是偶然的。
   门禁第 25 项按结果类计数会诚实地显示这一点。

**本轮为什么先还债、而不是先做描述符**（把被放弃那条的代价写下来）：
证书这条路一旦成立，它同时解决三件事——突发检出、零填充、以及"未验证判定器
不该承重"这个**方法论**问题；而描述符只解决描述符。更重要的是，
`vectors_are_independent` 当时是一个**未验证的判定器**，其输出正在支撑
本项目最核心的抗损坏主张——这正是本 campaign 反复抓的那种形态，
只不过这次它长在我们自己的模型里。**代价是明确的**：描述符路径又推迟了一轮，
在此期间对它的敌意输入只有语料的偶然覆盖，没有全称命题。
