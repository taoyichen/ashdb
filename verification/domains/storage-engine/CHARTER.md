# storage-engine

Local storage engine: format primitives, segments, manifests, vlogs, and the commit protocol.

Tools: Rocq for the pure functions that are extracted and diffed against Rust. Alloy, TLA+, and Promela are the intended tools for the object graph and the crash interleavings; the models that exist today are the Rocq files under `models/rocq/`.

Owns `src/*.rs` (except the chronicle binary), `tests/**`, and `DESIGN.md`.

## 验证目标

| 对象 | 工具 | 为什么是这个工具 | 绑定形式目标 |
| --- | --- | --- | --- |
| varint 编解码、CRC/checksum、sha256 | Rocq | 纯函数、有代数性质（往返、前缀无歧义、增量性） | `extraction-oracle` |
| 段内键序、二分查找、range 迭代器 | Rocq | 纯数据结构算法，需归纳证明 | `extraction-oracle` |
| 格式解析（footer / 记录 / 描述符） | Rocq + Alloy | 解析全函数性 + 结构良构性 | `test-vector-corpus` |
| manifest → run → vlog 引用图、GC 引用集 | Alloy | 对象图可达性，小域穷尽最擅长 | `test-vector-corpus` |
| 八步 link-CAS 提交协议 | TLA+ | 并发 + 崩溃 + ABA，状态机语义 | `argued-correspondence` → 需升级 |
| 崩溃/断电下的持久性与恢复 | TLA+ | 崩溃点穷举 | `test-vector-corpus`（崩溃点注入） |
| 归并（size-tiered 部分归并）与并发 GC | Promela + TLA+ | 控制流与心跳时序 | `test-vector-corpus` |
| 抗数据损坏：位翻转、截断、错序、重放 | Rocq（检出能力定理）+ 语料 | 用户明示："除现实测试外还要理论测试和模型测试" | `extraction-oracle` |

## 起步顺序

1. 先建**绑定基础设施**，不要先建最漂亮的模型：挑 varint 或 checksum，
   走通 Rocq → OCaml 抽取 → 与 Rust 差分 → 故意改坏 Rust 看它变红。
   这条链打通之前，其余模型都只是纸面。
2. 打通后按上表推进，每个模型入 `LEDGER.md` 并声明绑定形式。

## Binding rule

每个模型进 `LEDGER.md` 时必须声明**绑定形式**，且绑定本身要有红观察。
`argued-correspondence` 只能临时用，必须附到期日——它就是前五轮反复
抓到的装饰性挂钩。
