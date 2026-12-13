// LLVM BOLT 软件数据预取插入设计文档
// 编译：typst compile design_document.typ

#set document(
  title: "LLVM BOLT 软件数据预取设计文档",
  keywords: ("LLVM", "BOLT", "prefetch", "gather", "软件数据预取"),
)

#set page(
  paper: "a4",
  margin: (x: 2.4cm, y: 2.2cm),
  number-align: center,
  numbering: "1",
)

#set text(
  font: ("Noto Serif CJK SC", "Liberation Serif"),
  size: 10.5pt,
  lang: "zh",
  region: "cn",
)

#set par(justify: true, leading: 0.85em, spacing: 1.15em)

#show raw: set text(font: ("Noto Sans Mono CJK SC", "DejaVu Sans Mono"), size: 0.88em)
#show raw.where(block: true): set block(
  fill: luma(248),
  stroke: 0.4pt + luma(200),
  inset: 8pt,
  radius: 2pt,
  width: 100%,
)

#set heading(numbering: "1.1.1")
#show heading: set text(font: ("Noto Sans CJK SC", "Liberation Sans"), weight: "bold")
#show heading: set block(above: 1.6em, below: 0.9em)
#show heading.where(level: 1): set text(size: 16pt)
#show heading.where(level: 2): set text(size: 13pt)
#show heading.where(level: 3): set text(size: 11.5pt)
#show heading.where(level: 4): set text(size: 10.5pt)

#set table(
  stroke: 0.35pt + luma(185),
  inset: (x: 5pt, y: 3.5pt),
  align: left,
  fill: (_, y) => if y == 0 { luma(242) },
)
#show table: set text(size: 9.5pt)
#show table.cell.where(y: 0): set text(weight: "bold")
#show figure.where(kind: table): set figure.caption(position: top)

#set figure(gap: 10pt)
#show figure.caption: set text(size: 9pt)
#show figure.caption: set par(justify: false)

#align(center + horizon)[
  #v(2em)
  #text(size: 22pt, weight: "bold", font: ("Noto Sans CJK SC", "Liberation Sans"))[
    BOLT 软件数据预取设计文档
  ]
  #v(1.2em)
  #text(size: 10pt, fill: luma(110))[基于 `llvmorg-23.1.5` · BOLT 优化 pass]
]

#pagebreak()

#outline(title: [目录], depth: 3, indent: auto)
#show outline.entry: set block(above: 0.55em, below: 0pt)
#pagebreak()

#text(size: 16pt, weight: "bold", font: ("Noto Sans CJK SC", "Liberation Sans"))[说明]

本文描述在 `llvmorg-23.1.5` 的 LLVM BOLT 中新增的一个优化 pass：为热循环中的*间接聚集访问（gather load）*插入软件数据预取指令。该优化在主线 BOLT 中不存在，由命令行选项控制。

该实现仅适用于 X86 平台。全文统一使用三个二进制名称：

#table(
  columns: (auto, 1fr),
  table.header([名称], [含义]),
  [`raw`], [`-O2` 原始二进制，未经过 BOLT],
  [`OB`（original BOLT）], [只做主线代码布局：`--reorder-blocks=ext-tsp --reorder-functions=hfsort -split-functions`],
  [`PF`（BOLT+prefetch）], [同一次 BOLT 调用再加 `--prefetch-insertion=hot --prefetch-distance=8`],
)

表中的百分比均为相对 `OB` 的变化，负数表示更快。

= 数据预取设计

== 问题描述

=== BOLT 主线只优化代码

BOLT 是 post-link 优化器，主线的优化围绕代码布局和代码结构：基本块/函数重排（ext-TSP、hfsort）、函数 split、ICF、tail duplication、loop inversion、常量岛、PLT 优化等。它们降低取指和分支侧的开销（i-cache、BTB、分支预测），不改变程序的数据访问行为。

在 `llvmorg-23.1.5` 的上游导入版本中，BOLT 不执行软件数据预取。受数据 cache miss 限制的程序难以从中受益。

=== gather 访问的地址依赖链

典型模式是索引数组：

```c
for (i = 0; i < n; ++i) {
  j = index[i];      /* source load：地址 = base + i*4，规则，硬件可以预取 */
  sum += data[j];    /* gather load：地址由 index[i] 的内容决定 */
}
```

`data[j]` 的地址依赖一条数据依赖链，即先 load `index[i]`，以其值计算地址，最后 load `data[j]`。

由此产生两个后果：

+ 硬件 stride 预取器只跟踪地址的算术规律，无法根据 load 读出的值预测下一个地址；
+ 乱序核也不能提前发起第 `i+D` 次访问，因为第 `i+D` 次的地址要等第 `i+D` 次`index` 的值。

这类访问几乎每次都要暴露一次 L2/L3/DRAM 的完整延迟。图遍历、稀疏矩阵的行/列索引、哈希表与索引表查找、粒子方法的邻居表、数据库的间接元组访问都属于这一类。

=== 为什么放在 post-link 层

将插入点置于 post-link 层而非修改编译器，有三个直接理由：

+ *跨语言、跨编译器*：优化对象是机器码和 profile，源码语言、编译器版本、内联决策都不影响。`nab`（C + OpenMP）、`vpr`（C/C++）与 `graph500` 均由同一套实现处理。
+ *有真实的 profile 与 CFG*：BOLT 已经能从 instrumentation 或 `perf` 得到分支profile，并能构造 dominator tree、loop info、liveness。这些信息正是判断循环是否为热循环、插入点处有哪些寄存器空闲、source load 是否支配 gather所需的信息。
+ *与其他 BOLT 优化协同*：插入的指令随基本块一同参与后续重排、split 与跳转修复，无需额外维护布局信息。

=== 与编译器已有预取的差别

LLVM 的 `LoopDataPrefetch` 和 GCC 的 `-fprefetch-loop-arrays` 只处理仿射/等步长地址，对 `data[index[i]]` 这种地址由 load 读出的值决定的访问不会插入预取。以一个最小用例实测（统计汇编中的 `prefetch` 指令条数）：

#table(
  columns: (auto, auto, 1fr),
  table.header([编译器], [prefetch 指令数], [说明]),
  [`clang -O3 -march=native`], [0], [完全不预取],
  [`gcc -O3 -march=native`], [0], [完全不预取],
  [`gcc -O3 -fprefetch-loop-arrays -march=native`],
  [1],
  [`prefetcht0 224(%rax)`，预取的是顺序的 `index` 数组，不是 gather 数组],
)

编译器能预取规则的 source load，但没有预取真正随机的 gather load。这是本 pass 的工作范围。

== 优化设计

=== 术语与总体思路

#table(
  columns: (auto, 1fr),
  table.header([术语], [定义]),
  [source load], [地址由循环归纳变量线性决定的普通 load，例如 `j = index[i]`],
  [gather access], [地址的变量部分就是某个 source load 产出的值的访存，例如 `data[j]`],
  [预取距离 `D`], [以迭代为单位；字节偏移为 `D × step`],
  [插入点], [source load 之后、同一基本块内的位置],
)

对第 `i` 次迭代，pass 复制 source load 的地址计算，但把归纳变量前移 `D·step`，读出第 `i+D` 次迭代的索引值，再对 gather 地址发一条 `PREFETCHT0`。这样第 `i+D`次迭代真正执行 gather 时，cache line 已经在 L1/L2 中。

=== 候选判定流水线

判定按自顶向下的顺序逐级过滤：任一步不满足仅跳过该候选，不报错，也不修改程序。未命中任何候选的函数在输出中逐字节不变（见 1.4.6）。

*(1) 函数级*

#table(
  columns: (auto, 1fr),
  table.header([条件], [依据]),
  [`BF.hasValidProfile()`], [无 profile 则无法确定循环热度],
  [`BF.size() != 0`、`!BF.isIgnored()`], [空函数或被忽略的函数不处理],
  [`!BF.hasEHRanges()`], [pass 不更新 LSDA/CFI 元数据],
  [`BF.isSimple()`], [有 jump table、多入口或无法静态建模的 CFG 时，dominator 与 liveness 不可靠],
  [target 支持], [`BC.isX86()` 且 `MIB->supportsDataPrefetch()`],
)

*(2) 循环级*

`isHotLoop()` 以 branch profile 的 back-edge 计数作为唯一热度指标：

```cpp
if (Loop.TotalBackEdgeCount == BinaryBasicBlock::COUNT_NO_PROFILE)
  return false;
return Loop.TotalBackEdgeCount >= opts::PrefetchMinCount;    // 默认 1000
```

`collectLoops()` 递归收集嵌套循环，按 back-edge 计数降序处理，因此内层循环先被分析；每个基本块只分析一次（`DenseSet<BinaryBasicBlock *> Analyzed`），上下文为包含该基本块的最热循环。`--prefetch-nested-loops=false` 恢复为仅分析顶层循环的行为。

嵌套循环在真实代码中很重要：真正访问内存的循环常常是内层循环，而父循环只执行少数几次、没有 back-edge 计数。若仅分析顶层循环，整个函数将被跳过。

*(3) source load*

一条 load 成为 source load 需同时满足以下条件：

+ `isPlainLoad()`：`mayLoad() && !mayStore()`，至少 2 个 prime operand，operand 0是寄存器，助记符以 `MOV` 开头（保证 operand 0 是唯一输出，`movslq` 这类符号扩展load 也算）；
+ 地址里有一个归纳变量：所有写它的指令都是同一正步长的 `add/sub/inc/dec/lea`（允许多个 writer，例如多条提前退出路径上各有一个 `inc`）；
+ 该归纳变量是地址中唯一的变量部分，另一个寄存器在循环内不变；
+ 归纳变量在插入点处仍是本次迭代的取值：插入块支配所有 writer 块；同一基本块内时，writer 位于 source load 之后；
+ 循环有单义上界：终止条件分支恰好有一个后继在循环内，compare 是 terminator 前最后一条非 pseudo 指令，上界是立即数或循环不变量寄存器；多个出口测试的上界必须一致，否则不予处理；
+ 指针式 `p != end` 也支持，此时将 `end` 视为严格上界。

`getLoopUpperBound()` 把上界测试归一化为循环体路径上成立的不等式，支持`IV < B`、`IV <= B`、`IV > B`、`IV >= B` 与指针式 `p != end`。

*(4) gather access*

对循环内每条满足 `mayLoad()` 且非 pseudo 的指令：

+ 必须在 source load 之后执行（同块位置更后，或所在块被 source 块支配）；
+ 地址的变量部分必须等于 source load 产出的值，只识别两种形式：
  + *直接形式*：loaded value 直接为（带 scale 的）index，或为不含 index 的 base；
  + *LEA 物化形式*（`--prefetch-indirect-index`，默认开）：`lea (...,%v,scale),%tmp; mov (%tmp),%dst`，LEA 必须位于本块，且 `%tmp` 的最后一次定义即该 LEA；
+ *值相同但寄存器名可以不同*：`movl (%i),%ecx` 零扩展到 `%rcx`，因此 64 位地址寄存器与 32 位 load 目标视为同一值（`isSameValue`）；8/16 位子寄存器不予接受，因为其高位未清零；
+ *地址去重*：同一基本块中相同 `(index, base, scale, disp)` 的多次访问仅发一条 prefetch；
+ `profile` 模式额外要求该指令在内存 profile 中有采样（`--prefetch-min-mem-count`）。

*(5) 资源判定*

+ flags 在插入点处必须已死亡（插入序列中的 `cmp` 会写 flags）；
+ 需要至少 1 个空闲通用寄存器：`getLiveOut()` 取补集，与 GP 寄存器取交集，经 `removeNonScavengeableRegs()` 去除 RSP/RBP 等不可分配寄存器，再排除归纳变量与 source load 目标；
+ `--prefetch-max-per-source/block/function` 三个上限。

=== 变换与安全不变式

对每个命中且至少有一个 gather 的 source load，紧随其后插入：

```text
  lea     D*step(IV), %index     # 第 i+D 次迭代的候选下标
  cmp     Bound, %index
  cmovae  IV, %index             # 越界则退回当前（合法）下标
  mov     src[..., %index], %val # 复制 source load
  prefetcht0 gather[..., %val]   # 每个 gather 一条
```

安全性由三条不变式保证：

+ *预取本身不会出错*：`PREFETCHT0` 是 hint，不产生异常、不改架构状态。
+ *复制的 load 不会越界*：`cmovae` 在 `%index >= Bound`（无符号比较）时把`%index` 换回当前 IV；这时复制出的 load 与本次迭代的 source load 地址完全相同，必然合法。未触发 clamp 时必有 `%index < Bound`：严格上界（`IV < Bound`）下`Bound` 是第一个不在循环内的下标，非严格上界（`IV <= Bound`）下 `Bound` 本身仍在循环内——两种情况候选下标都落在循环会访问的范围内。对非严格上界，保守地在 `== Bound` 处停止，只损失一条预取。
+ *不会破坏活跃值*：仅当 flags 与所用 scratch 寄存器在插入点之后都死亡（BOLT liveness）时才发射序列；`lea` 实现加法因此不写 flags，`cmp` 写的是已死的 flags。

对不满足任一条的循环，pass 不做任何修改。这是开启选项也不产生回退的结构性保证。

=== 两种寄存器分配与 index 共享

+ *双寄存器*（默认）：`%index` 存前移后的下标、`%val` 存提前读出的值，两者分开，允许同一基本块的后续 source load 复用 `%index`。
+ *单寄存器*：只有一个空闲寄存器时，复制的 load 直接覆盖 `%index`（它被这条 load消费后不再需要）。序列仍然是 5 条指令，但每个 source load 都要重算一次`lea/cmp/cmov`，无法共享 index。

#v(0.5em)

`packed edge` 结构（`v0 = IJ[k].v0; v1 = IJ[k].v1`）是 index 共享的典型场景。共享条件：

+ 同一归纳变量、步长、上界；
+ 两条 source load 之间没有其他指令写 `%index`；
+ `%index` 在第二个 source load 之后已死亡；
+ 至少还有第二个空闲寄存器存 `%val`；
+ `%index` 本身在 scratch 集合中。

满足条件时，第二个 source load 只插入 `mov src2[%index], %val` 和 prefetch，省去 `lea/cmp/cmov` 三条指令。lit 测试 `prefetch-insertion-multi.s` 覆盖这条路径。

=== 两阶段：先规划、后插入

所有匹配结果先收集到 `SmallVector<InsertionPlan, 16> Plans`，最后统一插入。原因是插入指令会使 liveness 使用的程序点失效，而程序点由 `InstructionRef` 索引，所以规划阶段必须保持 CFG 不变。应用时按 `(BB, 递减 SrcPos)` 排序，保证同一基本块内在某个 source load 之后插入不会导致更靠前的 source load 的位置索引失效。

=== 限流与优先级

+ `--prefetch-max-per-source`（默认 2）限制单个 source load 发出的预取条数，超出时按 gather 所在基本块的执行次数降序保留最热的预取；
+ `--prefetch-max-per-block`（默认 4）限制每个基本块处理几个 source load；
+ `--prefetch-max-per-function`（默认 8）为每个函数的硬上限。

当前没有基于 miss rate 或代价模型的判断（见 1.6）。

=== 选项

#table(
  columns: (auto, 4.6em, 1fr),
  table.header([选项], [默认], [含义]),
  [`--prefetch-insertion=<none\|hot\|profile>`],
  [`none`],
  [`none` 关闭（pass 不注册）；`hot` 使用 branch profile 选择热循环；`profile` 额外要求 gather 在内存 profile 中被观察到],

  [`--prefetch-distance=<uint>`], [8], [提前的迭代数，字节偏移 `D·step`],
  [`--prefetch-min-count=<uint>`], [1000], [循环 back-edge 计数下限],
  [`--prefetch-min-mem-count=<uint>`], [1], [`profile` 模式下 gather 的最小内存采样数],
  [`--prefetch-max-per-source=<uint>`], [2], [每个 source load 最多几条预取],
  [`--prefetch-max-per-block=<uint>`], [4], [每个基本块最多几个 source load],
  [`--prefetch-max-per-function=<uint>`], [8], [每个函数最多几条预取],
  [`--prefetch-nested-loops=<bool>`], [true], [是否考虑嵌套循环],
  [`--prefetch-indirect-index=<bool>`], [true], [是否处理 LEA 物化的地址],
  [`-print-prefetch`], [off], [打印被修改过的函数（hidden）],
)

保守组合（消融基线）：

```bash
--prefetch-max-per-block=1 --prefetch-indirect-index=false \
--prefetch-nested-loops=false
```

`hot` 模式使用分支 profile 选择热循环。`profile` 模式额外要求每个 gather load 在BOLT 内存 profile 中有采样（由 `perf2bolt` 从包含 `mem-loads` 事件的 `perf.data`生成），将变换限制在 profiled run 中确实访问过内存的 load 上。有内存 profile 时推荐使用该模式。

典型调用：

```bash
llvm-bolt ./app -data app.fdata -o app.bolt \
  --reorder-blocks=ext-tsp --reorder-functions=hfsort -split-functions \
  --prefetch-insertion=hot --prefetch-distance=8
```

== 实现细节

=== 文件清单

#table(
  columns: (auto, 1fr),
  table.header([文件], [作用]),
  [`bolt/lib/Passes/PrefetchInsertion.cpp`], [pass 主体：选项、判定、规划、插入],
  [`bolt/include/bolt/Passes/PrefetchInsertion.h`], [类声明与设计契约],
  [`bolt/lib/Target/X86/X86MCPlusBuilder.cpp`], [8 个 target 接口的 X86 实现],
  [`bolt/include/bolt/Core/MCPlusBuilder.h`], [8 个 target 无关虚函数],
  [`bolt/include/bolt/Utils/CommandLineOpts.h`], [`enum PrefetchInsertionKind`],
  [`bolt/lib/Rewrite/BinaryPassManager.cpp`], [注册 pass 与位置],
  [`bolt/lib/Passes/CMakeLists.txt`], [加入 `LLVMBOLTPasses`],
  [`bolt/docs/PrefetchInsertion.md`], [pass 用户文档],
  [`bolt/docs/CommandLineArgumentReference.md`], [选项参考],
  [`bolt/docs/index.rst`], [文档索引],
  [`bolt/test/X86/prefetch-insertion{,-multi,-nested,-subreg}.s`], [4 个 lit 测试],
  [`docker/**`], [镜像、脚本、README],
)

=== target 无关接口（`MCPlusBuilder`）

X86 编码知识被隔离在 target 层的 8 个虚函数中（默认返回 `false` 或`llvm_unreachable`）：

#table(
  columns: (auto, 1fr),
  table.header([接口], [作用]),
  [`supportsDataPrefetch()`], [该 target 是否支持数据预取],
  [`createPrefetchFromLoad(Prefetch, LoadInst, Reg)`],
  [复制一条 load 的 memory operand，opcode 替换为 prefetch，并将地址中的变量寄存器替换为 `Reg`],

  [`replaceMemOperandVariableReg(Inst, Reg)`], [复制 source load 时改写同一个变量寄存器],
  [`getInductionStep(Inst, Reg, Step)`], [识别 `inc/dec/add imm/sub imm/lea disp(Reg),Reg`，输出步长],
  [`createAddImmNoFlags(Inst, Dst, Src, Imm)`], [`Dst = Src + Imm` 且不写 flags],
  [`createCompare(Inst, A, B, IsImm, Imm)`], [生成 `cmp`],
  [`createCondMoveAboveEqual(Inst, Dst, Src)`], [`if (Dst >= Src) Dst = Src`（`cmovae`）],
  [`getLoopUpperBound(Cmp, Branch, IVReg, ExitsOnTrue, BoundReg, BoundImm, IsStrict)`],
  [解析一个出口测试，给出循环体路径上成立的上界],
)

=== X86 实现要点

+ `createPrefetchFromLoad()`：`getMemoryOperandNo()` 定位 memory operand，复制`X86::AddrNumOperands` 个 operand，opcode 替换为 `X86::PREFETCHT0`，再改写 index（若存在）或 base。*复制 operand 而不是重拼地址*，因此 disp、scale、segment、relocation 全部保持原样。
+ `createAddImmNoFlags()`：用 `lea imm(Reg),Dst`，避免 `add` 破坏 flags 活跃性判定。
+ `createCondMoveAboveEqual()`：`CMOV64rr` + `COND_AE`（无符号 ≥）。
+ `getLoopUpperBound()`：解析 `CMP{64,32}{rr,ri8,ri32}`，用 `getCondCode()` 取条件码，用 `ExitsOnTrue` 转为循环体路径上成立的条件（必要时取反），再映射：

#table(
  columns: (auto, auto, auto),
  table.header([循环体条件], [语义], [严格性]),
  [`E` / `NE`], [指针式 `p != end`], [严格 `<`],
  [`B` / `L`（IV 在左）], [`IV < Bound`], [严格],
  [`BE` / `LE`（IV 在左）], [`IV <= Bound`], [非严格],
  [`A` / `G`（IV 在右）], [`IV > Bound`], [严格（上界按 `Bound+1` 处理）],
  [`AE` / `GE`（IV 在右）], [`IV >= Bound`], [非严格],
)

生成的 `lea/cmp/cmov` 使用 64 位形式；source load 可以是 32 位（`movl`），因为32 位 load 会零扩展到 64 位地址寄存器。8/16 位子寄存器不参与匹配。

=== pass 注册位置

```cpp
extern cl::opt<PrefetchInsertionKind> PrefetchInsertionMode;   // 定义在 PrefetchInsertion.cpp
extern cl::opt<bool> PrintPrefetch;

Manager.registerPass(
    std::make_unique<PrefetchInsertion>(opts::PrintPrefetch),
    opts::PrefetchInsertionMode != opts::PF_None);
```

该 pass 注册在 `Inliner` 之后、第二次 `IdenticalCodeFolding` 之前，即`ReorderBasicBlocks`、`EliminateUnreachableBlocks`、`SplitFunctions`、`LoopInversionPass`、`TailDuplication` 之前运行。含义：

+ 在 inline 之后运行，可覆盖被内联引入的 gather 循环；
+ 在布局、split 与循环规范化之前运行，此时 CFG 尚未变换，dominator 与 liveness 最为可靠；
+ 插入的指令随基本块一同参与后续重排，无需额外修正跳转表或偏移。

`--prefetch-insertion=none` 时 pass 不注册，因此在关闭状态下不会产生任何额外的分析开销。开启时，pass 会为有 profile 的函数构造 call graph、RegAnalysis 和循环分析；这部分只增加 BOLT 自身的优化时间，不改变生成代码的语义。

=== 诊断与测试

+ `BOLT-INFO: prefetch insertion: inserted N prefetch(es) in M function(s)`（`N>0` 或 `-v=1` 时打印），脚本据此读取计数；
+ 逐条决策日志：`-debug-only=prefetch`（`DEBUG_TYPE "prefetch"`）；
+ `-print-prefetch` 打印被修改过的函数（`BinaryFunctionPass::shouldPrint` + `Modified`集合）。

4 个 lit 测试分别验证一条设计点：

#table(
  columns: (auto, 1fr),
  table.header([测试], [验证内容]),
  [`prefetch-insertion.s`],
  [热 gather 循环插入 1 条；`none` 时不插入；`leaq/cmpq/cmovaeq/movq/prefetcht0` 序列形状；`profile` 模式无内存 profile 时不插],

  [`prefetch-insertion-multi.s`],
  [同一基本块内两个 source load 共享一次 index 计算；`--prefetch-indirect-index=false` 时只处理直接索引形式],

  [`prefetch-insertion-nested.s`],
  [热内层循环位于仅执行两次的外层循环中，仍能命中；`--prefetch-nested-loops=false` 时不命中],

  [`prefetch-insertion-subreg.s`], [`movl` 零扩展到 64 位地址寄存器视为同一值],
)

两组测试全部通过：

```console
$ llvm-lit -q bolt/test/X86/prefetch-insertion*.s
-- Testing: 4 tests, 4 workers --
Total Discovered Tests: 4

$ llvm-lit -q bolt/test/X86
-- Testing: 357 tests, 64 workers --
Total Discovered Tests: 357
```

=== 构建

patch 以 `llvmorg-23.1.5` 为 base。在 `llvmorg-23.1.5` 根目录应用patch 后构建：

```bash
git apply patch/prefetch-insertion.patch
cmake -G Ninja -S llvm -B build \
  -DLLVM_ENABLE_PROJECTS=bolt -DLLVM_TARGETS_TO_BUILD=X86 \
  -DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_ASSERTIONS=ON \
  -DBOLT_ENABLE_RUNTIME=ON
ninja -C build llvm-bolt perf2bolt merge-fdata
```

Docker 镜像内使用同样的配置，只构建 X86 与 bolt 项目，详见第 2 节。

== 实验验证

=== 环境与方法

硬件环境：

#table(
  columns: (auto, 1fr),
  table.header([硬件], [配置]),
  [CPU], [2 × Intel Xeon Gold 6326（32 核/64 线程）],
  [Cache], [24 MB L3/socket],
)

软件环境：

#table(
  columns: (auto, 1fr),
  table.header([软件], [配置]),
  [操作系统], [Ubuntu 24.04],
  [编译器], [gcc 13.3.0],
  [构建选项], [`-O2`，链接加 `-Wl,-q`；`vpr` 的构建差异见 1.4.2],
  [BOLT], [本 patch 构建的 `llvm-bolt`],
)

测量方法：

在 test 数据集上采集一次，test/train 共用。每轮将 raw / OB / PF 连续各执行一次（交错进行），`taskset` 绑核，`OMP_NUM_THREADS=1`，每个数据集取 5 轮的中位数。

=== 负载、插入与代码变化

#table(
  columns: (auto, auto, 1fr),
  table.header([workload], [构建], [用途]),
  [`854.graph500_s`], [`-O2 -fopenmp`], [图生成、BFS、Floyd-Warshall],
  [`816.nab_s`], [`-O2 -fopenmp`], [分子动力学],
  [`782.lbm_r`], [`-O2`], [3D 格子 Boltzmann（流式 stencil）],
  [`734.vpr_r`], [`-O2`], [FPGA 布局布线],
)

prefetch 插入总览：

#table(
  columns: (auto, auto, auto, auto),
  align: (left, right, right, left),
  table.header([workload], [test], [train], [`.text` 与 OB 相同]),
  [`854.graph500_s`], [6], [6], [否],
  [`816.nab_s`], [6], [6], [否],
  [`782.lbm_r`], [0], [0], [是],
  [`734.vpr_r`], [43], [43], [否],
)

`graph500` 的 6 条预取集中在两个 BFS 相关函数；`nab` 的 6 条都在 `ebond`；`vpr` 的43 条分散在多个函数。`lbm` 未匹配到 source-load/gather 结构，插入数为 0。

=== 端到端结果

#figure(
  image("assets/fig-e2e.png", width: 92%),
  caption: [端到端耗时],
)

#table(
  columns: (auto, auto, auto, auto, auto, auto, auto),
  align: (left, left, right, right, right, right, right),
  table.header([workload], [data set], [raw], [OB], [PF], [vs raw], [vs OB]),
  [`854.graph500_s`], [test], [5.251], [5.242], [5.061], [−3.62\%], [*−3.45\%*],
  [`854.graph500_s`], [train], [48.710], [47.238], [46.386], [−4.77\%], [*−1.80\%*],
  [`816.nab_s`], [test], [1.182], [1.174], [1.173], [−0.76\%], [−0.09\%],
  [`816.nab_s`], [train], [74.380], [74.530], [74.588], [+0.28\%], [+0.08\%],
  [`782.lbm_r`], [test], [4.468], [4.464], [4.469], [+0.02\%], [+0.11\%],
  [`782.lbm_r`], [train], [43.214], [42.991], [43.045], [−0.39\%], [+0.13\%],
  [`734.vpr_r`], [test], [17.898], [17.795], [17.792], [−0.59\%], [−0.02\%],
  [`734.vpr_r`], [train], [42.523], [42.238], [41.940], [−1.37\%], [−0.71\%],
)

`854.graph500_s` 是唯一有稳定收益的负载：test −3.45\%，train −1.80\%。train 的图更大、单次运行更长；收益低于 test，可能与 BFS 在总时间中的占比及内存系统有关。

`816.nab_s` 插入 6 条，但 test/train 分别是 −0.09\% 和 +0.08\%，没有可测收益。
`782.lbm_r` 插入 0 条。test/train 的 +0.11\% / +0.13\% 是两个代码相同的二进制之间的计时噪声；1.4.6 通过逐 section 比较证明代码未发生变化。
`734.vpr_r` 插入 43 条，test −0.02\%、train −0.71\%。这说明模式命中并不意味着必然获得性能提升。

=== 插入的代码

`verify_bfs_tree._omp_fn.0` 的内层循环（`-print-prefetch` 输出，`bfs_test.bin` 的边表，`IJ[k].v0/v1` 各取一次）：

```text
  movq     (%rcx), %rax           # v0 = IJ[k].v0
  leaq     0x80(%rcx), %rdi       # 候选 index：8 条边 = 0x80 字节之后
  cmpq     %rsi, %rdi
  cmovaeq  %rcx, %rdi             # 越界则退回当前 index
  movq     (%rdi), %rdx           # v0' = IJ[k+8].v0
  prefetcht0 (%r12,%rdx,8)        # 预取 bfs_tree[v0']
  prefetcht0 (%r8,%rdx,8)         # 预取 level[v0']
  movq     0x8(%rcx), %rdx        # v1 = IJ[k].v1
  leaq     0x80(%rcx), %rdi
  cmpq     %rsi, %rdi
  cmovaeq  %rcx, %rdi
  movq     0x8(%rdi), %rdi        # v1' = IJ[k+8].v1
  prefetcht0 (%r12,%rdi,8)        # 预取 bfs_tree[v1']
  prefetcht0 (%r8,%rdi,8)         # 预取 level[v1']
```

该序列体现了设计中的全部要素：`D·step` 的 `lea`、clamp 用的 `cmp`+`cmovae`、复制的source load，以及一个 source load 为两条 prefetch 提供输入（`bfs_tree` 与 `level` 共用 `v0'`）。`setup_deg_off._omp_fn.0` 的 2 条预取形状相同（`leaq 0x80(%rdx)`、`prefetcht0 (%r15)`）。

=== 功能正确性

+ `check.sh` 对 4 个负载 × test/train 比较三个变体的输出：`graph500` 比较 `prep.out`、`bfs.out`、`apsp.out`、`verify.out`（以及 `dist.bin`），`nab`/`lbm`/`vpr` 比较各自的输出；结果全部一致。
+ `854.graph500_s` 自带校验：`verify_bfs_tree` 校验 BFS 树的合法性，`verify` 阶段把Floyd-Warshall 结果与 Dijkstra 参考结果比对。
+ BOLT 测试套件：本 pass 的 4 个 lit 测试通过；全量 X86 套件 357 个测试通过。
+ 受控微基准在三个工作集、两个预取距离下都打印相同的 checksum，说明 clamp 逻辑没有改变计算结果。

=== 条件不满足时的零回退实测

对未命中模式的 `782.lbm_r`，将 PF 与 OB 逐 section 比较（`design_document/scripts/identical_sections.py`，直接按 ELF section 头读取字节）：

```console
$ python3 design_document/scripts/identical_sections.py \
    tmp/cwork/lbm/test.obolt tmp/cwork/lbm/test.prefetch
36 sections byte identical
  differs: .note.bolt_info
1 sections differ
```

#table(
  columns: (auto, auto, auto),
  align: (left, right, left),
  table.header([workload / 数据集], [相同 section 数], [不同的 section]),
  [`782.lbm_r` test], [36], [仅 `.note.bolt_info`],
  [`782.lbm_r` train], [36], [仅 `.note.bolt_info`],
)

`.note.bolt_info` 记录的是本次 BOLT 调用的命令行（含 `--prefetch-insertion=hot`），与优化本身无关。除此之外所有 section（含 `.text`、`.rodata`、`.data`、符号与重定位）逐字节相同。因此：

+ 对这类负载，开启选项后的二进制在语义和代码上都与 OB 完全相同，不可能带来功能或性能回退；
+ 其依据并非插入条数较少，而是逐字节一致，可由脚本机械验证。

受控微基准中，PF 的 checksum 与 OB 也相同，说明 clamp 逻辑未改变访问范围。

=== 受控微基准：预取失效时的代价

SPEC 负载只能给出有效与无效两个数据点。为分离出「预取生效但无收益」这一情形，另外设计了一个仅以工作集大小为变量的受控实验（`design_document/scripts/microbench.py`）：单个 gather 循环（`sum += data[index[i]]`，index 200 万条、每次执行 8 遍，即每次 1600 万次 gather），`data` 分别为 2 MiB / 32 MiB / 128 MiB。

#figure(
  image("assets/fig-microbench.png", width: 92%),
  caption: [微基准],
)

#table(
  columns: (auto, auto, auto, auto),
  align: (left, right, right, right),
  table.header([`data` 工作集], [OB (ns/gather)], [D=8], [D=16]),
  [2 MiB（L3 驻留）], [2.35], [2.59 (+10.3\%)], [2.41 (+2.9\%)],
  [32 MiB（超过 L3）], [8.96], [10.71 (*+19.6\%*)], [9.24 (+3.2\%)],
  [128 MiB（DRAM）], [10.77], [11.61 (*+7.8\%*)], [10.89 (+1.1\%)],
)

D=8 在 32 MiB 与 128 MiB 上各有 7/9 轮慢于 OB。2 MiB 一档的偏慢没有得到计数器的支持，见下。

D=8 相对 OB 的计数器（2 次运行的中位数）：

#table(
  columns: (auto, auto, auto),
  align: (left, right, right),
  table.header([指标], [32 MiB], [128 MiB]),
  [cycles], [+10.1\%], [+6.9\%],
  [instructions], [*+43.2\%*], [*+22.1\%*],
  [LLC-load-misses], [*−90.7\%*（12.75M 降至 1.19M）], [*−87.3\%*（15.13M 降至 1.92M）],
  [IPC], [0.312 升至 0.406], [0.495 升至 0.565],
)

结论：在这两档上，预取确实消除了约 87\%–91\% 的 LLC miss，但程序性能反而下降。原因是该循环体只有 6 条指令、每次迭代只有 1 个 gather：乱序核已用较高的 MLP 掩盖了缺失延迟，而预取使访存请求数翻倍（每次迭代多一个 L3/DRAM 请求）、指令数增加 22\%（128 MiB）与 43\%（32 MiB），因此运行时间上升。

2 MiB 一档未计入上述机制分析：该档计时偏慢 10.3\%，而同一归档的计数器给出 cycles −7.7\%（165.9M 降至 153.2M）、LLC miss 仅 −45\%，两者符号相反。现有数据无法区分是频率差异还是运行点差异（`perf stat` 未记录 elapsed time 与频率），因此该档只作为「L3 驻留时预取不带来收益」的计时观察保留。

D=16 在三档工作集上的伤害都小于 D=8，本文未单独测量其原因。

本实验只有一个自变量（工作集），三个点的计时都没有出现收益，也没有任何一点越过边界。因此它确立的是*预取失效时的代价与其机制*，不确立判据本身。判据（「缺失表现为暴露延迟、而非已被 MLP 或带宽饱和」）由这里单 gather 的短循环体与 `854.graph500_s` 的 BFS（每次迭代 4 个独立 gather，外加比较、分支与校验工作）的对照提出，目前只有这两个样本方向相反，尚未做「固定工作集、只改每迭代 gather 数」的实验来验证。能确定的是工作集大小本身不是充分条件：本实验的 32 MiB 与 128 MiB 都变慢，而 `graph500` 的 8 MB / 32 MB 都变快。

微基准为 9 轮中位数。

== 对何种负载有效、对何种负载无效

=== 有效

满足全部条件的负载：

+ 热循环（back-edge ≥ 1000）中的地址为 `data[index[i]]` 形式，且 `index` 的地址是归纳变量的线性函数（编译器处理 `uint32_t`/`int` 索引数组的典型形态）；
+ gather 的缺失是*暴露延迟*：每次迭代有若干独立 gather 加一些后续依赖工作（比较、分支、累加），使乱序核无法靠 MLP 完全覆盖延迟；
+ 数组规模使 gather 主要命中 L2/L3（预取把 L3 命中变成 L1/L2 命中），或者至少不是DRAM 带宽饱和。

实测：`854.graph500_s` 是当前 4 个负载中唯一具有稳定收益的：`verify_bfs_tree` 与`setup_deg_off` 共插入 6 条，端到端 test *−3.45\%*、train *−1.80\%*（相对 OB）。BFS 内层循环每次迭代有 4 个独立 gather（`bfs_tree[v0]`、`level[v0]`、`bfs_tree[v1]`、`level[v1]`），source load 与 gather 之间有稳定的地址依赖链，预取提前一个距离后，gather 的 L2/L3 命中延迟被部分隐藏。

预期同样有效（同类模式，本实验未覆盖）：图遍历/图校验的邻接表 gather、大哈希表与索引表探测、稀疏矩阵乘的列索引 gather、粒子方法的邻居表 gather（但见 1.5.2 的 `nab`反例）。

=== 无效（不命中模式，或命中但无收益）

#table(
  columns: (0.85fr, 1fr, 1fr, 1.55fr),
  table.header([负载类型], [实例], [表现], [原因]),
  [流式 stencil / 连续访问], [`782.lbm_r`], [0 条插入，`.text` 与 OB 相同], [地址是规则的，硬件预取器已经处理],
  [命中了模式但 gather 延迟没有落在关键路径上],
  [`816.nab_s`],
  [6 条插入，−0.09\% / +0.08\%],
  [计算与访存有较多重叠，提前一个距离没有带来可测收益],

  [命中模式但没有形成关键路径收益],
  [`734.vpr_r`],
  [43 条插入，−0.02\% / −0.71\%],
  [插入分布在多个函数，未形成稳定的关键路径收益；具体原因未单独测量],

  [单 gather、极短循环体],
  [受控微基准（32/128 MiB）],
  [1 条插入，D=8 时 *+7.8\% ~ +19.6\%*],
  [乱序核已用高 MLP 覆盖延迟；预取使请求数翻倍、指令数增加 22\%–43\%],

  [指针追逐 `p = tree[p]`], [—], [不命中], [下一次地址依赖上一次 load 的数据，无法用固定距离提前],
  [bitmap 探测 `bitmap[v>>6]`、原子 RMW `fetch_add(&xoff[v])`],
  [`854.graph500_s` 热循环中存在],
  [不命中],
  [这些热循环里的实际地址形式含移位/位运算或多条 IV 组合，不满足 source-load/gather 的地址匹配],

  [计算受限 / 前端受限], [`854.graph500_s` 的 `apsp`], [0 条], [无 gather，pass 不做处理],
  [无 profile 的二进制], [—], [0 条], [pass 依赖循环热度],
)

对不命中模式的负载（流式 stencil、无 profile），开启选项即可保证代码逐字节不变（1.4.6），因此既不改变功能，也不可能带来性能回退。对已命中模式但无收益的负载（`nab`、`vpr`、微基准），代码会发生变化，其效果需由 A/B 流程（`check.sh` + `bench.sh`）在部署前确认；pass 仅插入指令，是否值得插入需由使用者依据消融结果判断。

== 局限性

+ *没有代价模型*：是否插入仅取决于模式是否匹配与预取条数上限，不考虑隐藏的延迟能否抵消额外指令。1.4.7 的微基准即为反例（−87.3\% LLC miss 但 128 MiB 下仍慢 7.8\%）。可用的缓解手段是通过 `--prefetch-*` 选项做消融，但需要人工判断。
+ *预取距离是全二进制常量*：最优值取决于要隐藏的延迟（工作集与 cache 层级）。默认值 8 是设计时 test/train 的折中；工作集变化时仍应按 `--prefetch-distance` 调参。距离过大会使缓存行过早进入缓存，在使用之前又被替换。
+ *需要插入点有已死的通用寄存器*：BOLT 的 liveness 对 secondary entry point 保守，寄存器压力大的循环常常无法获得 scratch 寄存器，因而被跳过；`--prefetch-max-per-*` 之外没有其他补偿手段。
+ *只支持单 IV、编译期常量正步长、单义上界、非负下标的循环*（clamp 用无符号比较）；多 IV、变量步长、多个不一致出口、负下标的循环不处理。
+ *EH 函数不处理*：pass 不更新 LSDA/CFI 元数据，因此 `hasEHRanges()` 的函数直接跳过。
+ *只有 X86 实现*：`PREFETCHT0` 是 X86 指令；其他 target 上`supportsDataPrefetch()` 返回 false，`runOnFunctions()` 打印 `BOLT-ERROR` 后跳过，不修改程序。ARM 的 `PRFM` 需要补充 `createPrefetchFromLoad()` 与相应的`getInductionStep()`/`getLoopUpperBound()`。
+ *`profile` 模式未在本机验证*：本机 `perf mem` 不支持 `mem-loads` 事件（`failed: event '16' not found`），因此所有实验都用 `hot` 模式；`profile` 模式的分支只由 lit 测试覆盖（无内存 profile 时不插入）。
+ *生成序列固定使用 64 位 `lea/cmp/cmov`*：匹配按 64 位归纳变量进行，32 位 IV通常不会命中（本次实验只覆盖 64 位 IV）。这类循环会被安全跳过，但得不到优化。
+ *测量噪声*：机器为共享机器，每个数据集仅执行 5 轮；除`graph500` 外的变化都在 ±0.8\% 内，不应解读为优化效果。绝对值不可跨会话比较。
+ *没有运行时保护/回退*：pass 不在运行时检查预取是否确实有效；是否启用由用户根据A/B 结果决定。

= Docker 环境说明

== 镜像构建

镜像采用两阶段构建（`docker/Dockerfile`）：

+ *builder*：基于 Ubuntu 24.04，安装 build-essential、cmake、ninja、ccache 等，从本仓库构建 `llvm-bolt`。CMake 关键配置：

  ```text
  -DLLVM_ENABLE_PROJECTS=bolt
  -DLLVM_TARGETS_TO_BUILD=X86
  -DCMAKE_BUILD_TYPE=Release
  -DLLVM_ENABLE_ASSERTIONS=ON
  -DBOLT_ENABLE_RUNTIME=ON
  ```

  采用 Release 控制镜像大小（Debug 版 `llvm-bolt` 约 1.3 GB），保留 assertions 以便对畸形输入给出诊断，而非静默地产生错误优化。安装 `install-bolt install-bolt_rt` 后去除调试信息（保留符号表）。

+ *runtime*：仅安装运行期需要的 gcc/g++、binutils、libgomp、zlib、python3 等，复制 `/opt/bolt`，再复制 4 个 SPEC CPU2026 负载的源码和 test/train 数据集到`/opt/spec`，脚本到 `/opt/scripts`。镜像约 640 MB，`docker save | zstd` 后约 200 MB。

`docker/build.sh` 先将构建上下文裁剪至 `tmp/docker-context`：仅发送 `llvm/`（去掉tests/docs/unittests/benchmarks/examples）、`cmake/`、`bolt/`（去掉 docs/test/ unittests）、`third-party/`、`libc/`、4 个负载目录和 `docker/`，约 305 MB，而不是完整的约 13 GB 源码树。

4 个负载是：`854.graph500_s`、`782.lbm_r`、`816.nab_s`、`734.vpr_r`。其 test 与 train 数据集均位于镜像内；refspeed（1 GB）和两个大蛋白库未包含，实验未使用。

== 使用方式

```bash
# 构建镜像（tag: bolt-prefetch:dev）
bash docker/build.sh

# 查看用法说明
docker run --rm -it bolt-prefetch:dev help

# 全流程：构建负载、采集 profile、生成 OB/PF、校验、计时、汇总
bash docker/launch.sh run_all.sh --cpu 61 --reps 7

# 仅运行 test 数据集，指定轮数与绑核
bash docker/launch.sh run_all.sh --dataset test --reps 7 --cpu 61

# 仅运行单个负载
bash docker/launch.sh run_all.sh --dataset test graph500

# 修改预取距离
bash docker/launch.sh run_all.sh --dist 16

# 使用 perf profile 而非 instrumentation
bash docker/launch.sh run_all.sh --profile-mode perf

# 保守变体（消融基线）：launch.sh 不转发宿主机环境变量，需直接向容器传递 -e
docker run --rm -it -v "$PWD/results:/results" \
  -e PASS_EXTRA="--prefetch-max-per-block=1 --prefetch-indirect-index=false --prefetch-nested-loops=false" \
  bolt-prefetch:dev run_all.sh
```

`docker/launch.sh` 默认以调用者的 UID/GID 运行容器，将仓库的 `./results` 挂载到 `/results`，并在宿主机 perf 可用时将其以只读方式挂载进容器并设置 `PERF`。`perf_event_open`在默认 seccomp 配置下需要 `CAP_PERFMON`；`launch.sh` 会探测并按需添加该 capability。若 perf 不可用，容器仍会启动，profiling 改用 instrumentation 路径。

容器内三个二进制命名为：

#table(
  columns: (auto, 1fr),
  table.header([文件], [含义]),
  [`<bench>.raw`], [`-O2` 原始二进制],
  [`<bench>.obolt`], [只做代码布局的 OB],
  [`<bench>.prefetch`], [加 `--prefetch-insertion` 的 PF],
)

profile 与优化只执行一次（与数据集无关），`--dataset` 仅决定校验和计时所用的输入。

== 脚本与产物

容器内脚本（`/opt/scripts`）：

#table(
  columns: (auto, 1fr),
  table.header([脚本], [作用]),
  [`build.sh`], [用 `-O2 -Wl,-q` 构建 4 个负载],
  [`profile.sh`], [采集分支 profile（默认 instrumentation，可选 perf）],
  [`optimize.sh`], [生成 `.obolt` 和 `.prefetch` 两个变体],
  [`check.sh`], [检查插入条数、`.text` 是否只在预期负载上变化、三个变体输出是否一致],
  [`bench.sh`], [交错计时三个变体，写 `bench.<dataset>.txt`],
  [`report.sh`], [生成 `summary.<dataset>.md`],
  [`run_all.sh`], [串联以上全部步骤，覆盖 test 和 train],
  [`help.sh`], [用法],
  [`entrypoint.sh`], [按第一个参数分发到脚本],
)

宿主机脚本：

#table(
  columns: (auto, 1fr),
  table.header([脚本], [作用]),
  [`docker/build.sh`], [裁剪上下文并构建镜像],
  [`docker/launch.sh`], [启动容器、挂载 `results/`、按需挂载 perf],
)

产物：

+ `results/bench.<dataset>.txt`：三个变体的中位数，格式`<bench> <dataset> <raw> <OB> <PF>`；
+ `results/summary.<dataset>.md`：markdown 汇总，含相对 raw 和相对 OB 的百分比；
+ `$WORK/<bench>/timing.<dataset>.txt`：每轮原始样本；
+ `$WORK/<bench>/log/*.log`：BOLT 运行日志（含插入条数）；
+ `$WORK/<bench>/<dataset>.obolt`、`<dataset>.prefetch`：两个优化二进制。

`docker/launch.sh` 默认将 `$WORK` 设为 `tmp/cwork`。本文的端到端结果即按该默认路径生成。

#pagebreak()

// #heading(level: 1, numbering: none, outlined: true)[附录 A：patch 结构]
//
// ```text
// bolt/docs/CommandLineArgumentReference.md
// bolt/docs/PrefetchInsertion.md
// bolt/docs/index.rst
// bolt/include/bolt/Core/MCPlusBuilder.h
// bolt/include/bolt/Passes/PrefetchInsertion.h
// bolt/include/bolt/Utils/CommandLineOpts.h
// bolt/lib/Passes/CMakeLists.txt
// bolt/lib/Passes/PrefetchInsertion.cpp
// bolt/lib/Rewrite/BinaryPassManager.cpp
// bolt/lib/Target/X86/X86MCPlusBuilder.cpp
// bolt/test/X86/prefetch-insertion{,-multi,-nested,-subreg}.s
// docker/**
// results/.gitkeep
// ```
//
// 应用方式（在 `llvmorg-23.1.5` 的 llvm-project 根目录）：
//
// ```bash
// git apply patch/prefetch-insertion.patch
// ```

#heading(level: 1, numbering: none, outlined: true)[附录 A：实验数据文件]

#table(
  columns: (auto, 1fr),
  table.header([文件], [内容]),
  [`results/bench.{test,train}.txt`], [当前 4 个负载的端到端中位数；`raw`、`OB`、`PF` 三列],
  [`results/summary.{test,train}.md`], [由 `report.sh` 渲染的端到端表与插入条数],
  [`assets/fig-e2e.svg`、`assets/fig-e2e.png`], [由 `figures.py` 从 `results/` 生成],
  [`assets/data/microbench.csv`], [受控微基准的逐轮样本（9 轮）],
  [`assets/data/microbench_counters.csv`], [受控微基准的 `perf stat` 原始计数],
  [`assets/fig-microbench.svg`、`assets/fig-microbench.png`], [受控微基准图],
  [`assets/tables.md`], [端到端与微基准的汇总表],
  [`scripts/summarize_results.py`], [把 `results/bench.*.txt` 渲染成 markdown 表],
  [`scripts/figures.py`], [生成 `fig-e2e`、`fig-microbench` 与 `tables.md`],
  [`scripts/microbench.py`], [受控微基准],
  [`scripts/identical_sections.py`], [逐 ELF section 比较两个二进制],
)
