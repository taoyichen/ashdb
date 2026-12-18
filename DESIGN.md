# ashdb 设计文档

为动荡环境而生的嵌入式 KV 存储：计算进程随时会被杀死、断电、迁移；
存储介质偏好 append-only / 日志结构（擦除慢、擦除块大）。
本文档是实现的唯一规范（spec），代码与此不符视为 bug。

## 0. 约束与推导

| 约束 | 推导出的设计决定 |
| --- | --- |
| 进程随时被杀 / 断电 | 已提交状态必须不可变；提交点收敛为一次原子操作；恢复 = 读指针，无 replay |
| 16MB 内存 | 全程流式：读按块、写按块、合并用归并；不依赖缓存 |
| 存算分离，后端不定 | 只依赖最小接口：写不可变文件、按偏移读、一次原子发布（link/条件 PUT）、list |
| 介质 append-only、擦除块大 | 永不原地改写；顺序大块写；删除以整文件为单位、批量惰性 GC |
| 事务 + range 查询 + 索引 | 排序不可变快照 + 块索引 footer；提交 = CAS，天然 serializable |

核心不变量（整个系统唯一需要背下来的一句话）：

> **任何文件在变得可见之前必须已完整持久化；"可见"由一次原子操作产生。**

由此，"崩溃"不产生需要修复的状态——只产生可以 GC 的垃圾。

## 1. 形态：数据库即一个值

一个版本 = 一个 **manifest** 文件（`db.v{N}`），列出构成该版本的一组不可变**段文件**
（runs，新在前）。提交 = 写一个新段 + 发布一个新 manifest。发布仍是一次原子 link。
第一阶段 MVP 的"全库单文件"是本形态的退化情形（manifest 恰含一个段，且段与
manifest 合体）——`max_runs = 1` 时行为等价。

## 2. 目录布局

```text
<dir>/
├── db.v000000000041     ← manifest（不可变，小文件）
├── db.v000000000042     ← 当前版本 = 版本号最大且校验有效的 db.v* 文件
├── segment/
│   ├── 8412.<epoch>.0.segment  ← 不可变段（排序、分块、CRC；被 manifest 引用）
│   └── 8412.<epoch>.1.segment    名字 = pid.开库纪元(ns).全局序号——纪元戳保证
│                                 名字永不复用（GC 可能已 unlink 某个仍被长寿
│                                 描述符记着的名字，同名新文件会静默换掉字节）
├── tmp/
│   └── <pid>.<epoch>.<seq>.tmp  ← 写入中的文件（不可见，崩溃后是无害垃圾）
└── trash/
    └── <原名>            ← GC 两阶段收割的隔离区（§6：第二个 grace 后才真删；
                            恢复与 purge 都会把仍被引用的文件 rename 回原位自愈）
```

- 版本号：u64 十进制，文件名补零到 12 位（仅为 ls 美观，解析不依赖位数）。
- **当前数据库 = 版本号最大、且校验通过的 `db.v*` 文件。** 没有其他全局状态。
  "校验通过"对 manifest 意味着：自身 CRC 通过，**且它引用的每个段文件都存在、
  长度匹配、footer 校验通过**——整组原子有效或整组无效。
- 段文件以 O_EXCL 唯一名直接创建在 `segment/`（无需单独原子发布：在 manifest 引用它
  之前它不可见）。崩溃遗留的孤儿段是无害垃圾，走 GC。

## 3a. Manifest 文件格式

```text
[header 16B]  magic "ASHDBMF1" (8) | manifest_version u32 =2 | reserved u32
[payload]     n_runs u32（新在前）
              每 run: path (varint len + bytes, 相对 <dir>, 如 "segment/8412.1754900000000000000.0.segment")
                      file_len u64 | record_count u64（含 tombstone 的原始条数）
                      has_bounds u8; 若 1: min_key、max_key (各 varint len + bytes)
                      vlog_count varint；每条: vlog_path (varint len + bytes)
                                              + live_bytes varint
                        （§10c 的引用表：本 run 描述符所指 distinct vlog 与
                          实际引用字节数——GC 与合并决策的 O(元数据) 来源）
[tail]        payload_crc u32 | magic "ASHDBMFE" (8)
```

- n_runs 可为 0（空库）。payload 上限 16MB（防敌意/损坏长度字段）；
  n_runs 与 vlog_count 都必须先过「大小推导上界」再分配（敌意计数在预分配前失败）。
- run path 与 vlog path 同规校验：相对、非空、无 `.`/`..`/空分量——违者即 Corrupt。
- 打开校验：两个 magic + 版本字段 + CRC + 逐段验证（存在、metadata.len == file_len、
  段 footer 通过、段自身 min/max 与 manifest 记录一致）。任何一项失败 → 该版本无效。
  旧格式版本字段（=1）按 Corrupt 拒绝——无兼容层（§8）。

## 3b. 段文件格式（微缩 SST）

所有整数 little-endian，varint = LEB128。

**varint 的合同**（机器可检；模型 `verification/domains/storage-engine/models/rocq/Varint.v`，
绑定形式 extraction-oracle，台账见 `verification/domains/storage-engine/LEDGER.md`）：

- 编码长度 ∈ [1, 10]；u64 全域往返；编码自定界（后跟任意字节不影响解码结果与消耗长度）。
- 编码器**规范**：continuation 位恰好落在非末字节上，且值非零时末组非零。
  因此逻辑相等的两条记录字节相等——这条性质由**写路径**保证。
- 解码器**不**规范：`[0x80, 0x00]` 与 `[0x00]` 都解出 0。读路径不拒绝冗余零组，
  也不承担字节唯一性。依赖字节唯一性的上层（内容寻址）只能依赖编码器这一侧。
- 截断输入返回 Corrupt("varint truncated")，超出 u64 返回 Corrupt("varint overflows u64")；
  两者都不猜值。溢出时游标已越过触发字节，截断时游标停在缺失字节处。

```text
[header 16B]  magic "ASHDB\0v1" (8) | format_version u32 =1 | reserved u32
[block 0]     连续存放，无间隙
[block 1]
...
[index 区]    见下
[tail 24B]    index_offset u64 | index_len u32 | index_crc u32 | magic "ASHDBFTR" (8)
```

**记录**（块内按 key 严格升序，同 key 不重复）：

```text
flags u8 | key_len varint | val_len varint | ts u64 | key bytes | value bytes
```

- key/value 任意字节（含空）；key 按字节序比较。
- ts 为用户数据（毫秒），不参与并发控制；提交顺序（run 的新旧序）决定覆盖关系。
- flags bit0 = tombstone（删除标记，value 为空）。段是增量，tombstone 合法；
  仅当某次归并包含最老的 run 时被清除（§4b）。其余 flag 位出现即视为损坏。

**块**：记录追加到 ~64KB 即切块；超大记录独占一块。整块 CRC32 记录在 index 中。

**CRC32 的合同**（CRC-32/ISO-HDLC，反射多项式 0xEDB88320，初值全 1、末尾取反；
模型 `verification/domains/storage-engine/models/rocq/Checksum.v`，绑定形式
extraction-oracle，台账见 `verification/domains/storage-engine/LEDGER.md`）。
**已证**与**未证**分开写，因为二者对上层的意义完全不同：

- **已证（全称，无抽样）**：等长消息的 CRC 差只依赖两者的 XOR 差，与数据内容无关；
  由此，**任意消息、任意长度、任意位置的单比特翻转必被检出**。
  另：吸收一个零字节是 32 位寄存器上的双射，所以错误后面还有多少完好数据，
  都不会把它掩盖掉。
- **已证的一条否定结论**：一旦运行寄存器归零（等价于该消息 CRC = 0xFFFFFFFF），
  **追加零字节完全不改变 CRC**。这类消息非空，且证人极短：
  `FF FF FF FF` 的 CRC 就是 0xFFFFFFFF，因此
  `FF FF FF FF` 与 `FF FF FF FF 00 00 …`（任意多个零）**CRC 完全相同**。
  因此**截断/补零不由 CRC 负责**——
  由各结构显式的长度字段负责（本节的 `len`、`index_offset`、§10 vlog footer 的 `data_len`）。
  这条是「长度字段是承重的，不是冗余的」的理由。
- **已证（全称，无抽样；2026-08-20 由"未证"升级）**：**长度 ≤ 32 比特的突发错
  必被检出**——任意消息、任意对齐、任意位置，落在 32 个连续比特位置内的
  任意非零错误图样都改变 CRC（`every_burst_error_of_at_most_32_bits_is_detected`）。
  **32 是紧的，且由反例见证**：存在两条 5 字节消息，差分落在 33 个连续比特位内
  而 CRC 相同（`two_messages_differing_in_thirty_three_bits_share_a_crc`）。
  域门禁每次仍跑 200 万条随机突发，但那已不是这条命题的证据，而是
  slicing-by-8 快路径的覆盖。
- **已证（同批）**：追加 1..64 个零字节**只有在运行寄存器已为 0 时**才不可见
  （`appending_up_to_64_zero_bytes_changes_the_crc`）。与上面那条否定结论合起来
  是一个二分法——但这**不改变**长度字段承重的结论：k > 64 未证，
  且寄存器归零那一类确实存在。
- **未证/未做**：零填充超过 64 字节、"未检出图样恰占 2^-32"这条计数结论、
  两比特错的汉明界、块错序、块重放、一般截断。见 Checksum.v 末尾
  「REGISTER OF WHAT IS NOT PROVED」。

**index 区**：

```text
n_blocks u32
每块: offset u64 | len u32 | crc u32 | first_key (varint len + bytes)
record_count u64
n_blocks > 0 时: max_key (varint len + bytes)     // min_key = 第一块的 first_key
```

**打开校验**（footer 最后写，截断文件必然在此失败）：

1. 文件长度 ≥ header + tail；header magic / 版本正确
2. tail magic 正确；`index_offset + index_len == 文件长度 - 24`
3. index 区 CRC 通过；块严格连续（offset 无间隙、总和等于 index_offset）；first_key 严格升序

**读取校验**：每次读块验证该块 CRC。打开只验 footer（O(索引大小)），块损坏在读到时报 `Corrupt`（可见文件按协议必然完整，块损坏 = 硬件/位翻转，不静默回退）。

## 4. 提交协议（终态设计，永不改变）

```text
1. list 目录：latest = 最大有效版本（含其 runs 列表）；max_seen = 最大出现过的版本号
2. 若 runs 数已达 max_runs：走 compaction 提交（见 §4b），否则 L0 提交：
   写集编码为新段（put → 记录，delete → tombstone），以 O_EXCL 唯一名写入 segment/
   → fsync(段文件)。本次提交创建的全部段共享**一次** fsync(segment/ 目录)，
   放在写 manifest tmp 之前——协议只要求段 dirent 先于 manifest 持久，
   提交中途读取新段只需文件内容（已各自 fsync）
3. 新 manifest = [新段] + latest 的 runs；以 O_EXCL 写 tmp/<pid>.<epoch>.<seq>.tmp
4. 写完 tail → fsync(manifest 文件)
4b. 发布前过期检查：重新 list；已存在版本号 ≥ target 的**有效**文件 →
     基底已过期，按冲突回到 1 重试（把 ABA 窗口压缩到本检查与 link 之间）
5. link(tmp, db.v{max_seen+1})          ← 原子发布 = 提交点 = CAS
     成功 → fsync(目录) → 第 6 步
     EEXIST → 删 tmp、删新段 → 冲突，回到 1 重试
6. ABA 校验：重新 list；若存在版本号 > target 的**有效**文件 →
     先查**是否为后继**：更高版本的 manifest 引用了本次提交新建的任一段
     （快速写者在此窗口内以我们为基底叠加了提交）→ 数据已被吸收，
     **本提交实际成功，返回 Ok**——报冲突会让调用方重复应用（第三轮审查发现）。
     否则为版本号回收型遮蔽 → unlink 自己刚发布的 manifest
     （**只撤 manifest，绝不删段**），按冲突回到 1 重试
7. 发布后自校验：open 自己刚发布的版本；无效（段在发布窗口内被 GC 收割）→
     按冲突重试。**无效的 manifest 留在原地**（删它会让 max_seen 回退），
     读者自然跳过，待后续提交越过后由 GC 清理。全部通过 → 提交完成，删 tmp

```

残余窗口（诚实记录）：后继在同一窗口内恰好把我们的段 compaction 吸收掉，
第 6 步的引用检查会漏判为"未吸收"→ 报冲突。盲写重试是幂等 upsert（无害）；
OCC 调用方按契约重读状态自行判断（chronicle 即以"ref 是否已指向本提交"去重）。

**唯一合法的截断**（round-5 补入正文：此前这条规则只活在代码注释里，
§10d 讲 staging 与提交协议但没写它。**round-7 更正**：当时的理由写成
"§10d 不存在"是错的——§10 有 10a–10h，那句断言出自一个只匹配 `^## 10`
的检索，它看不见 `### 10d`。规则该补，理由是假的）：不可变性始于 **seal**；一个尚未密封、
因而从未被任何 manifest 引用、对读者不可见的 staging vlog，允许被其**拥有句柄**
截断回已 flush 的边界。这只发生在一条路径上——append 失败后的**恢复密封**：
ftruncate 回 header+已 flush 的 data_len → seek 至该边界（POSIX truncate 不动
游标）→ 直接 seal（其内部 flush_block 把完好的内存块恰好写一次）。成功则先前
ack 的 StagedValue 全部有效；任一步失败则该 vlog 进 poison 表，引用它的提交
以 StagingLost 终止（§7b）。除此之外任何文件的任何截断都被禁止，
并由 R5 咽喉点机械拦截（`std::fs::File::set_len` 在禁令清单内，唯一出口是
`fsops::set_len`）。

**发布后的删除禁令**（第二轮审查的核心发现）：link 一旦成功，新段就从某个版本文件
可达，并发写者可能已把它的 RunMeta 克隆进自己的后继提交——此后**任何失败路径
（fsync 出错、ABA 撤回、自校验失败）都无权删除该段**；无引用的遗留段只能由 GC
按引用集 + grace 回收。

**写者发布前活性协议**（2026-08 审查定稿，取代旧的"发布前 touch"单句）：
发布 manifest 之前，对**本次将被引用的每个新文件**（新段、consolidation vlog、
本批 staged 值的 vlog）逐个执行：stat 记录旧 mtime → touch（刷新活性）→
以 touch **之后**采样的 now 计算表观静默 = now − 旧 mtime。
规则：

1. **touch 失败即失败**——文件已消失/入 trash = 已被收割的直接证据：
   staged vlog → 终止性 StagedValueExpired；attempt 所有的文件 → 按 Conflict 重试。
   归并链的中间文件不在"将被引用"集合内，不适用本规则。
   **"将被引用"集合必须从最终 run 列表计算**（最终存活段 + 最终描述符仍指向的
   consolidation vlog）：把任何新建文件的 NotFound 一律当"中间文件"跳过，
   会发布一个引用缺失文件的 manifest（2026-08 再审计 #11——虽被第 7 步
   自校验兜住降级为 Conflict，但留下无效版本残骸并使 GC fail-closed 跳段）。
2. 任一文件表观静默 ≥ **grace/2** → 按**单调时钟**等待 **grace/4**
   （= §6 给 GC 的单次收割窗口上界），再重 stat 全部文件
   （消失/入 trash → 按规则 1 处理），然后才发布。
   推导：GC 起收需表观年龄 ≥ grace（其 stat 必早于我们的 touch）⟹ 真实静默
   ≥ grace − 前跳预算(grace/4) = 3·grace/4；写者 touch 后读数 ≥ GC 读数 −
   回跳预算(grace/4) ≥ grace/2 = 触发阈——任何能起收的 GC 必触发等待；
   等待期满其收割窗口（单调计时）已耗尽：rename 已发生（重 stat 看到，中止）
   或 GC 重查见到新 mtime（放弃收割）。
   健康路径（静默 < grace/2，即心跳/刚创建的文件）零开销、永不中止。
3. 归并/整理期间对已创建的段、consolidation vlog 与本批 staged 值的 vlog 做
   **grace/4 周期批量心跳**。检查点必须位于**流式归并/拷贝循环内部**
   （逐记录、逐拷贝块检查经过时间）——只在归并对之间心跳，单次长归并的
   流式期本身就会超过 grace（2026-08 再审计 #2：合规提交的 staged vlog
   在长归并中被并发 GC 收割，终止性 StagedValueExpired——F04 类丢失）；
   且每个输出文件 **finish/seal（fsync）之前强制补一拍**——fsync 尾巴期间
   无法心跳，先把全部引用文件刷新到静默 ≈ 0 再进入停顿。
   静默上界的诚实表述（round-2 再审计 #E）：grace/4 + 单条记录的 IO 时间 +
   一次 fsync 时长——**不是**无条件的 grace/4。后两项在生产 grace（1h）下
   可忽略；把 extent_threshold 配成 GB 级或在秒级 grace 下跑 GB 级归并属
   测试/操作错误（与 P02 小 grace 同类，§6c 残余同栏记录）。
   grace = 0 时活性保护整体关闭（§6c）。

§4b **Tiered compaction（部分归并）**：写完 L0 后若 runs 数超过 `max_runs`，
同一次提交在发布 manifest 之前做**部分归并**：

- **选对策略（size-tiered）**：取**最新的、大小相近的相邻 run 对**（大者 ≤
  `merge_size_ratio` × 小者，默认 3），二路流式归并成一个段，替换原对位置——
  新旧序保持，newest-wins 语义不变。找不到相近对（严格几何阶梯仍超预算）时
  退回"总字节最小的相邻对"。
  *为什么必须按"相近"选*：第三轮审查用精确仿真证明，"全局最便宜对"贪心会让
  微小的 L0 永远并进邻居、邻居每次提交被整段重写——均摊写放大退化为 O(库大小)
  （磁盘实测 1.7GB 数据写了 21GB）。相近对归并才产生几何 run 阶梯，
  均摊 ~O(ratio × log 库大小) 次/字节。
- **tombstone 仅当归并对包含最老的 run 时清除**——否则比它更老的 run 里的旧值
  会复活。部分归并必须原样保留 tombstone 记录。
- 循环归并直到 runs ≤ max_runs（正常情况每次提交只超 1，归并一对即回预算）。
- 归并结果为空（tombstone 全湮灭）→ 删除该段，两个 run 都从列表消失。
- 全部新段与新 manifest 仍在**同一次发布**里生效：compaction 不是特殊操作，
  只是一次比较大的提交；随时被杀同样只留垃圾；CAS 语义完全一致。

写放大特性：小提交彼此归并、体积按几何级数长大后才触及大 run——大基座 run
**不会**被每次超预算的小提交重写（这是从全量 compaction 演进的原因；均摊写放大
从 O(库大小/max_runs) 降为 O(log 库大小) 量级）。tombstone 会存活到某次归并
触及最老 run 为止；`ashdb compact` / `Database::compact()` 仍是全量归并
（含 tombstone 清除），供手动/CronJob 使用。`max_runs = 1` 时退化为每次全量，
即第一阶段行为。

**降级模式**：部分归并途中遇到坏块（Corrupt），本次提交放弃归并、按超预算的
runs 列表照常发布（写入不中断）；损坏在读到该 key 区间时和显式 compact() 时
照常大声报错。修复手段：从副本恢复该段，或删除损坏段接受该段数据丢失后 compact。

要点：

- **先持久化后发布**：第 4 步的 fsync 必须在第 5 步之前，否则断电后可见文件可能不完整。
- `link(2)` 目标存在即失败（EEXIST），一个原语同时提供原子可见 + 写者串行化。
- **tmp 必须 O_EXCL 创建、绝不 O_TRUNC**（审查发现的 critical）：link 成功后、删 tmp 前
  被 SIGKILL，遗留 tmp 与已发布版本文件是**同一个 inode**；pid 复用后若同名 truncate 打开，
  会把已确认持久的版本文件清零。O_EXCL 保证永远不会打开已存在的 inode。
  同进程多个 Db 句柄的同名冲突也由此仲裁。
- 目标版本号用 `max_seen+1` 而非 `latest+1`：若存在无效的高版本文件（如迁移半途的拷贝），
  用 `latest+1` 会永远撞 EEXIST 死循环。
- 僵尸写者（被暂停后带旧版本醒来）link 时撞 EEXIST，自动安全失败。无需任何锁或 lease。
- **第 6 步防版本号回收 ABA**（审查发现的 critical）：写者停顿期间若 GC 释放了它的目标
  版本号（更高版本已存在），link 会"成功"在新版本之下——提交被确认却永远不可见。
  校验发现更高有效版本时撤回自己是安全的：恢复规则永远选最大有效版本，没有任何读者
  可能已选中被撤回的文件。
- fsync(目录) 使发布本身持久（否则断电可能丢掉最新已 ack 的提交）。目录 fsync 失败
  即提交失败——静默降级等于偷偷取消持久性承诺。
- 开库时 create_dir_all 之后 fsync 新目录及其父目录，否则全新数据库的首批已确认提交
  可能随整个目录一起在断电后消失。

**事务语义**：

- `commit(batch)`：盲写（put/delete 集合），冲突自动换基底重试，等价 upsert 语义。
- `commit_at(batch, base_version)`：OCC——若当前最新版本 ≠ base 则返回 Conflict，
  调用者重跑读-改-写逻辑。读快照 + commit_at = serializable 事务。
- 读者：打开某版本文件即持有不可变快照（fd 使 inode 存活，GC unlink 不影响），
  快照隔离白送。

ACID 归属：原子性 = link 是唯一提交点；隔离性 = 快照读 + CAS 写；
持久性 = 先 fsync 后发布；一致性 = CRC + 提交前调用方校验。

## 4c. 读路径

打开版本 = 打开 manifest + 其全部段（持有各段 fd：pin 语义与单文件时代完全相同，
GC unlink 不影响已打开的视图）。

**快照缓存**：Database 句柄缓存最近打开的快照，身份 = manifest 文件的
(inode, 长度)——版本号不是身份（被撤回的号可被重用），inode 才钉住具体的
不可变文件。命中时读操作零打开成本（65k 次去重点查曾把 16MB pod 顶爆，
根因即每次 get 全量重开）。推论：外部对段文件的原地损坏/删除（协议禁止的操作），
在存活句柄上表现为读时 CRC/EOF 错误或被 pin 的旧视图；**新句柄（pod 重启视角）
重新全量校验并回退**——这正是本库的部署形态。

- 点查：按 run 新→旧顺序，段 min/max 先行剪枝，命中即停；tombstone → 不存在。
- Range 扫描：k 路归并所有 runs 的区间迭代器；同 key 新 run 胜；tombstone 跳过。
  k ≤ max_runs（默认 8），每 run 一个块缓冲，内存 O(max_runs × block)。
- 读放大由 max_runs 封顶；写放大由 size-tiered 归并给出 ~O(ratio × log 库大小)
  次/字节（§4b）——两者以 max_runs 与 merge_size_ratio 为旋钮互换。

## 5. 恢复

启动 / 每次读写前：list 目录，按版本号降序找第一个校验通过的文件。O(文件数)，无 replay。
无效文件（footer 坏、或 manifest 引用的段缺失/损坏）跳过——它们只可能来自协议之外
的操作（如迁移工具原地拷贝），或已被更高版本取代后局部 GC 的旧版本。

**段缺失的歧义消解**：打开版本时遇到 NotFound——先做**trash 自愈探测**：
`trash/<原名>` 存在 → rename 回原位（原子、幂等；两个恢复者竞争 rename 一胜一败，
败者重 stat 原位即见文件）→ 重试打开一次。探测落空后再消歧：
版本文件还在 → 缺的是段，该版本是残缺组，按无效跳过（健康的 GC 永远先删 manifest
再删段，不会制造"manifest 在而段没了"的状态）；版本文件没了 → 是并发 GC 抢在了
过期列表前面，**立即重扫目录重来**——绝不沿过期列表下行取更旧版本
（那会把并发 GC 的正常 unlink 变成读到陈旧快照，2026-08 审查发现）。
重扫有限次（8）仍抖动才报错。绝不因段缺失而让整库卡死。

## 6. GC

**引用集文件（segment/vlog）的删除两阶段**（2026-08 审查定稿）：这两类是唯一
可能因竞态被"误判无引用"而造成不可逆数据丢失的文件，故到期候选先原子 `rename`
入 `trash/` 并 touch（trash 时钟从隔离时刻起算——rename 保留 mtime，不 touch 则
第二阶段形同虚设）；**第二个 grace** 后的 purge 在 unlink 前**重做引用集校验**，
仍被引用 → rename 回原位（GC 主动自愈），确无引用才删。
**tmp 垃圾与版本文件（manifest）直接删除、不入 trash**：它们不在引用集中，
删除已由各自的护栏保证安全——tmp 是纯垃圾（无引用者）；版本文件删除受
max_seen 不回退 + keep_versions + grace 三重护栏（下文），且误删只丢一个版本
（读者回退到更旧有效版本，段仍在），不构成引用集式的字节丢失。
恢复侧自愈（§5）与 purge 前自愈是两条独立通道；「永不 rename」纪律的显式豁免：
仅 GC、仅 trash/ 方向往返、仅限当刻引用集外的文件。
GC 在每个候选的「重查 → rename」之间用**单调时钟**自计时，超过 grace/4
即放弃该候选重头重查（写者发布协议的等待预算与此对齐，§4）。

- `tmp/` 中 mtime 超过 grace（默认 1h）的文件：**直接删除**（纯垃圾无引用者，
  不入 trash——与上文豁免条款及 §6b TemporaryManifest 行一致；round-2 再审计
  改掉本行残留的「两阶段」旧文——#9/r1a 同类漂移的最后一处）。
- 有效版本：保留最新 `keep_versions`（默认 2）个；更旧的**也必须过 grace 才删**——
  这是对停顿中写者的目标版本号的唯一保护（配合提交协议第 6 步双保险）。
- 无效可见文件：mtime 超过 grace，**且版本号 < 最新有效版本**才删。
  版本号 ≥ 最新有效版本的无效文件撑着 max_seen——删掉它会让 max_seen 回退，
  两个写者随即可能在不同版本号上双双提交成功，低者被静默覆盖（CAS 唯一的致命破绽）。
  等真实提交越过它之后，它自然降级为可删垃圾。
- **段回收的先决条件（fail-closed）**：只要目录里还存在未清除的无效版本文件，
  本轮**跳过全部段删除**——字节损坏的 manifest 解析不出引用，若照常回收会把
  可修复故障变成其完好段的永久丢失。待 pass 2a 清掉无效文件（低于 latest 且过
  grace）或提交越过它之后，段回收自然恢复。
- **段文件按引用集回收**：先完成上面的 manifest 删除，再从**新鲜 list 的全部
  版本文件**收集被引用段的并集；`segment/` 中不在并集内、且 mtime 过 grace 的文件删除。
  grace 同时保护两类无辜者：正在提交路上还未被 manifest 引用的新段，
  和正被停顿写者/读者使用的旧段。两条硬规则（第二轮审查）：
  1. **引用集计算必须 fail-closed**：读版本文件出 IO 错（EMFILE/EIO）→ 本轮 GC
     中止，绝不把"读不到"当"无引用"——那会删掉活版本的段。判定"不是 manifest"
     只看前 8 字节 magic，legacy 大文件永不整读进内存。
  2. **每次收割（rename 入 trash）之前四连重查**：重列版本列表（有出现/消失即
     重算引用集）+ **重 stat 候选 mtime**（写者的发布前 touch 随时可能刷新它——
     只重列不重查 mtime 是 2026-08 审查确认的丢失窗口）+（§11 起）重扫租约。
     写者随时可能发布一个引用"旧龄段"的 manifest。
- keep_versions 钳制为 ≥1：0 会让 GC 删掉最新有效版本。
- **外部工具/人工绝不允许直接删除 `db.v*` 或 `segment/*` 文件**——清理只能走 gc。
- 删除以整文件为单位、批量执行——契合大擦除块介质。
- 正在被读者持有的旧版本被 unlink 也安全（POSIX fd 语义）。
- 读者在 list 与 open 之间撞上并发 GC 的 unlink（NotFound）时必须重扫目录，
  不能顺着过期列表回退到旧版本或空库。

## 6b. 活性契约表

封闭表——挂钩机制：代码 `FileClass` 枚举；**GC 收割器的
工作清单由 `FileClass::all()` 派生**，每变体经无 `_` 分支的穷尽 match 决定
（目录 × 收割规则），新增变体不作收割决定即编译错误；spec-conformance 门禁
diff 枚举变体集 vs 本表行集。2026-08 再审计 #3 之前此挂钩是装饰性的——
`reap_pass` 只被一个同义反复的 debug_assert 消费而收割器按目录硬编码派发；
「声称机械的钩子必须出示使违规变红的那一行」自此为常设审查视角）

收割规则列的「两阶段」= rename 入 trash + 第二 grace + purge 前重查（§6）；
「直接」= 直接 unlink（护栏见收割规则）。只有引用集文件走两阶段。

| FileClass（`create_unique`? ) | 活性信号 | 谁刷新 / 最大静默间隔 | 收割规则（穷尽 match 分支内容） |
| --- | --- | --- | --- |
| TemporaryManifest ✓ | mtime | 创建时一次（提交窗口 ≪ grace） | 过 grace → **直接**（纯垃圾，无引用者） |
| Segment ✓ | mtime | 创建 + 归并**流式循环内** grace/4 批量心跳（§4 规则 3）+ 发布前 touch | 引用集外 + 过 grace → **两阶段** |
| StagingVlog ✓（含滚动密封） | mtime | stage 循环 grace/4 心跳，覆盖**本次 stage_value 调用**已滚动密封的全部 vlog；被提交引用后 = 归并流式循环内心跳 + 发布前 touch。**过期契约（round-3 再审计精确化）**：刷新范围是 per-call 的，故句柄空闲、**或忙于后续 stage_value 而某个更早调用滚动密封的 vlog 无人刷新**时，超 grace 的 staged 值可能过期——两种情形都以发布前 open 检查 fail-closed 收敛为终止性 StagedValueExpired，绝无静默丢失。触发前提是单句柄跨多次 stage 调用推过 vlog_cap（默认 2GiB），列为诚实残余 | 引用集外 + 过 grace → **两阶段** |
| ConsolidationVlog ✓ | mtime | 同 Segment 行；touch 失败 = 提交失败，不吞 | 引用集外 + 过 grace → **两阶段** |
| VersionManifest（hard_link 发布，非 create_unique） | mtime | 无（keep_versions + grace + max_seen 规则保护） | 低于 latest + 过 grace → **直接**（三重护栏；误删只丢单版本，非字节丢失） |
| （非引擎类）Spool | **pid 命名**（无 mtime 心跳——2026-08 再审计 #13 改行以符合 B4 实际落地） | 无刷新；活性 = 文件名前缀 `spool-<pid>-` 属于活进程 | 自有目录 chronicle-spool/；用毕即删 + 同 pid 下次 snapshot 启动时按名收割孤儿。残余：死 pid 的孤儿留存至 pid 复用（有界、诚实记录） |
| （非引擎类）Lease | mtime | 读者 grace/4 心跳 | 过 grace → 直接 unlink（§11 落地） |

注：`create_unique` 的封闭枚举 `FileClass` 只含带 ✓ 的四类（其余由 hard_link
发布或属应用层）；穷尽 match 的挂钩针对这四类，spec-conformance 门禁 diff 之。

统一规则：写者发布前活性协议见 §4；两阶段收割 + purge 前重查 + 双通道自愈见 §6；
**touch 自己拥有且即将发布引用的文件，失败即失败——绝不吞**。
新增磁盘文件类 = 新增枚举变体 = 必须新增本表一行 + 收割 match 一臂，
缺一即编译错误或门禁红（宪法 R1）。

## 6c. 时钟模型

全部活性判定使用**单一时钟权威**：单机 = 本机 CLOCK_REALTIME；
§11 分布式 = 每 shard 的存储节点时钟（同源比较，跨机偏差按构造消失）。
预算：心跳周期 grace/4；容忍丢一次心跳（真实静默 ≤ grace/2）+
时钟单次前跳 ≤ grace/4 ⇒ 表观年龄 ≤ 3·grace/4，对 `age >= grace` 的过期判定
留 grace/4 减 mtime 粒度（≤1s，受支持文件系统）的安全边际；
**时钟回跳单次 ≤ grace/4**（回跳会压低写者的风险区读数——写者发布协议的
grace/2 触发阈由前后跳双预算联合推出，§4）。回跳对 GC 侧只延迟收割，安全。
GC 的收割窗口自计时与写者的发布等待都用**单调时钟**，跳变免疫。
**grace = 0 的语义**：活性保护整体关闭——心跳空转、发布等待为零、收割窗口无界；
这是测试/风暴专用模式，生产默认 1h。超出预算的时钟跳变属残余风险，
与 §4 残余窗口同等地位：损害被两阶段 trash + 双通道自愈降级为
「短暂 NotFound 后自动修复」，跨两个 grace 的复合病理才可能真丢失。
心跳静默的完整上界 = grace/4 + 单记录 IO + 一次 fsync 时长（§4 规则 3）——
后两项超出预算的配置（GB 级 extent_threshold、秒级 grace 下的 GB 归并）
属操作错误，与本段时钟跳变残余同栏诚实记录。

## 7. 故障矩阵

| 故障时刻 | 结果 |
| --- | --- |
| 写 tmp 半途断电 | 垃圾 tmp，GC 清理，零影响 |
| fsync 后、link 前被杀 | 同上，事务未发生 |
| link 后被杀 | 已提交且持久 |
| 两个进程同时提交 | link 仅一个成功，输家重试 |
| 僵尸进程带旧版本提交 | EEXIST，安全失败 |
| 读者扫描中新版本落盘 / 旧版本被 GC | 读者持有不可变快照，不受影响 |
| 迁移拷贝半途中断 | 目标目录多一个无效文件，被跳过；待真实提交越过其版本号后 GC |
| link 后、删 tmp 前被杀 + pid 复用 | 遗留 tmp 与已发布版本同 inode；O_EXCL 保证新写者绝不触碰它 |
| 写者停顿期间目标版本号被 GC 释放 | 提交协议第 6 步发现更高有效版本，撤回并重试 |
| 写段后、发布 manifest 前被杀 | 孤儿段，无 manifest 引用即不可见，grace 后 GC |
| 断电丢失新段的 dirent | 不可能发生在已确认提交上：segment/ 目录 fsync 先于 manifest 发布 |
| manifest 有效但引用的段损坏/缺失 | 整个版本判无效，回退上一版本（组的原子性） |
| link 成功后 fsync/自检出错 | 段与 manifest 均不删（可能已被后继引用），错误上抛，提交状态存疑 |
| 写者在发布窗口停顿超 grace，段被 GC | 第 7 步自校验发现残缺组，按冲突重试重写 |
| GC 计算引用集时读文件出 IO 错 | fail-closed：本轮 GC 中止，不删任何东西 |
| 某段出现坏块导致 compaction 失败 | 降级为 L0 追加，写入不中断；读该区间与显式 compact 大声报错 |
| 重启 | list + 取最大有效版本，毫秒级 |

**迁移规约**：向数据目录放入文件的任何工具都必须走"写临时名 + link 发布"协议；
原地渐进拷贝可见文件名会造成"先无效后有效"的窗口，期间的新提交会静默丢弃它。

## 7b. 错误分类法

封闭表——挂钩：spec-conformance 门禁 diff `enum Error` 变体集
vs 本节小节集；新增变体或新增错误返回点必须同提交加一行）

每个 `Error` 变体一节：语义类别、产生条件、调用方义务。**协议路径禁止类别塌陷**：
不得用 `.is_err()` / `Err(_) =>` / `let _ =` 把一个类别悄悄变成另一个
（R5 的错误纪律；违者由绊线门禁提示，语义完整性靠 §7 契约测试 + 常设审查视角）。

- **Io(std::io::Error)** — 环境类，**可重试**。底层 IO 失败（ENOSPC/EIO/EMFILE/
  EACCES）原样上抛并保留 `kind`。调用方义务：按环境恢复后重试；绝不当作损坏或过期。
  关键纪律（F35）：staged vlog 的 open 失败中，只有 NotFound/footer Corrupt 归为
  StagedValueExpired，其余 kind 一律 Io 透传。
- **Corrupt(String)** — 损坏类，**终止（就该文件而言）**。可见文件按协议必然完整，
  故块/footer 校验失败 = 硬件/位翻转。调用方义务：从副本恢复或删损坏文件后 compact；
  读路径把它精确传播（VlogRangeReader 映射为 io::ErrorKind::InvalidData，P05）。
- **Conflict { attempted }** — 并发类，**可重试**（换基底重跑读-改-写）。link EEXIST、
  pre-link/ABA 撤回、commit_at 基底不符。调用方义务：blind commit 自动重试至上限；
  OCC 调用方重跑事务逻辑。
- **StagedValueExpired** — 终止。staged vlog 被 GC 收割（NotFound）或 footer 失效。
  调用方义务：重新 stage（**不可自动重试**——会带死描述符空转）。
- **StagingLost(String)** — 终止。staging vlog 因 append/seal 的 IO 失败未能持久
  （F19）。**携带真实 IO 原因，绝不冒充 Expired**。调用方义务：重新 stage；
  cause 供诊断真实磁盘故障。
- **StagedValueForeignHandle** — 终止。StagedValue 经非产出句柄提交（F26）。
  调用方义务：用 stage 它的那个句柄提交。
- **InvalidArg(String)** — 调用方错误，终止。非法参数/配置。调用方义务：修正入参。

## 8. 兼容性策略

**没有向后兼容层**（工程原则）：第一阶段的全量快照版本文件支持已整体移除——
版本文件必须是 manifest，否则按无效跳过；chronicle 的单记录 tree 旧格式同样已移除。
格式演进 = 改 spec + 改代码 + 重建数据，不加转换层。

## 9. 演化路径（提交协议不变）

1. ~~拆 manifest + 段文件、L0 增量、compaction~~（已完成，§1-§7 即现行规范）
2. 单 CAS 点吞吐不够 → 按 key range 分 shard，每 shard 一个 manifest。
3. 分层 compaction（leveled/tiered）替代全量 compaction，降低写放大。
4. 索引装不进内存 → 索引分区、按需换入；块加前缀压缩 + 通用压缩。
5. 对象存储后端：PUT 天然原子（无 torn write），条件 PUT (`If-None-Match`) 替代 link；
   seg 目录 fsync 一步在对象存储上自然消失（PUT ack 即持久）。

每一步只改一处；§3 文件格式、§4 提交协议、§5 恢复规则不动。

## 10. 数据基座（v4——4 轮设计审查 + 6 轮实现审查后收敛；**已实施并生效**）

**目标**：本系统是 server disk 与全 stateless 上层之间的唯一一层。一切数据都是
KV；大 value 只是大 value；表示法与布局由引擎自主管理，上层不可见。
应用层切块（chronicle 现状）是抽象泄漏，整体删除。

**审查裁定史**：设计 4 轮——v1（每值一 extent 文件）因引用/fd/元数据无界被整版
推翻；v2（跨提交共享 vlog + rename 发布）因生命周期矛盾与 rename 缺 EEXIST
纪律被修正；v3 的常数引用上限被证明是隐形容量天花板（64×2GB/run），
v4 改为比例不变量 + 归并合并。实现 6 轮共修 25 项（含 2 critical）：
文件名永不复用（gc 后名字重用会让描述符解析到别的字节）、
vlog dirent durability（简化为"manifest 引用任何 vlog 就 fsync vlog/"）、
staged 值过期终止化（StagedValueExpired，绝非 Conflict 重试）、
consolidation 的 cap 滚动与 span 合并、compact() 回收 vlog 死空间、
读路径块缓存（GB 级 verify/restore 提速 3 倍）、
预发布必须**打开**（而非仅 stat）每个 staged vlog。
Round 6 零发现。

### 10a. Value 的两种表示

- **内联**：value < `extent_threshold_bytes`（默认 256KB）→ 记录内联在块里（现状）。
- **外置**：记录存描述符，flags bit1 = FLAG_EXTERNAL：
  `varint total_len | varint span_count | 每 span: varint vlog_path_len + path +
  varint offset + varint len`——span 指向已密封 vlog 内的数据区范围；
  超大 value 跨多个 vlog（单 vlog 上限 `vlog_cap_bytes` 默认 2GB）。
- 归并移动描述符而非字节（除非触发合并，见 10e）：大冷数据写放大 ≈ 0。
- 表示法写入时定型，归并不升级内联为外置。

### 10b. vlog 文件（生命周期 = 段的纪律，逐条相同）

- 目录 `vlog/`；O_EXCL 唯一名（`{pid}.{epoch}.{seq}.vlog`）**直接创建**；
  未被任何 run 引用 = 不可见；写完（staging 结束或归并合并结束）即写 footer
  **密封**，此后永久不可变；**永不 rename**；孤儿走 GC（grace 保护）。
- 格式（自描述）：

  ```text
  [header 16B]  magic "ASHDBVL1" | format_version u32 | block_bytes u32（默认 1MB）
  [data]        原始字节，按 block_bytes 分块
  [footer]      每块 crc32 | n_blocks u32 | data_len u64 | footer_crc u32 | magic "ASHDBVLE"
  ```

- 打开验 footer（O(块数)）；范围读只验覆盖块——value 内随机读免费。

### 10c. 引用链、读者保护、GC（回到已验证模型）

- **RunMetadata 增加 vlog 引用表**：该 run 记录的描述符所指向的 distinct vlog
  条目集合，每条 `(path, live_bytes)`——live_bytes = 本 run 记录实际引用的字节数，
  写段/归并时精确累计（manifest payload 内，非段 footer——v1 的教训）。
  **v4 裁定（Round 3 击穿硬上限）**：引用数没有常数上限——数学下界就是
  O(外置字节 / vlog_cap)，任何常数 cap 都是隐形容量天花板（64×2GB=128GB/run，
  满载合并无解）。改为**比例不变量**：归并合并（10e）保证 vlog 数
  ≤ C × 外置字节/cap（C≈2）。元数据随数据量成比例：manifest 16MB 上限
  对应 ~1.6PB 外置数据的包络，显式声明。
- **快照打开 = manifest + 全部段 + 全部被引用 vlog 的 fd**，vlog footer 一并
  校验——组原子性与 fd-pin 读者保护覆盖一切字节。fd 数有界。
- GC 三级引用（manifest → RunMetadata → vlog），全部 O(元数据)、只读 manifest
  payload；vlog pass 与段 pass 逐条同规（fail-closed、最后一刻重查、grace）。
- 死值空间随 vlog 合并（10e）几何回收；全量 compact 把一切活值重写进新 vlog。

### 10d. Staging 与提交协议

- `stage_value(reader)`：**追加进 Database 句柄持有的当前 staging vlog**
  （O_EXCL 创建于 vlog/，写满 cap 换新；同句柄的多次 stage、多个 value
  共享打包——单一所有者，无 Round 2 的跨写者共享问题）。写入循环内按
  grace/4 周期 touch mtime（活写者心跳）。返回 StagedValue（span 描述符）。
  **密封时机**：某次提交首次引用该 staging vlog 之前密封（footer + fsync），
  句柄随后换新 staging vlog——密封后不可变，但已密封 vlog 内的 span 可被
  后续多个提交引用（不可变共享合法）。丢弃的 StagedValue 只是永不被引用的
  死 span，空间由 10e 合并回收，无需删除文件。
- 密封后到提交前的持有窗口：受 grace 保护。**契约**：staged value 应在 grace 内
  提交；若持有过久被 GC 收走，提交在发布前的 **open 校验**（见下）或第 7 步
  自校验**干净失败**（绝不静默）——应用重新 stage。
- `put(key, bytes)` 是纯内存操作；≥ 阈值的内联值由引擎在 **commit 解析时** stage
  （2026-08 审查裁定：WriteBatch 不依赖 Database 是长期 API 资产；值本就在调用方
  内存中，commit 期 staging 不推高峰值）。引擎内部重试复用解析结果，不重写大字节。
  **代价如实声明**：含多个大内联值的 batch，峰值内存 = 整个 batch 的字节
  （调用方自己构造的 Vec）；需要 O(1) 内存或跨 OCC 重试复用描述符的调用方，
  应使用 `stage_value` + `put_staged`（chronicle 即此模式）。
- **所有权（v4 定稿，Round 4 清除 v3 化石）**：staging vlog 由句柄共享，
  batch/StagedValue **不拥有文件、drop 时一律不删**——丢弃即死 span，
  空间由 10e 合并回收，未被引用的整文件由 GC 按 grace 回收；
  归并/合并产生的 vlog 才是 attempt 所有——未发布失败即删
  （published=false 规则原样）。
- staged value 失效（被 GC 收走后提交）→ 终止性错误 `StagedValueExpired`
  （非 Conflict——自动重试会带着死描述符空转），应用重新 stage。
- **Value pin 粒度（实施修正，优于 10f 初稿）**：外置 Value 只持有其 span
  所触及 vlog 的 Arc 句柄，而非整个快照——持句柄 = pin 相关 vlog 文件。
- 提交序：段 + 新 vlog 各自密封 fsync → segment/ 与 vlog/ 目录各一次 fsync →
  **发布前 open 并验 footer**：本批 staged 值引用的每个 vlog 必须能打开且 footer
  校验通过（round-5 修复：仅 stat 存在性放行过 unsealed/截断文件；仅查本批新引用，
  基座 run 的 vlog 由组校验覆盖）→ manifest tmp → 八步协议原文执行；
  第 7 步自校验现在打开并校验 manifest + 段 + vlog 全组。
- manifest 格式版本升级（RunMetadata 扩展）；段格式 flags bit1。无兼容，重建。

### 10e. 归并与 vlog 合并（consolidation——有界性的执行机制）

- 归并对产出 run 的 vlog 表 = 幸存描述符指向的 vlog 之并（live_bytes 重算）。
- **v4 合并策略（几何阶梯，与 run 的 size-tiered 同构）**：上游预决策标记
  待合并 vlog——(a) 文件小：file_len < cap / merge_size_ratio；或
  (b) 密度低：Σ live_bytes（跨输入 runs）/ file_len < 1/merge_size_ratio。
  归并流中，指向被标记 vlog 的描述符把活字节复制进新的**合并 vlog**
  （attempt 所有、≤cap、密封后被新 run 引用），描述符重写。单遍完成；
  死字节不复制。小/稀疏 vlog 几何并大，满且密的 vlog 永不再动——
  vlog 数 ≤ C×外置字节/cap，写放大几何摊销，无容量天花板。
- 全量 compact()：一切活外置值重写进新 vlog 序列（表 ≤ 上限自然成立）。

### 10f. 流式 API

- `Record.value` → `Value` 句柄：`len()`、`reader()`、`read_at(buf, offset)`、
  `to_vec()`（内联直取；外置流读，to_vec 由调用方自担内存）。
  外置 Value 只持其 span 所触及 vlog 的 `Arc<VlogFile>` 句柄（§10d 裁定，
  round-4 实施修正）：持句柄 = 只 pin 相关 vlog 文件，不 pin 整个快照；
  要释放就 drop 句柄或 to_vec 脱钩。
- **fd 包络（诚实声明）**：快照打开 eager 持有全部被引用 vlog fd，
  fd 需求 ≈ 段数 + 外置字节/cap；外置数据 ≲ ulimit × cap（默认约 1TB@1024，
  可调 ulimit 扩展）。PB 级的读者租约 + 惰性 fd 方案列为未来工作（10h），
  不做投机实现。scan 产出句柄，不物化。
- 语义边界：value 原子整体替换；无 partial write。

### 10g. chronicle 回归纯语义层

blob 机械层（chunk/recipe/上限）整体删除；`blob/<sha256> -> 整值`
（stage 时边写边哈希，单遍无 TOCTOU；dedup 命中丢弃 staged——drop 即弃，
孤儿走 GC）。tree 对象同样直存为 value。内容寻址保留为身份语义。

### 10h. 范围与非目标

- 文件系统要求：POSIX + hard link（ext4/xfs/btrfs/APFS）。vfat/exFAT 出局
  （无 link(2)，CAS 原语不存在）。SD/microSD 以格式化为合格文件系统支持。
  2GB cap 依据：GC 整文件回收粒度、擦除块友好、元数据有界。
- 非目标：引擎级 dedup；partial write；跨介质放置；分布式复制；
  合并策略之外的细粒度 vlog 重写；PB 级读者租约/惰性 vlog fd（fd 包络
  见 10f，当前需求内 eager 模型最简且够）。空间放大在合并策略下几何有界。
