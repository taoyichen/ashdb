# 验证台账（R3：绿必须带来源，红必须被观察）

唯一运行入口：`distributed/scripts/run-all-formal-models.sh`（基础配置）与
`distributed/scripts/run-large-configurations.sh`（大参数，可再生）。
本台账登记每个模型的：覆盖不变量（编号见 ARCHITECTURE.md §16）、基线绿
证据、反空洞探针、变异夹具、以及**诚实覆盖边界**。

> 判据纪律：红观察一律取检查器自身的退出码 + 自身的违例横幅
> （TLC exit 12 + "Invariant X is violated"；Spin 的 pan 恒 exit 0，
> 判据 = 其自身 `errors: N` 横幅 + 完整搜索标志；Alloy 命令名拼错
> exit 0 且无输出——以 receipt.json 点名命令 + solution 文件双判据堵
> fail-open；Rocq 红要求 lia 失败签名，防语法破坏冒充证明失败）。
> 变异注入后先验证命中（marker 消失 + 变异文本出现）再跑。
> 采数纪律：TLC 统计只取终态无逗号行（进度行的千分位逗号会让
> `[0-9]+` 正则咬住尾部数字——2026-08-16 亲历）。
> [8]：每模型的不变量清单在 harness 内钉死，与 .cfg 逐行 diff，
> 静默丢失 INVARIANT 行即 FAIL。

## 工具冒烟与版本锚（2026-08-16/17）

| 工具 | 版本 | 来源锚 | 冒烟证据 |
| --- | --- | --- | --- |
| TLC | 2.19 | tlaplus 标签 **v1.7.4**（jar sha256 936a2620…；v1.8.0 是滚动 nightly 不可 pin——全新安装实测发现） | 全套模型真实跑通；install 脚本全新目录端到端实测通过 |
| Apalache | 0.61.0 | tgz sha256 68fb56dd…（已 pin） | 见"双引擎"节：绿红双向实测 |
| Spin | 6.5.2 | brew | M4 全套 |
| Rocq | 9.2.0 | brew | M6 全套 |
| Alloy | 6.2.0 | brew（headless `alloy exec`） | M5 全套 |
| Isabelle | 2025-2 | brew cask | 备用（TOOLING.md），冒烟 `isabelle version` exit 0 |

## M1a RootDocumentConsensusSingleSlotSynod（TLA+/TLC + Apalache 双引擎）

- 覆盖：I8（槽形式）。基线绿：17,153 distinct states，depth 25
  （3 acceptors / 2 documents / MaxBallot 3）。
- 探针（红）：决定可达；争用决定；值采纳（新 ballot 完成旧轮）。
- 变异（红，均 AtMostOneDecidedValue）：M1-A volatile-promise、
  M1-B ignore-prior-accepts、M1-C skip-promise-check、M1-D volatile-accept
  ——**acceptor 两个 fsync 各自承重**；v1.3 起 proposer 计数器 fsync
  同纪律（§8.2，时间戳选项已删——审查 [7]）。
- **双引擎（Apalache 0.61.0，2026-08-16 深夜实测）**：类型标注后
  `typecheck` OK；`check --cinit --inv=AtMostOneDecidedValue --length=14`
  基线 **NoError**（有界深度 14，符号检查）；M1-B 变异同参数
  **ERROR (12)** 带反例轨迹（violation1.tla/.json 生成）——符号引擎的
  红绿双向都被观察过。
- 覆盖边界：单槽；多槽 CAS 纪律在 M1b；活性不在模型内。

## M1b RootDocumentCompareAndSwapChain（TLA+/TLC）

- 覆盖：I8（链形式）。基线绿：105 distinct states（2 proposers / 4 slots）。
- 探针（红）：争用满链；陈旧提案者落后位。
- 变异（红）：M1b-A propose-anywhere → NoSlotHoles；
  M1b-B rewrite-decided → DecisionPermanence。
- 覆盖边界：每槽共识抽象为 first-wins oracle（合同由 M1a 证）。

## M2 EpochFencedOwnership v3（TLA+/TLC；spec v1.3 令牌闭环）

- 覆盖：I1/I2（节点局部守卫）、I3（serving 形态 + 节点身份域可恢复性）、
  I4'（新鲜令牌安装者的 finalize 一致性）、I9（含**僵尸控制器副作用**：
  任意被取代计划的 install 投递）。
- **收敛史（2026-08-17 凌晨，七个基线反例 → 七条 v1.3 协议规则，
  全部先改规范再改模型；轨迹细节见 the review log 批次 B 节）**。
- 基线绿（**v1.3b 期模型**，非当前——当前 v1.6b 见"全量绿证据"节的
  110,151,913/深度 33）：**29,600,707 distinct states，完整搜索**
  （3 nodes / 2 attempts / MaxEpoch 3 / MaxInstallTokens 5，对称折叠）。
  历史刻度留档：v1.3 阶段 84,947,200/深度 29；v1.3b 草稿期曾测得
  12,897,764——**那是 enable 路径被矛盾赋值静默锁死的残废态空间**
  （harness 教训节详记），修复后为本行数字。
- 探针（红）：满生命周期（含 enabled 成员）；跨 epoch 存活；replan；
  擦盘后复活；僵尸击中现任成员（令牌失配态可达）。
- 变异（八个在役，全部红）：M2-A drop-fence-gate、M2-B accept-past-fence、
  M2-C union-merge（对冻结清单）、M2-E wipe-guard-off、
  **M2-F ack-below-all（all-ack 规则自身——fence-any-one 定理前提）、
  M2-G zombie-guard-off、M2-H enable-ignores-token、
  M2-I husk-authority（令牌三处强制逐一承重）**。
- round 2 增补（v1.3b）：M2-J zombie-enable-token-off（重投 enable 必须
  死在令牌匹配上，审查 r2[25]）；SanityProbeStuckHuskUnreached
  （finalize 去全知守卫后开放的卡死壳 Active 态族确实可达，审查
  r2[15]）；bootstrap = 计划 0（初始成员经见证令牌 1 进入，审查 r2[13]）。
- **M2-D finalize-early 退役（2026-08-17，R3：不能红的变异 = 死检查）**：
  令牌闭环下 finalize 清单检查降级为活性层——变异后
  **116,549,587 distinct states 深度 29 完整搜索零违例（v1.3 期模型）**（未安装成员
  结构性无法 enable，不构成观测面）。该伤害类由 M2-H 承接。这是
  "协议升级钝化旧变异"的第三例（前两例见 M3 节）；注入还教了一课：
  变异替换落在多行表达式的一行上产生解析错（exit 150）而非语义红，
  替换文本必须补全表达式——两类教训都进"harness 教训"节。
- 覆盖边界：写为不透明标识（版本语义在 M3）；重配置的原子步内交错由
  本模型覆盖、数据语义由 M3；retirement 的目录回收动作不在模型
  （**retiredTokens 在模型里从不清空**——这不是"清理门的保守近似"，
  而是"回收动作缺席"：模型无法表达退役目录被回收后数据消失的状态，
  故凡涉及回收的性质在 M2 中**根本未被检验**，包括 r4[0] 的清理门
  回归。v1.5 更正措辞，审查 r4[22]：旧文把"没建模"说成"保守近似"，
  读者会以为该面已被覆盖）；
  **退役权威恢复路径与 last_enabled_epoch 代际门（v1.3b §7.1 规则 2）
  已入规范、尚未入模型**——round 3 债务，列于待办；权威令牌线上比对
  （read_install_token 序列）在模型中为原子 ChooseAuthority 的抽象；
  时间不出现（M6/M7）。

## M3 ReplicatedPublishDurability v2（TLA+/TLC；spec v1.2 两阶段可见性）

- 覆盖：I3（含 **AckedImpliesPrimaryVisible**——ack 合同 = primary 处
  list 可见）、I4 当前形态（AtMostOneContentPerVersion 含 pending）与
  **历史形态（NoObservableRollback，读者观测史变量）**、I5。
- 基线绿：**94,352 distinct states**（3 nodes / 2 attempts / 3 versions /
  3 epochs，K ∈ {1,2,3} 成员组，完整搜索）。
- 探针（红）：滚动 commit 中间态（follower 可见而 primary 仍 pending）；
  ack 前被观测（两阶段的合法态，晋升规则存在的理由）；晋升存活
  （未 ack 的发布跨重配置 stands）；absent 后世界前进。
- 变异（六个，全部红）：M3-A scan-above-target（v4 审查 bug 形式化）、
  M3-B union-merge 两阶段形态（保留复用成员的 pending——**经典
  visible-并集病已被两阶段可见性钝化**：可见 ⇒ 全员 prepared ⇒ 必被
  晋升，原变异实测惰性化，2026-08-17；残余病灶在 pending 槽）、
  M3-C 首个 commit 即 ack（**primary-last 使"primary commit 后 ack"
  恒等于全员，原变异实测惰性化**；真病 = 提前于 primary 可见的 ack）、
  M3-D adjudicate-live-epoch、M3-E drop-promotion（观测过的版本蒸发）、
  M3-F commit-before-prepare-all（需 K=3 才可表达——成员组域因此扩到 3）。
- 覆盖边界：重配置原子步（交错 = M2）；retirement 窗口的陈旧快照读
  （§6.5 残余）不建模；引擎内 CAS 序列化冻结不重模。

## M4 MediumSessionPublishRetry（Spin/Promela）

- 覆盖：publish 会话语义（幂等重试至确定、未知禁删、确定冲突后删段合法）。
- 基线绿：54 states，LTL NoDanglingReference + **完整搜索断言**
  （截断搜索也打 errors: 0——审查 [24]，判据补 State-vector 横幅 +
  无截断标志）。红报告带违例种类（assertion vs claim——审查 [31]）。
- 探针（红）：applied-后-ack-丢-重试-成功；竞争者夺槽确定冲突。
- 变异（红）：M4-A timeout-as-failure（v1 审查 critical 形式化）、
  M4-B non-idempotent-node（客户端结论断言同触发）。
- 覆盖边界：仅 publish 动词；create/append/seal 会话死亡语义 =
  引擎 StagingLost 路径；帧级编解码由树内测试向量管辖。

## M5 ReferenceReachability（Alloy 6）

- 覆盖：I7 结构面 + 重查连续性档；两态归纳，scope 6 穷尽。
- 基线绿：两档 check 无反例（receipt+solution 双判据）。
- 探针（SAT）：发布引用 trashed 竞态窗口；restore 自愈；无保护 purge。
- 变异（四向断言）：M5-A drop-reap-recheck → 连续性红 + 丢失档仍绿；
  M5-B drop-purge-recheck → 丢失红 + 连续性仍绿。
- 覆盖边界：时序在 M6/M7；版本文件三重护栏在引擎 §6。

## M6 ClockWindowArithmetic（Rocq 9.2）

- 覆盖：§4/§6c 时钟预算算术机械化（三定理），文件内非空见证
  （premises_are_satisfiable）+ 两个紧致性见证（预算无松弛）。
- **域界定（审查 [19] 后）**：三定理全部单时钟域成立；分布式下写者
  发布等待已改为 server_now 锚定轮询（spec §9.1），使实际系统落回
  单域前提——引理适用性由该协议规则交付，模型文件头已注明。
- 基线绿：coqc exit 0。变异红：M6-A 前跳预算放宽 →
  "Cannot find witness"（判据锁定 lia 签名，语法破坏不冒充——审查 [21]）。

## M7 LeaseContinuityAcrossEpochHandover v2（TLA+/TLC）

v2 = round 2/3 修订。**锚点措辞（v1.5，审查 r4[12]）**：模型里的
`epochInstallTick` 是"新主开始服务（enable）的时刻"，与 spec §9.2
自 v1.3b 起的 enable 锚一致；变量名沿用 install 只是历史，注释已注明，
不要按名字读成 install 锚。租约直删对齐引擎 §6b（r1[43]）；**进程重启动作**——
单调锚重置 + 内核缓冲 mtime 丢失建模（重启把 mtime 归零），重锚定
条件加 restart 锚（§9.2 restart 条款的模型对应，审查 r2[16]），变异
M7-C 去 restart 锚必须红；重锚定主锚语义随 spec 对齐 enable
（审查 r2[6]）。

- 覆盖：I6（连续性档，重锚定承重）；I7 见 M5（**本模型的
  ReferencedFileNeverReaped 基线绿是构造性的**——基线中无动作触碰
  被引用文件，其"M7-A 下仍绿"不构成两档独立的非空证据；非空的两档
  配对证据归 M5。诚实重标注，审查 [18]）。
- 与引擎 §6b 对齐（审查 [43]）：租约收割 = 过 grace **直接 unlink**
  （两阶段只属引用集文件）；pinned 文件保持两阶段。
- 重建窗口 grace/2 的出处 = §9.3 换主确认义务（v1.2 补，审查 [20]）。
- 基线绿：见 harness 全量绿。探针（红）：abandon 全收割；换主活续；
  换主前心跳。变异：M7-A drop-reanchor → 连续性红（丢失档不变量若
  先红则 harness FAIL——形式上仍断言）；M7-B ignore-reference-set →
  丢失档红。
- 覆盖边界：幸存者晋升场景；restore 不在本模型；域内跳变预算在 M6。

## 大参数配置的可行性纪律（2026-08-20，实测 + 同行审查）

**不可行的大跑不是证据，是资源泄漏。** 旧
`EpochFencedOwnership_large.cfg` 一次抬高三个维度（节点 3→4、
epoch 3→4、令牌 5→6），而 M2 携带四个历史集合
（planHistoryRecords / enableAttemptHistory / servedPairs / retiredTokens），
每个都是 (节点 × epoch) 上的记录集：指数 9→16，单变量 128×，四个叠乘。
实测 **155 亿 distinct states、队列仍余 63.8 亿且在增长、深度才 23、
TLC 元数据 1.6 TB、345 万态/分 ⇒ 百天量级**。

现行纪律：

1. **穷尽证明只在基础配置**；更大配置**一次只动一个维度**。
2. 大跑一律**显式有界**：`-dfid`（真机制，见教训节）+ 墙钟预算
   （默认 1800s）+ 空闲磁盘下限（默认 100 GiB）+ 跑完即删元数据；
   超预算报 **INCOMPLETE**（既非 PASS 也非 FAIL）并打印跑到哪。
3. **大配置发现的 bug 必须降维成定向夹具**：本次的 replan 折叠 bug
   经实测 **3 节点 / 4 epoch 即可复现**（190 万态 ≈ 1 分钟），固化为
   夹具 **M2-M**，跑在单维 epoch 扫描 cfg 上。

## 大参数长跑（可再生入口 = run-large-configurations.sh，审查 [33]）

### 大参数首次抓到真协议洞（2026-08-17，v1.6 期）

**M2 大配置（4 节点 / MaxEpoch 4 / MaxInstallTokens 6）在 520 万态、
深度 13 处红 `AckedWritesRecoverable`，而同一模型的基础配置
（3 节点 / 3 epoch，**v1.5 期模型**）在 6,356 万态、深度 31 的完整搜索下
全绿。**
根因是 v1.5/v1.6 的 replan 折叠限定写错了一个条件：折叠时排除了
"在新计划 next_members 内"的节点，于是**后续一次 replan 把该节点从
计划里剔掉时，它从未被折叠过**——持有唯一副本的节点同时掉出
members、retired、计划成员三个集合，I3(a) 字节层被击穿。
反例需要"成员先进计划、再被下一次 replan 剔除"。**首次触发它的配置是
4 节点 / 4 epoch，但那不是最小可达尺寸**：后续实测 **3 节点 / 4 epoch
即可复现**（190 万态 ≈ 1 分钟，见上文"可行性纪律"§3），并据此固化夹具
M2-M。（旧句写"至少 4 节点…才可达"，被我自己的后续实测证伪；
2026-08-20 同侪复审指出：v1.6 那次"更正"只在新章节另写了一处，**原位点
一字未改**，同一文件相隔 14 行自相矛盾——R2 要求全位点修复，这次照做。）修正：折叠**只排除当前 Active 成员**；落进新计划的退役行由
finalize 的同一 CAS 删除——**"多折叠"无害（义务会被删），"少折叠"丢
数据，不对称必须偏向多折叠**。
教训：基础配置的完整搜索**不能**替代大参数；参数上界本身是覆盖面的
一部分，必须与不变量同级登记。

### 历史记录

2026-08-16（提交 07f0f71 的 cfg；对应 v1.1 时代模型）：

| 模型 | 参数 | distinct states | 深度 | 结果 |
| --- | --- | --- | --- | --- |
| M2（**v1.1 期模型**；该 cfg 已于 2026-08-20 退役，见可行性纪律） | 4 节点 / MaxEpoch 4 | 34,199,500 | 30 | 全绿 |
| M3（v1 模型） | 3×3×4×4 | 161,958 | 13 | 全绿 |
| M7 | Grace 8 / Clock 26 | 9,867,425 | 70 | 全绿 |

**v1.3/v2 模型的大参数复跑待做**（cfg 已同步新常量与不变量清单；
跑完由本节替换登记）。

## 全量绿证据（每次全量跑更新；哈希 = 运行时工作树对应的最近提交）

- 2026-08-16（提交 537bd43 前后工作树）：54/54（v1.1 模型集；
  分项：M2 10 + M1a 8 + M1b 5 + M3 9 + M4 5 + M5 9 + M6 2 + M7 6
  ——**本行更正了此前的错误分项**：旧文漏 M7 六项并多计一个不存在的
  "汇总断言"，审查 [22]）。
- 2026-08-17 凌晨（提交 d64a6aa）：56/56——**事后判定为带门禁洞的
  无效绿**（round 2 [0]：该次 harness 已丢失 M7 整节，56 = 无 M7 的
  分项和 3+14+8+5+11+5+9+2（清单钉死 3 + M2 14 + M1a 8 + M1b 5 +
  M3 11 + M4 5 + M5 9 + M6 2）；当时的台账行用"重叠修正"一词掩盖了
  算术缺口——该词永久禁用，算术必须逐项可加）。保留本行作历史见证。
- 2026-08-17 上午（v1.3b，提交 fa26528）：76/76——**分项含一个凭空
  计入的 M1-E**（该夹具从未接线，审查 r3[0]），故该行的"31 变异"实为
  30 真夹具 + 1 幻影；保留作历史见证。
- 2026-08-17 中（v1.4 模型集，提交 e71aa07）：82/82（33 变异 + 23 探针 +
  9 基线 + 5 不变量钉死 + 3 属性钉死 + 8 模型钉死 + 1 结构门禁）。
- 2026-08-17 晚（**v1.5 模型集**，提交哈希 = 本行所在提交）：**90/90**，
  三类清单钉死全部对上（**变异 36 / 探针 24 / 基线 9**，另 5 不变量钉死
  - 3 属性钉死 + 8 模型钉死 + 1 结构门禁 + 1 门禁自检 + 3 清单核对 = 90）。
  基线终态数（**每个数字必须带模型版本限定词**；本规则的既有位点已按 R2
  全枚举扫过一遍——`git grep -nE '[0-9,]+ 万态|distinct states|深度 [0-9]+'
  -- distributed/*.md`，2026-08-20 复审后——旧文只写 "M2 v5"，
  而模型早已演进到 v1.6b；另一会话实测发现该数字过期 73%，
  2026-08-20 更正）：
  M2 **v1.5 期** 63,563,539（深度 31）；
  **M2 v1.6b（当前）= 110,151,913，深度 33**——v1.6b 的 replan 折叠修复
  （"只排除当前 Active 成员"）把更多节点纳入折叠，可达空间涨 73%，
  **该项门禁耗时升到约 11 分钟，全量套件的时间预算同步变化**；
  M2 v1.4 阶段 69,686,885 / **M3 v3（2026-08-20 前）94,352；M3 v4（当前，
  4b/4c 拆分后）= 1,338,034** / M7 v2 56,642,357 /
  M1a 17,153 / M1b 105 / M4 54 states / M5 scope-6 穷尽 / M6 coqc 全定理。
  大参数（v1.4 树）：M2 与 M7 大跑 PASS；M3 大跑待重跑（上次崩于
  "运行中编辑脚本"，2,100 万态时文件偏移）。
- 2026-08-20（HEAD `daeb181`，并行 campaign 开跑前的地基确认）：**94/94**，
  0 条 FAIL，三条 check-inventory 全 PASS（变异 35 / 探针 24 / 基线 12），
  `ledger check registry matches the run (93 checks)`，退出码 0。
  跑参 = **改造前**的写死值（TLC 条幅实测 16 workers / 21845MB 堆），
  墙钟 **25 分 06 秒**（08:19:02 → 08:44:08），经 heavy-slot broker 占 1 号槽。
  运行期间其他 domain 有提交落地，但 `git log daeb181..HEAD -- distributed/`
  为空，故本行的哈希对本域成立。
- 2026-08-20（提交 `44e11f8`，**配额生效后的复跑**）：**94/94**，0 条 FAIL，
  三条 check-inventory 全 PASS，`ledger check registry matches the run
  (93 checks)`，退出码 0，日志首行
  `NOTE  TLC resource quota: 4 worker(s), 24g heap; quota self-test summary:
  19/19 cases as expected`。跑参由 broker 授予并**实测生效**
  （运行中 `ps` 看到的 java 进程带 `-workers 4 -Xmx24g`，TLC 条幅同样报 4）。
  墙钟 **48 分 48 秒**（08:49:08 → 09:37:56），经 broker 占槽。
  **对比同一套检查在 16 workers 下是 25 分 06 秒——1.94×**。
  这个倍数是配额的**代价**，登记在此正是为了下一个会话不把它误读成模型涨了。
  检查数与上一行完全相同：配额自检不计入检查数（硬前置）。
- 2026-08-20（同日稍后）：上面这一跑用的是 `tlc-resource-quota.sh` 的
  **lint 修复前**内容。仓库根 `scripts/check.sh` 的 shellcheck 目标当天早些
  时候由手写清单改成**从存在的目录派生**，因此首次覆盖到 `distributed/scripts/`，
  报出 9 条（本文件 SC2148 error / SC2004 / 两条 SC2034，四个 source 点的
  SC1091，自检里一条 SC2034）。修法：加 `# shellcheck shell=bash` 指令
  （**不是** shebang——这个文件被 source，shebang 是谎言）；算术上下文去掉
  `${}`；**删掉两个从未被读的输出变量**（the engineering notes 原则 3：最简实现满足
  当前需求，不做投机抽象——删除比压制更对）；新增 `tlc_request_quota`
  setter，让调用方不再直接写全局变量（自检那条 SC2034 因此自然消失，
  也不必压制）；四个 source 点各加一条带理由的 SC1091 说明。
  **该批改动的证据**：`shellcheck -e SC2016 <派生目标集>` 退出码 0；
  自检 19/19（覆盖被改动的堆解析算术与 setter）；`bash scripts/check.sh`
  全绿退出码 0。全量套件在 lint 修复后的复跑另行记录。
- 2026-08-20（提交 `21627d5`，**lint 修复后的第三跑**）：**94/94**，0 条 FAIL，
  三条 check-inventory 全 PASS，registry 93 checks，日志首行 NOTE 报
  4 workers / 24g、自检 19/19。墙钟 **47 分 44 秒**（09:42:52 → 10:30:36）。
  这一跑补齐了上一行欠的证据：全量套件在 lint 修复后的内容上确实是绿的。
  **但这一跑同时暴露了一个更重的问题——见下节「跑到一半被别人改掉」。**
- 2026-08-20（提交 `2ee9a4d`，**`--exclusive` 12 workers；同时是债务 1 与
  指纹守卫的验收跑**）：**94/94**，0 条 FAIL，三条 check-inventory 全 PASS，
  registry 93 checks，**GATE_EXIT=0**（取自门禁自身的退出码，不接管道），
  首行 NOTE 报 `12 worker(s), 24g heap`、自检 19/19，独占期间实测 java 带
  `-workers 12 -Xmx24g`。墙钟 **27 分 36 秒**（10:39:17 → 11:06:53）。
  未触发 `EVIDENCE VOID`（本跑期间无人动本域文件）。

  **配额的真实代价（监管者要的那个数，三点实测）**：

  | 跑参 | 墙钟 | 相对 16 workers 基线 |
  | --- | --- | --- |
  | 16 workers（配额之前写死的） | 25m06s | 1.00× |
  | 4 workers（常设配额，1 槽） | 48m48s | **1.94×** |
  | 12 workers（`--exclusive`，3 槽） | 27m36s | **1.10×** |

  结论：**独占几乎把配额的代价还清了**（1.94× → 1.10×），而"限制是否生效"的
  断言依旧成立——因为独占给的仍是一个**显式数字**，不是让 TLC 自己挑。
  剩下的 10% 是 16→12 个 worker 的真实差，不是管制开销。
  **建议：大跑默认独占，多会话竞争时才回落到 1 槽。**

  **本跑同时是债务 1 的验收**：29 个夹具**全部在各自钉死的那条不变量上变红**
  （不变量一旦钉死，红在别处就是 FAIL；0 FAIL 即证）。这是第**三个**不同的
  worker 数（16 / 4 / 12），比之前那张三样本表更强——**钉死本身**成了持续
  检验，而不是我一次性观察的结论。
  M3-D 四次分别是 `AckedImpliesPrimaryVisible` 一次、`AckedPublishesFullyPresent`
  三次，都落在它那个二元集内，二元集的必要性因此再次被证实。

## 债务 3 兑现：4b→4c 的顺序规则进入 M3（2026-08-20）

诊断见上一节。处置：M3 升到 **v4**，把原来一步到底的 `GroupReconfigures`
拆成规范里的四步，**只打开 4b/4c 的先后，不打开并发**
（重配置在飞期间 publish 侧动作全部关掉，并发仍是 M2 的覆盖）：

```text
ControllerBeginsReconfiguration   4  定权威 / 新成员 / 新主
AuthorityPromotesPendingVersions  4b 权威晋升自己全部 pending
ControllerFreezesAuthorityManifest 4c 晋升之后才允许冻结清单
MembersInstallFromFrozenManifest  5  成员按冻结清单 install，epoch 前进
```

新增独立状态 `reconfiguration`（含 `promoted` / `frozen` / `manifest`），
**这才让"先冻后晋"第一次可表达**。空闲时它取唯一的规范值
`InactiveReconfiguration`，所以不重配置时不额外产生状态。

**基线**：绿，**1,338,034 个不同状态**（v3 是 94,352；14 倍，11 秒，代价可接受）。

**新夹具 M3-I**（`MUTATION:M3-I freeze-before-promotion`）：删掉冻结动作里的
`reconfiguration.promoted` 守卫。红：`NoObservableRollback`，8 个轨迹状态，
退出码 12。**反例形状正是规范描述的那个损害**（逐条读回，非推测）：

```text
State 6: ControllerBeginsReconfiguration
State 7: ControllerFreezesAuthorityManifest   <- 中间没有 AuthorityPromotes...
State 8: MembersInstallFromFrozenManifest
终态: readerObservations = {[attempt |-> t1, version |-> 1]}
      memberVisibleVersions[s1] = <<NoAttempt, NoAttempt, NoAttempt>>
```

即：读者已经看见的版本，在成员按**晋升前**的清单 install 之后消失了。

**两个我自己在实施期犯下、并被自己的判据当场抓住的错**（照实登记）：

1. **把顺序规则写进 `TypeInvariant`**（`frozen => promoted`）。于是 M3-I
   在**三个状态**内红在 `TypeInvariant` 上——**被变异的守卫被它自己的
   复述抓住**，任何损害都还没发生。这种夹具只证明"注入成功了"，
   不证明"这条规则为什么存在"。**已删除该子句**，红这才落到损害上。
   讽刺的是，我在写下那条子句的同一段注释里就写了"不要这么做"。
2. **晋升动作无条件清空权威的 pending**。这让 M3-E（drop-promotion）
   从"没有晋升"变成"pending 被销毁"——一个**更响但不同**的故障，
   会让该夹具冒领它已经不再覆盖的规则。证据：改之前 M3-E 红在
   `PrimaryHoldsEveryLivePending`，改之后回到它被钉死的
   `NoObservableRollback`。**修法**：pending 槽只因为"它变成 visible 了"
   而被清空，绝不独立清空。

**钉死的不变量全部经受住了重构**：全量跑里 8 个 M3 夹具逐一红在各自钉死的
那条上（M3-D 落在它那个二元集内）。这正是 Task A 那批钉死的价值——
**重构一个模型而不知不觉换掉夹具的含义，现在会当场变红**。

**检查数 94 → 95**（变异夹具 35 → 36）。这是**有意的覆盖增加**，
`EXPECTED_MUTANT_CHECKS` 常量与台账注册表都随之更新；那次 94/95 的红
正是注册表在履职——它逐项对账，多一条少一条都会红。

## 最严档 lint 清理（2026-08-20，用户全局指令）

**指令**：所有代码（Bash/Python/Markdown）用相应工具跑**最严档**检查。
规范面（配置 + 门禁接线）归监管者；本域修自己的文件。

**本域起点与终点**（每个数字都取自工具自身的退出码，不接管道）：

| 工具 | 设置 | 起点 | 自动修复后 | 终点 |
| --- | --- | --- | --- | --- |
| shellcheck | `severity=style` + 11 项 optional 全开 | 486 | 24 | **0**（exit 0） |
| shfmt | `-i 4 -ci` | 8/9 文件需重排 | — | **0 diff** |
| ruff | `select = ["ALL"]` | 98 | 33 | **0**（exit 0） |
| ruff format | — | — | — | **已格式化** |
| mypy | `strict` + 8 项额外 | 14 | 14 | **0**（exit 0） |
| markdownlint | `default: true` | 363 | 17 | **0**（本域文件） |

**压制总数（该批 lint 收尾时的数字，2026-08-20）**：
`shellcheck disable` **2** ／ `noqa` **4** ／ `type: ignore` **0**。
**这六条已于 2026-08-21 全部删除，一份论证都没写**；处置与证据见下文
「抑制清零」。下面四条理由每一条当时都成立，而**成立的理由不等于
删不掉**——留着它们的是代码的摆法，不是规则的错。

- SC2016 ×1：被压制的是一条**正则**，其 `$` 是行尾锚点、反引号是字面围栏字符，
  改成双引号会改变它匹配什么。
- SC1091 ×1：`classifier.sh` 在 lint 时**不存在**——它是自检在运行时从 runner
  里抽出来写进 mktemp 目录的。**已验证承重**：删掉这条压制，shellcheck 立刻红。
- `noqa: RUF001` ×4：两处是**集合并运算符**（ARCHITECTURE.md 字面用它作 map
  写操作符，实测两处命中；换成 ASCII 会让门禁不再匹配它要管的语法），
  两处是**台账自己的标题**（生成器必须逐字节复现，实测该括号在台账里是
  `ef bc 88`；换成 ASCII 会让生成器改写标题，即制造它本该消灭的漂移）。

**监管者的 `.shellcheckrc` 让我净减 4 条压制**：`external-sources=true` +
`source-path=SCRIPTDIR` 之后，我今早加的四条 `disable=SC1091` 全部多余，
已删除并复验 shellcheck 仍为 0。**更严的配置换来更少的压制**。

### 抑制清零（2026-08-21，用户明示零容忍政策）

政策：**不允许任何 suppression / ignore / 跳过检查**。确实删不掉的，代价是
`suppressions/<域>/` 下一份 ≥1 万汉字、十轮十视角对抗审查的论证——这个价钱
**故意定得高于改代码**，所以伸手去够它本身就是"再回去试一次删除"的信号。
执法 = `verification/scripts/assert-suppressions-are-justified.sh`
（`run-all-domain-gates.sh` 第 10 项，政策上线即红的预告窗口）。

本域六条**全部删除，一份论证都没写**：

| 原压制 | 位点 | 删法 | 顺带买到的 |
| --- | --- | --- | --- |
| `SC2016` ×1 | `assert-ledger-inventory-matches-run.sh` | 读侧整个改成**一个 awk 程序**，装在带引号的 heredoc 里（与 `torture-swarm.sh` 那三条 SC2016 同一形状）。heredoc 里没有 shell 引号，行尾锚点与围栏反引号也就无从被读成"不会展开的展开" | 标记改用 `index()` 作**字面**匹配，不再插进 awk 的范围正则——将来某个标记里出现元字符不会静默失配；块内混进的注释行现在算条目并使门禁红（fail-closed），旧的 `^<!--` 过滤会吞掉它。三个进程变一个 |
| `SC1091` ×1 | `selftest-large-run-verdict.sh` | 判据函数搬进**自己的文件** `classify-bounded-run.sh`，runner 与自检 source **同一个文件**。没有运行时抽取，也就没有"lint 时不存在的文件" | 删掉 `sed` 逐字抽取、抽取守卫、以及守卫自己那条缺陷的成因（守卫最初锚在被测判据的措辞上）。"跑的是出厂字节"从**重建出来的**变成**结构上如此** |
| `noqa: RUF001` ×2 | `assert-map-entry-field-closure.py` | 集合并运算符写成正则转义 `\u222a`，字形在整个文件里（含注释）一次都不出现 | 规则的**理由**没了：RUF001 防的是"本想打 ASCII 却打成同形字"，而转义打不错 |
| `noqa: RUF001` ×2 | `update-ledger-registry.py` | 台账标题里的全角标点写成 `\uff08` `\uff0c` `\uff1b` `\uff09`，并提为具名常量 `GENERATED_SECTION_HEADING` | 同上；且那个标题终于有了名字，不再是埋在表达式里的字面量 |

**证据。判据一律取被测对象自身的退出码，不接管道**（`cmd > log 2>&1; echo $?`）：

- **阳性对照先行**：在镜像目录（连 `.shellcheckrc` 与 `.ruff.toml` 一起复制）
  里把六条指令全部删掉——`shellcheck` **退出码 1**，报出 SC2016、SC1091 各一；
  `ruff` **退出码 1**，报出 **6 处** RUF001（两个并集符号 + 四个全角标点）。
  **先证明量具看得见这六条**，再谈清零；否则"清零"可能只是量具睡着了。
- `assert-map-entry-field-closure.py`：改前改后对真 `ARCHITECTURE.md` 的输出
  **逐字节相同**、退出码 0。**反极**：往规范里塞一处用真字形写的
  `phantom_field` 并集赋值，门禁**退出码 1** 并点名 `phantom_field`——
  转义确实还够得着那个字符，不是"不再匹配所以不再报"。
- `update-ledger-registry.py`：HEAD 版与新版在**两个分支**（标记在 → 替换；
  标记不在 → 引导）上产出**逐字节相同**的文件（`cmp` 退出码 0）。常量与本文件里
  那条「检查清单」标题**逐字节相等**（断言过，不是看过；行号不写进来，行号
  正是最先漂移的东西）。
- `assert-ledger-inventory-matches-run.sh`：HEAD 版与新版对同一份合成全量日志
  （由本文件自己的 94 条注册表条目生成）输出与退出码**逐字节相同**；抽掉一条
  条目 → 两版同样红（退出码 1，同一条 diff）。`--update` 往回跑一次是
  **逐字节 no-op**，再跑 check 仍 `PASS ... (94 checks)`。
- `classify-bounded-run.sh`：`selftest-large-run-verdict.sh` **端到端真跑 TLC**，
  **8/8、退出码 0**。**两个红观察**：把判据换回今天之前那条 →
  `clean bounded search (exit 0) -> failed, expected pass`、退出码 1（正是本节
  上文记录的那条红，说明新接线承重）；把被 source 的文件删掉 →
  `FAIL  could not load classify-bounded-run.sh`、退出码 1（fail-closed，
  不是"函数没定义于是每格都过"）。
- `run-large-configurations.sh`：搬走的函数与原文**逐字节相同**（`cmp`）；
  `bash -n` 通过；`--print-input-manifest` 退出码 0 且新文件在清单第 1 行，
  所以私有快照会带上它——快照缺件的形态是"跑到一半找不到文件"，这条先验掉。
- 域内计数归零：`count-lint-suppressions.py --sites` 在工作树文件表
  （含未跟踪文件）上对 `distributed/` 前缀**零行**。

**lint 抓到一个真的规范缺陷（不是风格）**：MD056 报
`ARCHITECTURE.md:561` 表格列数不符——**3 列的动词表里那一行有 4 个单元格**，
于是渲染时**最后一格被丢掉**，而被丢掉的正是 `retire` 的**节点侧效果**
（「过 grace 后整目录回收」）。也就是说，动词表里 `retire` 这一行的效果
**一直没有被渲染出来**。已把第三格（关于守卫的沿革说明）并入守卫格，
恢复 3 列，效果格重新可见。

**为什么这条值得单独记**：round 4 的 minor 处置里就有「畸形表行改正文」，
说明这个缺陷**类**当时已被发现——但只按实例修了一处，**没有机械化**，
于是同类的另一处活到今天。R2 要的正是「先泛化再修复」，而 markdownlint
就是那个当时没有建立的检测器。

**生成物一致性**：给围栏加语言标签会与生成器冲突——`update-ledger-registry.py`
写的是无标签围栏。已让生成器改写 ```` ```text ````，并**实测重跑一次 `--update`
是逐字节 no-op**，证明生成器与文件一致，没有制造新漂移。

**重排之后必须重验，已验**：四个自检（配额 19/19、大跑判据 8/8、结构门禁、
台账注册表）输出与 lint 之前的基线**逐字节相同**；全量门禁
**95/95、GATE_EXIT=0**（15:35:59 → 16:03，`--exclusive`），未触发
`EVIDENCE VOID`。格式化是会悄悄改行为的改动，所以判据是「输出与基线相同」
而不是「还能跑」。

## typos 与八项新检查（2026-08-20，用户第二条全局指令）

本域 **7 处 typos，全部真修，零压制、零配置豁免申请**：

| 位点 | 报告 | 真相 | 处置 |
| --- | --- | --- | --- |
| `run-all-formal-models.sh` ×3 | Alloy 扩展名的那三个字母 → also | 它是 **Alloy 模型文件扩展名**，出现在一个以扩展名命名的局部变量**内部** | 变量改名 `alloy_model_file`（按**工具**命名，不按扩展名），连同 3 处文档注释 |
| `assert-ledger-inventory-matches-run.sh` | critical 的复数形式 → 单数 | 把该词当复数名词用，是本 campaign 的行话 | 改写为「critical findings」——英文更好，且少一条发现 |
| `the review log` | promote 的截断词干 | 散文里直接写了一个 **grep 词干** | 改成它所代表的那两个完整词 |
| `VERIFICATION-LEDGER.md` | 同上词干 | **一条被执行过的命令的字面记录**及其结果 | **不改记录**：重跑一条不含词干的等价命令，确认同为 0，记录那一条 |

**最后一行是本条的重点**，也是监管者 `restat` 事故的同一形状：
拼写检查器分不清「标识符里的缩写」「刻意的正则词干」和「错字」。
台账那格引的是**跑过的命令**（R3 出处），照建议改会把记录改成一条没跑过的命令。
处置是**先跑再改**：`grep -ciE 'pending|promote|promoted|promotes|promoting|promotion'`
实测同样 = 0，两种写法结论一致，然后才替换。

**为什么不申请 `extend-words`**：把 `als` 作为**词**放行，会让它在全仓库任何
地方都不再被检查——为省一次改名而削弱所有人的检查器。改名是更小的代价。
（`extend-identifiers` 对那三处无效，因为该缩写位于一个更长标识符的**内部**
——这正是监管者在自己那个例子上量出来的区别。）

**八项新检查在本域的结果**：`editorconfig-checker` **0**（全仓库 exit 0）；
本域无 YAML；其余（gitleaks / cargo-deny / `git apply --check` / lychee /
rustdoc）不落在本域路径上。

**改完复验**：`alloy_model_file` 改名动的是 Alloy 运行器，而它只有全量门禁
才会执行——**全量跑 95/95、GATE_EXIT=0**（18:50:25 → 19:18，`--exclusive`），
其中 **M5 的 11 项 Alloy 检查全绿**，改名因此是被真正执行过的路径证明的，
不是靠读代码确认的。压制计数不变：**2 / 4 / 0**。

## 债务 4 设计（尚未实施，2026-08-20 读模型得出）

**规则**（§7.1 规则 2，源自审查 r2[2] critical）：从卡死配置恢复时，replan
的权威资格扩展到**新鲜令牌的退役成员**（先 fence 再当权威）；并由
**代际排序硬门**约束——退役权威候选必须满足
`last_enabled_epoch ≤ row.retired_after_epoch`。理由：退役副本只覆盖到它
退役那一代的 ack；若其后某代曾**记过 enable 意图**（= 可能有 ack），
选它当权威就是回滚已 ack 的写。

**M2 现状（读回，非推测）**：

- 字段大多已在：`retiredTokens`、`lastEnabledEpoch`、`lastConfirmedEpoch`、
  `enableIntents`、`enableConfirmations` 都有。
- **但 `retiredTokens` 的元素是 `[node, token]` 两元组，没有
  `retiredAfterEpoch`**——而代际门要比的正是这个数。
- `ControllerChoosesAuthority` 硬性要求 `node \in shardMapEntry.members`，
  所以**退役成员在 M2 里永远当不了权威**，规则 2 的恢复路径完全不存在。

**注意不要与另一件事混淆**（第 509-514 行已有注释）：此前有人试过让退役副本
参与**耐久计数**（wipe guard）并被基线反例推翻——那是对的，且与本债务无关。
本债务要的是**权威资格 + 代际门**，不是让退役副本计入 f < K。

**实施方案**：

1. `retiredTokens` 元素加 `retiredAfterEpoch`，两个产生点各自取值：
   replan 折叠取 `nextEpoch - 1`（该计划从未 Active）；
   finalize 除名取 `shardMapEntry.epoch`（它最后服务的那个 Active epoch）。
   ——与 §7.1「`retired_after_epoch` = 该行副本覆盖到的最后一个 Active
   epoch」的两类取值定义逐字对应。
2. `ControllerChoosesAuthority` 增加**退役档 disjunct**：已 fence、
   令牌与 `retiredTokens` 行新鲜匹配、且 `lastEnabledEpoch ≤ row.retiredAfterEpoch`。
3. 夹具：删掉代际门那一条合取 → 必须红（选了陈旧退役权威 = 回滚已 ack 写，
   预期落在 `AckedWritesRecoverable`）。
4. **必须配反空洞探针**：规范 v1.6 自己声明「典型空壳场景下自动恢复路径
   **按构造不可达**」（r5[4]）。所以这条路径很可能压根走不到，
   **那样的话夹具是结构性惰性的**（台账「三类惰性」的第二类）。
   可达的那一支是**废弃计划**：replan 折叠进来的行 `retiredAfterEpoch =
   nextEpoch - 1`，而该计划从未记过 enable 意图，故 `lastEnabledEpoch`
   仍停在更早的 epoch ≤ 它——规范 §7.1 正好点名这一类
   「那正是 §7.2 步 R 明确要求"可被恢复规则选回"的一类」。
   **探针必须先证明退役档真的被走到**，再谈夹具。

## 债务 2 结清：大跑三配置，各有判据（2026-08-20）

修好判据后的第一趟（`--exclusive`，12:16:53 起，`-workers 1 -Xmx24g -dfid 25`
实测在跑参上生效）：

| 配置 | 结果 | 依据 |
| --- | --- | --- |
| EpochFencedOwnership | **INCOMPLETE** | 1800 秒预算耗尽，达 35,172,951 个不同状态（上一趟被杀时是 34,792,067，两次一致） |
| LeaseContinuityAcrossEpochHandover | **PASS** | `depth-bounded run (dfid <= 25, no violation)` |
| ReplicatedPublishDurability | **无结果** | 跑到 157,230,568 states generated / 8,723,166 distinct 时整个后台任务被杀 |

**这是本脚本历史上第一次打印出 PASS**——判据修复在真实套件上端到端生效，
不只是自检里生效。

**第三个配置随后单独补跑（15:03 完成，M3 **v4** 模型上）**：

| 配置 | 结果 | 依据 |
| --- | --- | --- |
| ReplicatedPublishDurability | **INCOMPLETE** | 1800 秒预算耗尽，达 **27,784,329** 个不同状态，该空间内无违反 |

于是三个配置在修好的入口上**各自都有判据**，债务 2 结清。两个 INCOMPLETE
不是失败而是**诚实的有界结果**：`-dfid` 强制单 worker，30 分钟就走这么远。
`LARGE_EXIT=1`——INCOMPLETE 按设计不算通过。

**单配置形态验证有效**：这一趟 **14:33:42 → 15:03:42 = 整 30 分 00 秒**，
`gtimeout` 精确在 1800 秒切断，临时目录由 trap 正常清理（前两趟被杀时都没清）。
连续两次整趟被杀之后，单独跑第三个配置**一次就跑完了**。

**附带证据**：M3 v4 重构后的模型在大参数下走了 2,778 万个状态没有反例。
这不是证明（有界），但重构没有把模型炸掉、也没在更大参数上冒出反例。

**Task B 已被杀两次**（11:08 那趟约 33 分钟，12:16 这趟约 60 分钟），
两次都倒在第三个配置上。监管者明确不是他停的。两次时长不同，所以不是固定
超时；但**连续两次整趟跑不完**这件事本身就是结论：
**不要再原样发起第三次**，而要换形态——把三个配置拆成三次**独立的短跑**，
每个最多 30 分钟，结果逐个落盘。这样一次被杀最多损失一个配置，而不是整趟。
（`gtimeout` 只管 TLC，管不到整个后台任务被外部终止。）

被杀留下的临时目录（112 KB，含未清 metadata）已手动删除——`-cleanup` 只在
正常退出生效，本会话第二次应验同一条。

**同批处置**（`run-large-configurations.sh`）：

- **单配置模式**：可选参数指定一个模块，只跑它。**过滤真的生效已证**
  （`LARGE_RUN_BUDGET_SECONDS=5`：不带参数跑出 3 个 `== <module>` 头，
  带参数跑出 **1** 个，未知模块被拒退出 1）——「任何声称限制了什么的参数
  必须配断言证明它生效」这条规约对新加的参数同样适用。
  过滤跑会打印 `PARTIAL SWEEP: ...`，**不可能被误读成完整一轮**；
  清单钉死仍然无条件检查三个配置都在。
- **输入指纹守卫**：开跑取全部 `.tla`/`.cfg` 与配额库的指纹，结束前复核，
  不一致即 `EVIDENCE VOID` 退出 1。**非空转已证**：改 cfg 一个字节
  `18a77c6…` → `1b89f32…`，revert 后复原。
  （**覆盖面已于同日改掉**：这张 glob 清单换成了对域根的默认全量枚举，
  见「门禁输入面：从三个 glob 改为默认全量」节。本条记的是当天的形态。）

## 债务 3 诊断：4b→4c 的顺序规则**在任何模型里都没有覆盖**（2026-08-20）

台账原来的措辞是「清单冻结时序（步 4b→4c）在模型中原子折叠」。读过两个模型
之后，真实形态比这句话更糟，而且是本 campaign 反复抓到的那种形态：
**一个覆盖声明指向了没有该概念的地方。**

**规则**（ARCHITECTURE.md §7.2 步 4b/4c，源自审查 r2[7] 并因此改过规范正文）：
权威必须**先**晋升自己全部 pending 版本，**再**冻结清单入计划记录。
冻结若早于晋升，每个携带 pending 的权威冻出来的清单都会漏掉即将晋升的版本，
install 出去的成员**集体缺文件**。

**两个模型各持一半，谁也表达不了这条顺序**：

| | 有 pending/晋升吗 | 有冻结清单/计划记录吗 |
| --- | --- | --- |
| M2 EpochFencedOwnership | **没有**（命中数 **0**，命令见表下） | 有（`planHistoryRecords.manifest`） |
| M3 ReplicatedPublishDurability | 有（§6.5 晋升规则显式建模） | **没有**（成员新状态是晋升视图的直接函数） |

M2 那格的证据命令放在表外，逐字保留。原因是机械的：GFM 与 markdownlint
都先按竖线切单元格、再认行内代码跨度，所以正则里的竖线会把一行
切成 7 列（表头 3 列）。实测 2026-08-20：这一行单独产生 14 个
markdownlint 发现（MD055 ×2 + MD056 ×2 + MD060 ×10）。把命令改写成不含竖线
的形式会改写证据本身，故选搬出表格而不选改写。

最初记录的命令（逐字，未记文件操作数）：

```text
grep -ciE 'pending|promote|promoted|promotes|promoting|promotion'
```

2026-08-20 再复核一次，这次把操作数写满（不带操作数的命令不可重现，
这是对原记录的补强，不是对它的改写）：

```text
grep -ciE 'pending|promote|promoted|promotes|promoting|promotion' \
    distributed/formal-models/tla-plus/EpochFencedOwnership.tla
```

输出 **0**（grep 退出码 1 = 无匹配），与最初记录一致。

- M2 里 `ControllerChoosesAuthority` 把「选权威 + 冻结清单」写成**一个动作**，
  `manifest |-> nodeAppliedWrites[node]`——而 M2 根本没有 pending，
  所以「晋升」这一步在 M2 里**不存在**，顺序无从谈起。
- M3 里 `GroupReconfigures` 把「晋升 + 分发给新成员」写成**一个动作**：
  `promotedView` 当场算出来，`memberVisibleVersions'` 直接令新成员等于它。
  **没有独立的"冻结清单"对象**，所以"先冻后晋"在 M3 里**不可表达**。
- 而 M3 头部第 30-31 行明写：「reconfiguration is one atomic step here;
  its interleavings are model M2's coverage」——**它把交错让给了一个没有
  pending 概念的模型**。

**因此顺序规则 r2[7] 的模型覆盖是零**，而现有夹具并不能替代它：
`M3-E drop-promotion` 把 `promotedView` 改成「只取 visible」，测的是
**晋升是否发生**，不是**晋升与冻结的先后**。两者可观察地不同：
「完全不晋升」下权威自己也丢掉该版本；「先冻后晋」下**权威留着、成员没有**
——恰恰是规范描述的那个损害。M3 现在分辨不出这两者。

**处置方向（本域决定，spec 已先行，无需改规范正文）**：把这条规则建进 **M3**
而不是 M2——晋升的那一半已经在 M3，且 M3 基线只有 94,352 态，M2 基线是
1.1 亿态，费用差三个数量级（可行性纪律）。做法：引入独立的
**冻结清单**状态，把 `GroupReconfigures` 拆成
「权威晋升」→「冻结清单」→「成员按冻结清单 install」三步，
并用一个 `reconfiguring` 相位关掉重配置期间的 publish 动作，
以免把 M2 才该承担的并发交错引进来（**只把 4b/4c 的先后打开，不打开别的**）。
新夹具反转顺序（允许权威仍持 pending 时冻结），必须红在
`AckedPublishesFullyPresent` 上。

**实施被 Task B 挡住**（不是等待，是纪律）：`run-large-configurations.sh`
正在跑，它在**每个配置开始时**才把对应 `.tla` 拷进临时目录，而
`ReplicatedPublishDurability` 是三个配置里的**最后一个**——现在改它，
就会让那一趟大跑验证一个改了一半的模型。
**顺带暴露一个缺口**：`run-all-formal-models.sh` 有输入指纹守卫，
`run-large-configurations.sh` **没有**。同一趟大跑里模型被换掉，它不会知道。
已列入待办。

## 大跑入口的第三个缺陷：PASS 分支根本到不了（2026-08-20）

债务 2 一开跑就撞上了它。`run-large-configurations.sh` 判 PASS 的条件是日志里
出现 `Model checking completed. No error has been found`——**那是广度优先 TLC
的横幅**。`-dfid` 的深度优先迭代加深**从不打印它**，所以自 `-dfid` 落地起，
**一次干净跑完的有界跑必然掉进兜底分支，被报成 FAIL**。

**实测证据**（本次跑，非推测）：`LeaseContinuityAcrossEpochHandover` 在
46 秒内跑到深度 25、3,247,525 个不同状态、退出码 0、零违反，
脚本却打印 `FAIL ... bounded run (exit 0)`。

**四种结局的判据是量出来的**（TLC 2.19，小模型，`-dfid 6`）：

| 结局 | 退出码 | `Model checking completed` | 末尾统计行 | `^Error:` |
| --- | --- | --- | --- | --- |
| 有界搜索干净跑完 | 0 | **无** | 有 | 无 |
| 撞到不变量违反 | 12 | 无 | 有 | 无 |
| TLC 拒绝该组合（>1 worker） | 255 | 无 | **无** | 有 |
| 墙钟预算耗尽（gtimeout） | 124/143 | 无 | 无 | 无 |

注意第三行：**退出码 0 单独不构成证据**——判据要求「退出 0 **且** 有末尾统计行
**且** 无 `^Error:`」三者同时成立。

**根因值得单独命名，因为今天这个脚本的两个缺陷是同一个源头**：
`-dfid` 改变的是 TLC 的**模式**，于是**一切从旧模式的输出里推导出来的判据都
必须重新推导**。引入 `-dfid` 的那次改动只重推了三条里的一条（加了
depth-first 横幅断言），漏掉了 worker 数（互斥，导致大跑根本起不来）和完成
横幅（导致大跑永远不能被判 PASS）。
**通用规约：换了工具的模式/子命令，就要把"我从它输出里读了什么"整张表重推
一遍，而不是只补被当场咬到的那一条。**

**处置**：判据抽成单一位点 `classify_bounded_run`，并新增
`scripts/selftest-large-run-verdict.sh`——它用**真 TLC** 把四种结局全部跑
出来。绿：8/8，退出码 0。**红：把判据换回今天之前那一条，`clean bounded
search (exit 0) -> failed, expected pass`，退出码 1。**

**自检自己也被这条规约咬了一次，当场修掉**：判据函数当时还定义在 runner
内部，自检用 `sed` 把它**逐字**抽出来跑（跑的是出厂字节，不是副本）；抽取守卫
最初写成 `grep -q 'states generated'`——那是**被测判据里的字符串**。于是把
判据换回旧版做红观察时，红来自"抽取失败"而不是"分类错误"，掩盖了真正要
看的那一条。改成断言**函数**被抽出来（`^classify_bounded_run() {` + `^}`），
红才落到对的地方。**给检查加检查时，别把检查的判据锚在被测对象的措辞上。**

**2026-08-21 起没有抽取了**：函数搬进 `scripts/classify-bounded-run.sh`，
runner 与自检 source 同一个文件，于是"跑的是出厂字节"不再需要被重建、
也不再需要守卫来证明重建成功。上面这段仍然留着，因为那条教训是关于**给
检查加检查**的，不是关于 `sed` 的。详见本文件「抑制清零」一节。

**被杀那次跑的两条数据仍然有效**（用修好的判据重新分类同一份日志）：

- `LeaseContinuityAcrossEpochHandover`：深度 25、3,247,525 个不同状态、
  46 秒、零违反 → **pass**。
- `EpochFencedOwnership`：1800 秒预算耗尽、34,792,067 个不同状态 →
  **incomplete**（1 worker 的 DFS 就是慢，属预期）。
- `ReplicatedPublishDurability`：该跑被外部中止，**无结果**。

因此债务 2 仍未结清：三个配置需要在**修好的判据**下完整跑一轮。
被中止的那次留下的临时目录（112 KB，含未清的 metadata）已手动删除——
`-cleanup` 只在正常退出生效，这条台账早有记录，本次再次应验。

## 跑到一半被别人改掉（2026-08-20，live-at-head 的新失效模式）

**事实**：第三次全量跑 09:42:52 启动；`verification/scripts/heavy-slot-broker.sh`
在 **09:51:55**（提交 `4ae8ab9`，另一个会话加 `--exclusive`）被重写。
bash **按字节偏移增量读取**正在执行的脚本，于是仍在运行的 broker 恢复读取时
落进了新文件的不同文本，把注释里的一个词当命令执行：

```text
heavy-slot-broker.sh: line 113: one: command not found
```

**判定依据不是推测**：改动前那份 broker 一共只有 112 行——`git show 6ff861e:...`
读回确认——所以"第 113 行"只可能来自变长以后的文件。

**后果分层**（重要，别把两层混为一谈）：

| 层 | 状态 |
| --- | --- |
| 门禁自身的判决 | **完好**。`run-all-formal-models.sh` 没被动过，它自己打印了 `94/94` 与 `all formal-model evidence checks passed` |
| **包装器的退出码** | **被别人的编辑器决定了**：broker 退出 **127**。任何以 broker 退出码为准的自动化都会把这一跑判成失败 |

而反方向同样可能：一个被改坏的包装器**退出 0 而门禁其实红了**。

**为什么"别在脚本运行时编辑它"这条老规矩不够**：本仓库已经因为它栽过一次
（M3 大跑"运行中编辑脚本，2,100 万态时文件偏移"）。但那次是**我改我自己的**。
live at head 下四个会话共用一棵工作树，**编辑者在另一个会话里**——
这条规则原理上无法自我执行。

**已做（检测，本域）**：门禁开跑时对它依赖的全部文件取指纹
（`scripts/*.sh`、`scripts/*.py`、全部模型与 cfg），出摘要前复核；
（**这三个 glob 同日被证明不是「全部」**——台账与 ARCHITECTURE.md 都在它们
之外，且都喂已报告的检查；覆盖面已改为默认全量，见「门禁输入面」节。
本条记的是当天的形态。）
不一致就 `EVIDENCE VOID` 硬退出。**不计入检查数**（清单与台账注册表在对账，
且这是关于"这次运行是否可信"的陈述，不是关于模型的证据）。
**非空转证据**：改一个 cfg 一个字节，指纹从 `2b23297…` 变成 `0b66e65…`，
revert 后回到 `2b23297…`。
它**检测不到**门禁文件自身被改坏的情形——那种跑当场就死。

**未做（预防，跨域）**：让长跑脚本从私有快照 re-exec，从根上消灭这类腐蚀。
这是关于**所有**长跑脚本的全局策略，已写进
`../verification/domains/distributed/a cross-domain proposal` 交监管者裁决，
不在本域单方面定。

**归宿**：本节 + 门禁里的指纹守卫 + 提案。

## 夹具「因为对的理由变红」（2026-08-20，债务 1 兑现）

**缺陷一：15/29 个 TLA+ 夹具的 must-appear 正则是装饰**。它们匹配的是
**注入前就存在**的文本——M2-A 往 `ControllerChoosesAuthority` 里注入，然后
断言 `ControllerChoosesAuthority` 出现；M7-A 断言 `ReanchorSatisfied`，
而它在未变异文件里出现 **5 次**。这类断言不可能失败。

为什么这不是小事：`prepare_mutant` 的两道检查**抓的是不同的失败**——
标记残留抓"替换没匹配上"，must-appear 抓"匹配上了但产出的文本是错的"。
第二种不是假想：台账里 M2-M 的 perl 分隔符事故正是这个形状。

**修法（机制，不是逐条约定）**：`prepare_mutant` 在施用替换**之前**断言
must-appear 正则**不**匹配未变异文件。它在每个夹具都必经的咽喉点上，
所以以后新加的夹具不可能带着装饰性见证进来。15 条同时改用
`\* mutated-<id>` 见证令牌（这正是较新的 M4/M5/M6 夹具早就在用的写法，
只有 TLA+ 那批一直没跟上）。

**红证据（用出厂字节，不是我重写的副本）**：`sed` 把 `prepare_mutant`
逐字抽出来跑——喂 M2-A **今天之前的**正则：退出码 1，
`must-appear regex matches the UNMUTATED file`；喂新令牌：退出码 0。

**缺陷二：15 个夹具的目标不变量是一个"安全清单"的或**（M2 三条、M3 七条）。
一个瞄准规则 X 的夹具可以被规则 Y 的红判为通过。现已逐夹具钉死到它**声称**
证明的那一条，依据是**三次全量跑**（16 workers 一次、4 workers 两次）的实测：
**29 个里 28 个每次报同一条**。

**M3-D 是唯一的例外，而且是实测出来的，不是我在打太极**：三次里
`AckedImpliesPrimaryVisible` 一次、`AckedPublishesFullyPresent` 两次。
该变异同时破坏两条，TLC 报先撞上的那条，而随机种子与 worker 数都会扰动
探索顺序。钉成某一次的答案会让门禁变 flaky；钉成整张安全清单就是原来的病。
**规约写进代码注释**：将来若红在这个二元集之外，那不是"放宽它让它安静"，
而是说明该夹具还破坏了第三条性质，claim 需要重新推导。

两个 `*_SAFETY` 变量已删除，防止有人再默默复用。检查标签一字未动，
所以清单与台账注册表不变。

**记账诚实说明**：上面的指纹守卫其实与本节的夹具改动**落在同一个提交
`8c37bd9`** 里，而那条提交信息只讲了夹具、没提守卫。信息与内容不符是我的
疏漏，在此登记而不是假装两件事分开提交过。

## TLC 资源配额（2026-08-20，四会话并行的前置条件）

**为什么**：`../the session contract` §5——四个验证会话 live at head
共用一台 16 核 / 128 GB 机器。本目录三个 TLC 入口此前把跑参写死成
「吃满全部核心」（其中 large runner 还要 48g 堆，比 broker 给一个槽的
全部预算还多）。四会话不加管制 = 64 workers 抢 16 核，而且**每个会话都会
把变慢误判成自己的模型涨了**——本域刚刚才因为一个真实的 73% 态数增长
改过一次时间预算，这种误判在这里不是假想。

**机制**（单一实现位点 = `scripts/tlc-resource-quota.sh`，三个入口 source 它）：

- `TLC_WORKER_COUNT` / `TLC_MAX_HEAP` 取自 `$ASHDB_TLC_WORKERS` /
  `$ASHDB_TLC_HEAP`（broker 导出）；未设置时保守默认 **4 workers / 24g**，
  **不回退为吃满全部核心**——一个会把机器占满的默认值，正是配额要防的事。
- `assert_tlc_honored_resource_quota`：从 **TLC 自己的启动条幅**读回实际
  worker 数与堆，worker 数要求**精确相等**，堆要求落在请求值的 70–100%
  （ParallelGC 下 JVM 报告的 max heap 少一个 survivor 空间：实测
  24g→21845MB、2g→1963MB，比例随规模变化，所以是带宽不是等式）。
  **取不到条幅 = UNVERIFIABLE = 红**：不可验证与已验证绝不共用退出码。
- `tlc_restrict_worker_count_to`：配额是**上限**，调用方只能下调不能上调。
- 接线（R2 全枚举）：改完之后，**写死为吃满全部核心的那个跑参拼法**在
  `DESIGN/README/CLAUDE/the earlier design notes`、`clippy.toml` 与
  `src/ scripts/ tests/ distributed/` 下逐字检索归零。
  **本条不拼出那个词**：它要登记进 `scripts/dead-vocabulary.txt`，
  而死词汇门禁扫描 `distributed/`——论证一个词已死的散文，不能自己是
  它的活体样本。（初稿就是这么写的，s4 施用登记时门禁当场变红，
  唯一的命中就是这句话本身。规约：**提议登记一个死词，先确认自己
  没有在提议里拼出它**——这与「勿回退 merge 策略」那条警告避开被禁
  短语是同一个手法。）受辖位点：`run-all-formal-models.sh`（**每次 TLC 调用都验，违反即中止整跑**
  ——违反意味着 TLC 不在授予的槽内，那么下面每一个耗时数字都是在量别的
  机器；中止还让操作者在第 1 次调用就知道，而不是 25 分钟以后）、
  `run-tla-plus-model-checker.sh`（由 `exec` 改为 `tee` + `PIPESTATUS`，
  保住 TLC 自己的退出码——12 = 安全违反，不是泛化错误）、
  `run-large-configurations.sh`。

**红证据**（全部亲眼观察，判据一律是被测对象自己的退出码）：

| 观察 | 手法 | 结果 |
| --- | --- | --- |
| 断言本身 | `scripts/selftest-tlc-resource-quota.sh`，19/19 | 含差分：同一份输出请求 2 绿、请求 3 红；单 worker 跑请求 1 绿、请求 2 红。恒返回 0 的实现过不了差分，恒返回 1 的过不了正对照 |
| fail-closed 输入 | 无条幅 / 文件不存在 / `auto` / 不可解析堆 | 四例全部 rejected |
| 入口接线（ad-hoc runner） | 把 `-workers "$TLC_WORKER_COUNT"` 变异成 `-workers 2`、配额请求 1 | 退出码 1，打印 `requested 1 worker(s), TLC reports 2 -- the limit did not take effect` |
| 门禁硬前置 | 把 run-all 里的自检调用换成 `/usr/bin/false` | 退出码 1，**0 条 PASS**——在任何模型跑之前就中止 |
| 门禁逐调用断言 | 把 run-all 的 java 行变异成 `-workers 2 -dfid 3`、配额请求 4 | 退出码 1，在 `run 1 (EpochFencedOwnership)` 中止，只印出前 4 条非 TLC 检查 |

自检**不计入 94 项检查数**，而是作为硬前置跑：检查清单与台账注册表在
双向对账，多印一条 `PASS` 就是漂移；且环境前置不是关于模型的证据。
它的输出重定向进文件而不是日志，同理。

**它在第一次运行时当场抓到的两个真缺陷**（都不是读代码读出来的）：

1. **条幅正则只认复数 `workers`**，而 TLC 单 worker 时打印 `1 worker`。
   后果：所有单 worker 跑会被判成「无条幅 = 不可验证」= 假红。
   被自检的差分用例抓住。**又一次拼写集**。
2. **`run-large-configurations.sh` 在 HEAD 上根本跑不完任何一次大跑**。
   `-dfid` 与多 worker 互斥——TLC 自己报
   `Depth-First Iterative Deepening mode does not support multiple workers`
   （tlaplus issue 548），而该脚本请求的是「全部核心」。
   **更坏的是它已有的「`-dfid` 生效」断言抓不到这一条**：TLC 先打印
   depth-first 条幅、**再**校验参数组合并拒绝，所以那条断言照样绿，
   失败只以泛化的 `FAIL ... bounded run (exit 1)` 出现。
   处置：`tlc_restrict_worker_count_to 1`，并把「TLC 拒绝多 worker DFS」
   钉成自检里的一条**工具事实**——将来 TLC 放宽了这条会红，届时可以
   有意识地重新评估，而不是让这个限制变成无人知道来历的民俗。
   **该脚本的三次大跑因此都需要按修好的入口重跑**（并入待办）。

## harness 自身的教训

- Alloy 子壳计数器碰撞 → 陈旧 receipt 假绿假红（mktemp 修，2026-08-16）。
- TLC 进度行逗号数字骗 grep（终态行纪律，2026-08-16）。
- 变异替换落在多行表达式的一行上会造成解析错而非语义红
  （M2-D exit 150——替换文本必须补全表达式，2026-08-17）。
- **清单类门禁的自指时序**（2026-08-20，覆盖面扩大后才暴露）：台账对账
  门禁读的是**它自己所在这次运行**的日志，排在它后面的检查必然缺失。
  59 项时代它恰好也没收录那三条类别核对，问题被掩盖；覆盖面扩到全部
  检查后立刻显形。修法：门禁排到最后，唯一读不到的只剩它自己那一行，
  并在 `inventory_from_log` 里显式排除 + 写明原因。
  **通用规约：任何以"本次运行的产物"为输入的检查，必须声明它在序列中
  的位置，以及它结构上看不见什么。**
- **未跟踪文件门禁看不见已跟踪文件**（2026-08-20，同侪复审 D）：
  `scripts/check.sh` 的未跟踪文件门禁只管**未跟踪**；一旦误提交
  （本次是 `git add -A` 收进一个 `.pyc`），文件就变成已跟踪，该门禁
  再也看不见。已加 `.gitignore` 条目，但**这条盲区本身值得记住**：
  "禁止某类文件进入仓库"需要的是**已跟踪文件的白名单/模式检查**，
  不是未跟踪扫描。列为待办。
- **`-depth` 在 BFS 模式下被 TLC 静默忽略**（2026-08-20 实测：`-depth 3`
  下仍达深度 13、态数一字不差）——我为解决磁盘爆炸刚加的"有界跑"护栏
  因此**是装饰性的**，由另一会话审查指出。真机制两个：`-dfid N`
  （实测 165 → 7 态）与 cfg 内 `CONSTRAINT`（实测 105 → 27 态）。
  large runner 改用 `-dfid` **并断言日志出现 "Running depth-first
  search"**——标志没生效即 FAIL。**通用规约：任何声称"限制了什么"的
  参数，都必须配一条断言证明它真的生效。**
- **TLC 元数据必须放进带 trap 清理的临时目录**（2026-08-20）：harness
  这样做，但我大量 ad-hoc 跑把 `-metadir` 指进 scratchpad 且被杀后从不
  清理，累计 **1.6 TB**；给脚本加了预算与清理之后，手工跑又留下
  **26 GB** 孤儿（`-cleanup` 只在正常退出生效）——两次都由另一会话
  审查发现。**防护只覆盖脚本路径、不覆盖手工跑**：手工 TLC 一律
  `mktemp -d` + `trap`，或直接走脚本入口；长跑先看 `df`。
- **perl `s{}{}` 的替换文本含孤立 `}` 会破坏分隔符**（2026-08-20，M2-M
  注入失败）：改用 `s#…#…#`。注入失败本会被 `prepare_mutant` 的标记
  残留检查网住，但手工跑绕过了它，白跑十分钟——**手工跑也应走 harness
  的注入路径**。
- **读工具输出的断言，必须先问「工具在失败路径上也会打印这一行吗」**
  （2026-08-20，配额自检实测）：TLC 的 worker/堆条幅在**参数校验之前**
  打印，所以「条幅说 N workers」证明的是**TLC 收到了什么**，不是
  「TLC 干了活」。同一份日志既能证明配额生效，又完全不能证明模型跑过。
  两件事必须由两个判据分别管（配额看条幅，跑没跑看完成横幅 + 退出码）。
- **工具输出的措辞会随取值变形**（2026-08-20）：TLC 在 1 worker 时打印
  单数 `1 worker`，其余打印复数。只认复数的正则会把所有单 worker 跑判成
  「没有条幅」。**这是本仓库第 N 次被拼写集咬**；抓到它的不是代码审阅，
  是自检里那条「用错误的值必须变红」的差分用例——**给检查加检查时，
  先问「它空转的时候什么会红」**这条规约再次兑现。
- **脚本化编辑必须读回验证**（2026-08-20）：我把一段台账编辑与后台
  启动写在同一条命令里，python 因元组语法静默失败，我却据其"成功"
  宣称"已入台账"——直到同行审查让我重读文件才发现两段教训根本没落地。
  规约：**编辑后 grep 读回制品**，不以脚本退出码为准；宣称"已记录"前
  先出示文件里的那一行。
- **协议升级会钝化旧变异**（M3-B/M3-C 在两阶段可见性下实测惰性化）：
  每次协议演进后，变异集必须按新协议的承重点重新瞄准——"变异还红吗"
  是和"基线还绿吗"同级的回归问题。
- **矛盾赋值 = 动作静默不可行**（2026-08-17，v1.3b 修复期亲历）：
  通杀式 re.sub 给 UNCHANGED 元组补变量时，漏豁免了一个**同时赋值
  该变量**的动作（ControllerEnablesMember）——`x' = 新值 ∧ x' = x`
  只在新值恰等旧值时可满足，于是 epoch ≥ 2 的 enable 静默永不可行。
  TLC **不报任何错**（这不是"未完全指定"，是可满足性收缩），基线
  照样"绿"；抓住它的是 FullLifecycle 反空洞探针的意外变绿 +
  变异状态数与基线分毫不差（12,897,764 == 12,897,764）。三条规约：
  ①探针变绿与变异变绿同级于不变量变红，必须查因；②变异跑的状态数
  应与基线**不同**，相同即注入无效的强信号（考虑进 harness 判据）；
  ③批量补 UNCHANGED 后 grep 每个赋值动作核对无重复。
- **"既赋值又冻结"复发第二次 → 升级为门禁**（2026-08-17）：修 r3[2]
  时的通杀正则把历史变量塞进 finalize 自己的 UNCHANGED，等于把刚拆掉
  的全知守卫换个形式装回去（探针照常绿）。同机制第二次出现即按 R2
  升级：新增 `scripts/assert-no-contradictory-assignments.py`，全 TLA+
  模块扫描"某动作既赋值 x' 又在 UNCHANGED 里冻结 x"，作为跑任何模型
  **之前**的结构门禁。规约（"跑完查探针是否意外变绿"）保留，但不再是
  唯一防线。
- **态数相等检测的真实作用域（v1.5 诚实化，审查 r4[10]）**：TLC 在
  首个违例处停机、不打印终态行，故该检测在**真红**上永远不触发；它
  唯一能触发的场合是"变异跑到完整搜索"——而那种场合 `assert_tlc_red`
  已因 exit 0 先行失败。因此它不是独立探测器，而是**失败时的诊断标注**
  （把"为什么没红"直接指向"注入可能惰性"），价值在诊断速度不在覆盖。
  下面这条"首次立功"应按此理解：
- **态数相等检测首次立功**（2026-08-17）：上线当轮即抓出 M3-G 惰性
  （变异态数与基线分毫不差 94,352）——原因是模型里同一节点不可能
  同时持有同号的 visible 与 pending，占用检查分支结构性不可达。按 R3
  退役该夹具并登记 round-4 债务（需在模型中引入跨代 pending 保留）。
- **变异共享定义 = 惰性变异（第三类惰性，2026-08-17）**：M5-C 原本削弱
  `protectedFiles`，而该函数同时被**收割守卫**与**不变量**引用——两边
  等量削弱，检查器看不出差别，变异必然惰性。修法是把"真相"（不变量
  引用）与"实现 consult 的视图"（守卫引用）拆成两个函数
  （`protectedFiles` / `collectorProtectedView`），只变异后者。
  **通用规约：夹具必须打在"实现的判断"上，不能打在"性质的定义"上**，
  否则只是在改题面。三类惰性至此齐备：①协议升级钝化（M3-B/C、M2-D）
  ②结构不可达（M3-G）③共享定义等量削弱（M5-C）。
- **诊断标签不得污染清单计数**（2026-08-17）：态数相等诊断的标签以
  "mutant " 开头，于是被计入"变异夹具数"，使清单钉死自己算错
  （37 vs 36）。规约：只有真夹具的标签可用类别前缀，诊断另起前缀。
- **不要在 harness 运行期间编辑 harness**（2026-08-17 亲历）：bash 按
  字节偏移增量读取脚本文件，运行中改写会让该次执行读到错位的字节。
  规约：跑批期间只读不写；要改就先停跑。（该次 v11 结果已作废重跑。）
- **区段替换吞节**（round 2 [0] critical，2026-08-17）：按"节 A 头 …
  节 B 头"文本范围替换 harness 时吞掉了夹在中间的 M7 整节，且台账用
  含混术语（"重叠修正"）掩盖了对不上的算术。双修：模型清单钉死
  （每节打点 + 汇总逐名核对）+ 台账算术必须逐项可加（解释不了 = FAIL）。
- M2-D 退役记录补活性面（审查 r2[27]）：该检查的活性价值（省一轮
  必然失败的 enable + replan）不由任何模型验证（无公平性），归入
  活性待办。
- **注入判据的真实强度（v1.5 诚实化，审查 r4[19]/r4[26]）**：
  `prepare_mutant` 的两条判据里，"变异文本出现"对约三分之一的夹具
  由**原始文件**即可满足（正则只是动作名或常见片段），那些夹具实际
  只靠"标记消失"把关；而标记消失可被任何删除该行的替换满足，包括落
  错行产生解析错的那种（M2-D 亲历）。同理，多数红断言接受一个较宽的
  不变量析取，而不是钉死"必须是哪一条"。两者都记为已知强度上限；
  收紧方向（逐夹具唯一化 must-appear 正则、逐夹具钉死目标不变量）
  列为 round-5 债务。
- 待办：harness 自检门禁（对 harness 注入坏判据断言其能红）。

## 门禁输入面：从三个 glob 改为默认全量（2026-08-20）

**缺陷**：两个入口的输入指纹都是一张手写的**包含清单**，而清单上方的注释
写着 `Every file this run's verdict depends on`。这句绝对量词同时在两处为假，
而且两处漏掉的文件都喂**已报告的检查**：

| 未覆盖的输入 | 谁读它 | 它的判定是不是本次跑的一行 |
| --- | --- | --- |
| `distributed/VERIFICATION-LEDGER.md` | `assert-ledger-inventory-matches-run.sh` 第 22 行 | 是（注册表对账 PASS/FAIL） |
| `distributed/ARCHITECTURE.md` | `assert-map-entry-field-closure.py`，由门禁第 447 行调用 | 是（字段封闭 PASS/FAIL） |

**旧命令逐字复核**（不是转述，就是旧 `gate_input_fingerprint` 的三个 glob）：

```bash
shasum distributed/scripts/*.sh distributed/scripts/*.py distributed/formal-models/*/* \
  | grep -cE 'VERIFICATION-LEDGER.md|ARCHITECTURE.md'
```

输出 **0**。也就是说：台账的检查注册表和架构规范可以在一趟 48 分钟的跑进行
到第 9 分钟时被改写，而守卫照旧报告指纹干净。

**R2 兄弟位点全枚举**：本域带指纹守卫的入口共 **2** 个
（`run-all-formal-models.sh`、`run-large-configurations.sh`），两个是同一
形状——glob 清单加一句绝对量词的注释。**同批修完**，不留一个等下一轮。

**机制**：`scripts/gate-input-manifest.sh`（单一实现位点，两个入口 source
它）。覆盖面**默认全量**，由 git 枚举域根：

```bash
git ls-files --cached --others --exclude-standard -- <域根>
```

`--cached` 与 `--others` 两半都承重：只取 `--cached` 会漏掉磁盘上已存在但
尚未提交的新模型文件（下一个未覆盖输入正是这样到来的），而裸 `find` 会捞进
`__pycache__` 之类被忽略的产物，让指纹取决于这次 python 有没有 import 过谁。

为什么不是「把漏掉的两个文件补进 glob」：包含清单是 R5 禁止的拼写集——
只能被补，不能被补完，而且**每一个未来的输入都从清单外开始它的一生**。
默认全量把这件事倒过来：漏掉一个输入在结构上不可能，只有写下一条带理由的
**排除**才会失去覆盖，而排除看得见、可 diff、可逐条质问。

**红观察（四条，判据取被测函数自身的退出码，不接管道）**：

| 场景 | 期望 | 实测 |
| --- | --- | --- |
| **阳性对照**：真域根 + 台账见证 | 绿 | `rc=0` |
| 域根不在 git 工作树内 | 枚举不出 → 红 | `rc=10`，`EVIDENCE VOID: … is not inside a git working tree` |
| 域根枚举不到任何文件 | 空清单 → 红 | `rc=10`，`the input manifest is empty` |
| 覆盖面被收窄回 `scripts/` | 见证缺失 → 红 | `rc=11`，`does not cover distributed/VERIFICATION-LEDGER.md` |

阳性对照必须在场：三条红若是因为那个函数恒红而红，它们什么都没证明。

**闭包实测**：`--print-input-manifest` 的路径集与
`git ls-files --cached --others --exclude-standard -- distributed`
做 `diff`，退出码 **0**，共 **38** 条（37 个已跟踪 + 1 个当时还未跟踪的新
库文件——**未跟踪文件确实在内**，这正是要的性质）。

**扰动实测（证明指纹真的承重）**：往 `VERIFICATION-LEDGER.md` 追加一个
字节，manifest 摘要 `13d8a3af…` → `84ffd328…`；从备份还原后回到
`13d8a3af…`，`cmp` 证明文件逐字节复原。备份放在仓库外的 scratch 目录，
**没有用 `git checkout --`**——那条在 the engineering notes 里登记为破坏性工具。

**两个入口产出逐字节相同的 manifest**（`cmp -s` 通过）。这是「单一实现
位点」的现场证据，不是声称。

**同批修掉的第二个 fail-open**：注册表对账此前整个包在
`if [[ -n "${FORMAL_MODELS_RUN_LOG:-}" ]]` 里——**变量没设就静默不跑**，
而汇总照旧打印「所有检查通过」。翻译过来：忘记一个环境变量，就等于删掉了
「发现某个检查消失了」的那个检查。现改为**开跑即前置条件**（实测
`env -u FORMAL_MODELS_RUN_LOG ./distributed/scripts/run-all-formal-models.sh`
一秒内 `rc=1` 并打印 `EVIDENCE VOID`），消费点保留一条「文件不可读」的硬
退出。放在开头而不是只放在末尾，还顺带免掉了「跑满 48 分钟才告诉你变量
忘了设」。

**同批加的第三条**：门禁此前**完全忽略 argv**，写错的旗标会静默跑一趟
回答另一个问题的全量。现在不认识的参数 `rc=2`。实测：
`--print-input-manifset` → `rc=2` + usage。

**检查数不变**：`report_pass`/`report_fail` 调用点在 HEAD 与本次工作树上
都是 **39**，所以检查清单注册表不受本次改动影响，不需要 `--update`。

**如实登记的三个缺口（没有钩子的地方就写没有钩子）**：

1. **端到端红观察没做过**：「跑到一半改文件 → 门禁 void」这条本身没被
   观察过，代价是一次 48 分钟的跑。现有的是**组件级**的四条红。按 R3，
   端到端那条在被看到红之前视同不存在。
2. **仓库外的输入够不着**：TLC jar、java、spin、alloy、coqc 全在
   `~/formal-verification-tools`，manifest 原理上覆盖不到。换一个 TLC
   版本不会让任何东西变红。处置写进提案 G7（判决记录里带工具身份）。
3. **默认全量的代价是真的**：门禁在跑时，域内**任何**编辑都会作废这一跑，
   包括门禁根本不读的散文。这是「输入动了」在**门禁读活工作树**这个前提下
   的诚实读法。取消代价而不是忍受它的办法是私有快照（提案 G9）；两条是
   同一条，应当一起裁决。

**对 round 6 前置基线的影响（必须记，否则下一个会话会拿着过期锚点开工）**：
上一轮把 round 6 锚在两个子树哈希上——`distributed/scripts = bd4456a…`、
`distributed/formal-models = e67a0de…`。本次改动落在 `scripts/`（两个入口
改写 + 一个新库文件），**`bd4456a…` 这个锚点从此过期**；`formal-models`
一个字节没动，那个锚点仍然成立。round 6 发起时必须**重新派生**脚本子树的
锚点，不得复用上一轮的数值。

**已于 2026-08-21 重新派生**（抑制清零那批也落在 `scripts/`，所以又推了一次）：
`distributed/scripts = 428d11d2…`，`formal-models = e67a0de…`（仍未动）。
重跑 95/95、退出码 0、25 分 59 秒，数值全部写进 `the review log` §1，
旧锚点在该文件里已无残留（用**七字符**模式复查过——先前用八字符查过一遍并
报「已清干净」，而文中写的是 `49c2e84…` 七位加省略号，那次检索根本看不见它。
「断言 X 不存在之前先证明检索能看见 X」这条坑规约当场又验了一次）。

## 门禁跑在自己的私有快照里，判决落进可判定的收据（2026-08-20/21）

监管者裁决 G1+G9 合并（私有快照）、G4（判定落记录）、G5（两段记录 + 封闭
四态）、G7（已声明工具记身份）。本节是实现与证据。

### 机制

| 件 | 位点 | 一句话 |
| --- | --- | --- |
| 输入清单 + 私有快照 | `scripts/gate-input-manifest.sh` | 默认全量枚举域根 → 逐条拷进快照 → 入口 re-exec 进快照 |
| 收据 | `scripts/gate-evidence-record.sh` | 开跑前 `STARTED`，结束时 `FINISHED`；共同字段由**读回** `STARTED` 得来，不重算 |
| 原子发布 | `scripts/publish-record.py` | 整文件写 → fsync → rename → fsync 目录；字段集封闭，缺项拒发 |
| 读者 | `scripts/assert-gate-evidence-is-current.sh` | 六种结局各自退出码 |
| 工具身份 | `scripts/declared-tools.txt` | 每个**已声明**工具记路径 / 版本 / sha256 |

收据放在仓库外（`~/.ashdb-gate-evidence/<域>/<入口>/`），**不提交**。
理由是 R7 第一条推论：观测不是仓库的函数，重建不出来；丢了必须坍缩成
「未知」，而未知是红。丢失只能让你重跑，不可能买到一个绿。

### 端到端观测（不是组件级）

- **真 SIGKILL**：gate 跑到 M2 时被 `kill -9`（`wait` 状态 **137**），
  磁盘上只留 `…​.started`。读者报 **INCOMPLETE，exit 3**。
- **完整生命周期**：large-run 入口跑 `LeaseContinuityAcrossEpochHandover`，
  `PASS … (dfid <= 25, no violation)`，收据 `verdict=green` / `exit_code=0` /
  `git_domain_tree_state=dirty`。**包装器（broker）退出 0 与判定无关**——
  判定取自收据，这正是 G4 要的。
- **免疫性（G9）**：上面那趟起跑于快照 `d08afcb…`，而我在它运行期间一直在
  改 `distributed/scripts/`。它**照常跑完并发布了绿**；旧的检测方案会在汇总前
  作废它。随后读者对同一条收据报 **STALE-INPUTS，exit 4**（树已是 `5b5696c…`）。
  跑不受干扰，结论不被冒领。

### 红观察

`scripts/selftest-gate-evidence.sh`，**7/7**，每条判据取读者自己的退出码：

| 场景 | 期望 | 实测 |
| --- | --- | --- |
| 磁盘上什么都没有 | NEVER-RAN | exit 2 |
| 只有 started | INCOMPLETE | exit 3 |
| **阳性对照**：finished / green / 当前输入 | GREEN | exit 0 |
| finished 但输入摘要是别的树 | STALE-INPUTS | exit 4 |
| 输入一致、工具换了 | STALE-TOOLCHAIN | exit 5 |
| finished 且失败 | RECORDED-RED | exit 6 |
| 缺必填字段的记录 | 拒绝发布 | 发布器非零 |

阳性对照不是形式：五条红对一个恒红的读者同样成立。

### 端到端第一次跑就抓到一个组件测试全绿的缺陷

第一趟真跑当场死在 `EVIDENCE VOID: the input manifest does not cover …`。
原因：macOS 的 `TMPDIR` **以斜杠结尾**，`mktemp -d "${TMPDIR}/x-XXXX"` 造出
带 `//` 的路径，而域根是 `cd && pwd` 出来的（已归一），前缀剥离于是匹配不上，
**一个确实被覆盖的文件被报成没覆盖**。四条组件级红观察全绿，闭包 diff 全绿，
扰动实测全绿——**没有一条能看见它**。

处置：快照根建好即 `cd && pwd` 归一；`assert_covers` 内部对参数也做归一，
把这一类从「这次修好了」变成「这个形状不再存在」。

**教训（比缺陷本身重要）**：组件级红观察证明每个零件会响；只有端到端跑
证明它们接在一起。R3 说「没被观察到红的门禁视同不存在」，这条给它加一句：
**没被端到端跑过的接线视同没接**。

### Rocq 证明的公理自由度（s1 发现，监管者复核，本域跟进）

`coqc` 退出 0 只说明证明被**接受**，不说明它不依赖公理；本域的门禁却报
「GREEN: all proofs accepted」，读者会读成「已证」。`Print Assumptions`
在本域一次都没出现过。

`scripts/assert-rocq-proofs-are-axiom-free.sh` 两半：

- **静态**：`list-rocq-proof-obligations.py` 用**封闭关键字集**分类每一条
  vernacular。顶层 `Axiom/Parameter/Conjecture/Admitted/Abort` = 红；
  Section 外的 `Variable/Hypothesis/Context` = 红；**分类不出来的关键字 = 红**。
  s1 那边的教训直接抄过来：它第一版用 `^(Theorem|Lemma|Example)` 抓证明名，
  于是三个 `Corollary` 从未被检查过——**往正则里加一个词是拼写集，把关键字集
  封闭才是修法**。
- **动态**：对静态那半找出的**每一个**名字追加 `Print Assumptions`，要求
  逐条 `Closed under the global context`，**并核对条数**（打印不出来的
  Print Assumptions 否则会静静通过）。

实测：`ClockWindowArithmetic.v` → **6 个证明全部 closed**。s1 读出来的
「不是活的缺陷」现在是量出来的，不是读出来的。

红观察 `scripts/selftest-rocq-axiom-freedom.sh`，**5/5**：阳性对照（原文件绿）、
注入 `Axiom`（静态红）、把 `Qed` 换成 `Admitted`（静态红）、编造一个
vernacular 关键字（静态红）、`Require Import Classical` 加一条靠排中律的定理
（**静态看不见，动态红**）。每条先断言变异确实落在文件上（`cmp` 不同）才采信。

**自己踩到的一次**：`Admitted` 那条我把期望消息写成了公理那条的措辞，
自检报 FAIL——**门禁是对的，期望是错的**。这就是为什么自检除了退出码还要
核对是哪一半在拒绝：否则静态红顶替动态红，`Print Assumptions` 那一半
根本没被测过而我不会知道。

**未接线，如实登记**：这条检查**没有**接进全量门禁。接进去会新增一条
PASS 行，而检查清单注册表是由**一次完整跑的日志**生成的，手改生成块被禁止。
接线与 `FINISHED` 那半的红观察一起，压在下一次必须跑的全量上。

### 绿色收据的完整形态，以及它自带的一条工作顺序

树干净、已提交之后重跑一次 large-run 入口，读者第一次给出**真实的绿**：

```text
GREEN  run 20260820T181022Z-48128: 1 checks, 0 failed, inputs and toolchain unchanged since.
  finished_at=2026-08-20T18:11:10Z git_head=20c394e5d6f443c616382dd2cc8452bc01395a4f tree=clean
reader exit=0
```

`tree=clean` 是这条与前一条的全部差别：前一条判决为真但不归属任何提交，
这一条可以说「`20c394e` 上绿」。四种结局里最难得的那个现在也是实测过的。

**它自带一条工作顺序，必须写下来**：台账在域根下，所以它**在输入清单里**
（而且必须在——注册表对账读它）。于是**把一条绿写进台账，就把那条绿作废了**：
摘要变了，读者立刻报 STALE-INPUTS。这不是缺陷，是默认全量的正确后果——
台账变了就是被验证的字节变了。

推论（对所有域成立）：**先写文档，后跑门禁**。反过来做的人会看着自己刚记录的
绿在眼前过期，并且会以为是机制坏了。

### 量具坏掉的又一种方式（平台事实）

用 `cmd | tail` 之后读 `${PIPESTATUS[0]}` 判自检成败——**zsh 里那个数组叫
`pipestatus`**，`PIPESTATUS` 展开成空，我的"退出码"是一个空字符串。
改为不接管道、直接重定向再读 `$?` 后，两个自检都是 0。
又一次：量具坏掉的方式是**看起来报告了成功**。

### 缺口（登记，不粉饰）

1. **全量门禁的 `FINISHED` 那一半仍未被观察**：`STARTED` 与崩溃残留是真跑
   出来的，完整生命周期是 large-run 入口跑出来的；**48 分钟的全量还没跑过一次
   带收据的**。按监管者裁决，攒到下次必须跑全量时一并观察，并记明出处。
2. **被 SIGKILL 的跑会漏掉快照目录**（`trap` 不在 SIGKILL 下执行）。
   收据里记着 `snapshot_root`，所以它可被找到、可被清理；自动回收未做。
3. **`declared-tools.txt` 的完整性无钩子**（见提案 G7 那一行的理由）。

## 待办

- [ ] v1.3/v2 模型集大参数复跑（入口已就绪）。
- [ ] Apalache 复跑扩到 M2 v3（类型标注待加）。
- [ ] 带公平性假设的活性检查（L1-L4 目前为论证，§17 诚实标注）。
- [ ] harness 自检门禁（gate-selftest 模式）。
- [ ] M2 补退役权威 + last_enabled_epoch 代际门转移（v1.3b 规则的模型
      对应；当前为台账边界）。
- [ ] 对抗审查 round 4 至零确认（round 3 的 6 确认 + 25 未验已按
      the review log 全部逐条核验处置）。
- [ ] **round-4 债务**：跨代 pending 保留入 M3（占用检查覆盖）；
      退役权威 + 代际门入 M2；清单冻结时序（步 4b→4c）在模型中原子
      折叠；ρ_max 一般情形入 M6；v1.4 模型集的大参数长跑。
- [x] ~~**`run-large-configurations.sh` 补输入指纹守卫**~~ **已完成 2026-08-20**
      （非空转已证：改 cfg 一个字节 `18a77c6…` → `1b89f32…`，revert 后复原；
      同批加了单配置模式，见「债务 2 部分结清」）。原条目：
      `run-all-formal-models.sh` 开跑取指纹、出摘要前复核、不一致即
      `EVIDENCE VOID`；大跑入口**没有**这道守卫，而它恰恰跑得更久（每配置
      30 分钟预算）、且**每个配置开始时才拷贝对应 `.tla`**——同一趟里模型
      被换掉，它不会知道。同机制第二次出现，按 R2 补齐。
- [x] ~~**大参数三跑按修好的入口重跑**~~ **已结清 2026-08-20**（见「债务 2 结清」：
      LeaseContinuity PASS；EpochFenced 与 ReplicatedPublishDurability 各为
      1800 秒预算下的诚实 INCOMPLETE）。原条目：
      「大参数长跑」口径）：`run-large-configurations.sh` 在
      `-dfid` 落地（2026-08-20）到配额落地（同日）之间**不可能完成任何
      一次大跑**（`-dfid` 与多 worker 互斥，见「TLC 资源配额」节）。
      台账里 M2 / M7 的大跑 PASS 是 2026-08-17 用**当时**的入口跑出来的，
      对那次运行仍然成立；但**「可再生入口」这个承诺**（审查 r1[33]
      的整个理由）在这段窗口里是空的。三个配置都要在修好的入口上重跑
      一次，才算恢复 R3 出处。单 worker DFS 会显著变慢，需按墙钟预算
      跑并诚实报告 INCOMPLETE。

## 检查清单（生成块，勿手改；由 assert-ledger-inventory-matches-run.sh --update 写入）

<!-- BEGIN GENERATED CHECK REGISTRY -->
```text
M1a base
M1a invariant inventory
M1a probe SanityProbeContendedDecisionUnreached
M1a probe SanityProbeDecisionUnreached
M1a probe SanityProbeValueAdoptionUnreached
M1b base
M1b invariant inventory
M1b probe SanityProbeContendedChainUnreached
M1b probe SanityProbeStaleProposerUnreached
M2 base
M2 invariant inventory
M2 probe SanityProbeCrossEpochSurvivalUnreached
M2 probe SanityProbeFinalizeWithUnreadyMemberUnreached
M2 probe SanityProbeFullLifecycleUnreached
M2 probe SanityProbeHealthyConfigurationAfterFormerMemberLostDiskUnreached
M2 probe SanityProbeReplanUnreached
M2 probe SanityProbeZombieStruckMemberUnreached
M3 base
M3 invariant inventory
M3 probe SanityProbeAbsentThenProgressUnreached
M3 probe SanityProbeObservationBeforeAckUnreached
M3 probe SanityProbePromotionSurvivalUnreached
M3 probe SanityProbeRollingCommitUnreached
M4 base NoDanglingReference
M4 base in-model asserts
M4 probe ProbeCompetitorConflictUnreached
M4 probe ProbeRetryAfterAppliedUnreached
M4 property inventory
M5 base continuity-tier
M5 base loss-tier
M5 paired-evidence M5-A loss-tier stays green
M5 paired-evidence M5-B continuity-tier stays green
M5 probe PendingOnlyReferencedSegmentExists
M5 probe PurgeCompletesForUnprotectedFile
M5 probe RaceWindowPublishReferencingTrashed
M5 probe RestoreHealsProtectedTrashedFile
M5 property inventory
M6 base
M6 property inventory
M7 base
M7 invariant inventory
M7 probe SanityProbeAbandonedLeaseFullyCollectedUnreached
M7 probe SanityProbeHandoverContinuationUnreached
M7 probe SanityProbePreHandoverHeartbeatUnreached
check-inventory: anti-vacuity probes = 24
check-inventory: model baselines = 12
check-inventory: mutation fixtures = 36
field-closure gate: schema fields == fields the rules use
model-inventory pin: M1a section ran
model-inventory pin: M1b section ran
model-inventory pin: M2 section ran
model-inventory pin: M3 section ran
model-inventory pin: M4 section ran
model-inventory pin: M5 section ran
model-inventory pin: M6 section ran
model-inventory pin: M7 section ran
mutant M1-A
mutant M1-B
mutant M1-C
mutant M1-D
mutant M1-E
mutant M1b-A
mutant M1b-B
mutant M2-A
mutant M2-B
mutant M2-C
mutant M2-E
mutant M2-F
mutant M2-G
mutant M2-H
mutant M2-I
mutant M2-J
mutant M2-K
mutant M2-L
mutant M2-M
mutant M3-A
mutant M3-B
mutant M3-C
mutant M3-D
mutant M3-E
mutant M3-F
mutant M3-H
mutant M3-I
mutant M4-A
mutant M4-B
mutant M5-A continuity-tier red
mutant M5-B loss-tier red
mutant M5-C loss-tier red
mutant M6-A
mutant M7-A
mutant M7-B
mutant M7-C
structural gate self-test
structural gate: no action assigns and freezes the same variable
```
<!-- END GENERATED CHECK REGISTRY -->

**本条自己也踩了一次**：上面这张表最初把被报的词逐字写了出来，于是
typos 当场报了**这段记录**——与今早死词汇那次同一形状。凡是**记录某个词
被移除**的文档，都必须描述那个词而不是拼出它；检查器分不清「文档」与
「活体使用」，而要求它能分清就是要求它读懂意图。
