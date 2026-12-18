# architecture

Module boundaries and dependency direction. This domain owns no Rust sources. Its products live under `verification/domains/architecture/`.

Tool: Alloy, fed by a graph extracted from the crate.

## 验证目标

| 命题 | 说明 |
| --- | --- |
| 分层方向 | 依赖只能自上而下；chronicle 依赖 ashdb，反向为零 |
| 咽喉点唯一性 | 每条横切规则恰好一个实现位点（fsops 之于文件原语） |
| 零外部依赖 | `cargo tree` 只有 ashdb，形式化为依赖图约束 |
| 冻结边界 | 分布式层只消费引擎已发布语义，不反向修改 |
| 模块环 | 模块依赖图无环 |

## 起步顺序

1. 从 `cargo`/AST 抽出真实依赖图 → 生成 Alloy 事实。
   **绑定形式必须是 `test-vector-corpus`（生成的事实来自真实代码）**，
   手写事实的模型是自说自话。
2. 变红演示：故意加一条反向依赖，Alloy 必须报 counterexample。

## Binding rule

每个模型进 `LEDGER.md` 时必须声明**绑定形式**，且绑定本身要有红观察。
`argued-correspondence` 只能临时用，必须附到期日——它就是前五轮反复
抓到的装饰性挂钩。
