# 形式化验证工具链（声明式记录）

本文件是分布式设计 campaign 所用形式化工具的**唯一声明面**。
重建环境 = `brew bundle`（仓库根 Brewfile，含本 campaign 新增段）+
`distributed/scripts/install-formal-verification-toolchain.sh`（非 brew 管辖的 jar/tgz，
pin 版本 + sha256 校验）。任何工具变更必须同提交更新这三处。

## 工具清单与分工

| 工具 | 版本 | 安装渠道 | 分工（为什么是它） |
| --- | --- | --- | --- |
| TLC (tla2tools.jar) | 2.19（tlaplus 标签 **v1.7.4**，jar sha256 `936a2620…`。勿 pin v1.8.0——那是滚动 nightly，asset 天天重建，全新安装实测撞过 sha） | GitHub release，安装脚本 | 协议级模型检查主力：epoch 栅栏、迁移/故障切换、链式复制、根共识、租约/收割竞态。显式状态穷举，反例即执行轨迹 |
| Apalache | 0.61.0 | GitHub release，安装脚本 | TLC 的符号（SMT）互补，**已实跑**（M1a：有界深度 14 基线 NoError + M1-B 变异 ERROR(12) 带反例轨迹——双引擎红绿双向证据，台账有记录） |
| Spin (Promela) | 6.5.2 | brew `spin` | 会话/信道级模型：TCP 有序信道 + 连接断 = 会话崩溃、逐动词重试语义。信道原生建模是 Spin 强项 |
| Alloy Analyzer | 6.2.0 | brew `alloy-analyzer`（CLI：`alloy`） | 关系/结构不变量：manifest→run→vlog 引用可达性、租约 pin、两阶段 trash 的小域穷尽 |
| Rocq（原 Coq） | 9.2.0 | brew `rocq` | 定理证明：时钟偏差窗口算术（§6c/§4 的手工推导机械化）。纯不等式，Rocq 最顺手 |
| Isabelle | 2025-2 | brew cask `isabelle` | 备用定理证明器。当前无独占任务——避免为用而用的证据剧场（R3）；若出现更适合 Isar 风格的证明目标再启用 |
| Java (宿主) | GraalVM 22.0.1（系统已有） | 已存在，不管辖 | TLC/Apalache/Alloy 的运行时 |

**TLAPS（TLA+ 证明系统）刻意不装**：模型检查主力是 TLC；Apalache 作
符号侧复核（当前实跑范围 = M1a 有界深度 14 一模，扩展在台账待办——
不夸称"双引擎全覆盖"，审查 r2[33]），
定理证明由 Rocq 覆盖；TLAPS 会引入第三套证明栈而无独占能力，安装摩擦高。
若后续出现"必须在 TLA+ 语言内做归纳证明"的目标，再评估。

## 安装位置

- brew 管辖：`/opt/homebrew`（spin、rocq、alloy、isabelle）。
- jar/tgz：`$HOME/formal-verification-tools/`（tla2tools.jar、
  apalache-0.61.0/）。目录可整体删除后由安装脚本重建。
  **CommunityModules 已移除**（v1.4/审查 r3[23]：无模型引用它，且它捆绑的
  旧 tlc2 类会遮蔽 TLC 2.19 自身——本就被排除在 classpath 外；对滚动
  "latest" URL 钉 sha 是注定的未来假失败）。

## 运行入口（全部脚本化，见 distributed/scripts/）

- `install-formal-verification-toolchain.sh` — 重建全部非 brew 工具（幂等，校验 sha256）。
- `run-all-formal-models.sh` — 本 campaign 的门禁：跑全部模型断言绿 +
  跑全部变异夹具断言红（R3：没被观察到红过的模型视同不存在）。
  逐模型入口与预期结果登记在 `distributed/VERIFICATION-LEDGER.md`。

## 冒烟证据（首次安装时人工确认，此后由 run-all-formal-models.sh 承接）

- TLC：`java -cp tla2tools.jar tlc2.TLC -h` 打印 2.19 版本条幅 ✅（2026-08-16）
- Spin：`spin -V` → 6.5.2 ✅
- Rocq：`coqc --version` → 9.2 ✅
- Alloy：`alloy` 打印 CLI 用法 ✅（headless 执行用 `alloy exec`）
- Apalache / Isabelle：安装完成，冒烟结果见 VERIFICATION-LEDGER.md 工具行
