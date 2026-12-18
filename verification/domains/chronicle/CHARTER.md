# chronicle

Content-addressed trees stored as ashdb values (`src/bin/chronicle/`, `tests/chronicle*.rs`).

Tools: Alloy for the object graph, Promela for the crash state machine.

## 验证目标

| 对象 | 工具 | 命题 |
| --- | --- | --- |
| 内容寻址不变量（键 = 内容哈希） | Alloy | 同哈希必同内容；stage 边写边哈希无 TOCTOU |
| 对象图：commit → tree → blob 可达性 | Alloy | 无悬挂引用；GC 后可达集不变 |
| restore 的符号链接围栏 | Alloy | 任何还原路径不逃出目标根 |
| stage / commit / restore 状态机 | Promela | 中途被杀后的状态合法性 |
| sha256 实现 | Rocq | 与 FIPS 向量一致（`extraction-oracle`） |

## 起步顺序

1. 从 Alloy 的对象图模型起步——它最便宜且最能立刻抓到真问题。
2. sha256 的 Rocq 绑定与 s1 的抽取链共用同一套基础设施，等 s1 打通后复用，
   不要各建一套。

## Binding rule

每个模型进 `LEDGER.md` 时必须声明**绑定形式**，且绑定本身要有红观察。
`argued-correspondence` 只能临时用，必须附到期日——它就是前五轮反复
抓到的装饰性挂钩。
