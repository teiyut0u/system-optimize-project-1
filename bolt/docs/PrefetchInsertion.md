# Software Data Prefetch Insertion

## Motivation

BOLT is a post-link optimizer that mainly improves code layout. Its
optimizations reduce front-end stalls, but they do not address back-end stalls
caused by cache misses on data accesses. Hardware prefetchers handle regular,
sequential access patterns very well, but they cannot predict the addresses of
*irregular* accesses, such as hash table probes or accesses through an index
array:

```c
for (i = 0; i < n; ++i) {
  j = index[i];    /* source load: address depends on the induction variable */
  sum += data[j];  /* gather load: address is unpredictable for the hardware */
}
```

The load of `data[j]` misses the data cache frequently, and the latency cannot
be hidden by the out-of-order core because the address of the *next* gather
depends on data that is itself far away in memory.

The `prefetch-insertion` pass addresses this problem by inserting software data
prefetch instructions (`PREFETCHT0` on X86) for gather accesses. For iteration
`i` it issues a prefetch for the address that will be accessed in iteration
`i + D`, where `D` is the prefetch distance. This converts a large fraction of
data cache misses into hits at the cost of a few extra instructions.

## Terminology

The measurements below compare three binaries:

* **raw** -- the input binary, built with `-O2` and no BOLT.
* **original BOLT** -- BOLT with the default optimizations only
  (`--reorder-blocks=ext-tsp --reorder-functions=hfsort -split-functions`).
* **BOLT+prefetch** -- the same BOLT invocation with
  `--prefetch-insertion=hot` (all other prefetch options at their defaults,
  i.e. distance 8).

## Algorithm

The pass is profile-guided and conservative. It considers every function with a
valid profile that BOLT can model statically (see Limitations).

### Loop selection

All loops of the function are considered, **including loops nested inside other
loops**, and they are processed in decreasing order of their profiled back-edge
count (`--prefetch-min-count`). Cold basic blocks are not analyzed. Inner loops
are therefore handled before the outer loops that also contain their blocks, and
every basic block is analyzed once, in the context of the hottest loop that
contains it.

Nested loops matter in practice: the loop that contains the actual memory
accesses is often the inner one, while the parent loop is executed only a few
times and has no (or a negligible) back-edge count. Ignoring nested loops makes
the pass skip the whole function in that case.

`--prefetch-nested-loops=false` restores the old behavior of looking at
top-level loops only.

### Source loads

For every hot loop and every basic block of that loop, the pass looks for
*source loads*. A load is a source load if all of the following hold:

1. It is a plain load (`MOV`-style) with a register destination.
2. Its memory operand contains a register that is a simple induction variable
   of the loop: every instruction that writes the register inside the loop is
   an `add`/`sub`/`inc`/`dec`/`lea` with the same compile-time constant step,
   and the step is positive.
3. That register is the *only* variable part of the address. It is either the
   (scaled) index register, or the base register of an operand without an index
   register.
4. The other register of the memory operand is loop invariant.
5. Every write to the induction variable happens after the insertion point (the
   insertion block dominates all update blocks), so the register holds the
   value of the current iteration at the insertion point.
6. The loop has a single exit test that bounds the induction variable from
   above, and the bound is an immediate or a loop-invariant register. Both
   top-tested loops (`i < n`) and pointer-style loops (`p != end`) are
   supported.

A basic block can contain **several source loads**; each of them is handled
(up to `--prefetch-max-per-block`). This is common in practice, e.g. for the two
endpoints of a packed edge (`v0 = IJ[k].v0; v1 = IJ[k].v1; ...`), which are two
independent loads in the same block.

### Gather accesses

A memory access is a gather access of a source load if the value produced by
the source load is the variable part of its address. Two forms are recognized:

* the loaded value is used directly as the (scaled) index register or as the
  only base register of the access, and
* the loaded value is used by an `LEA` that materializes the address register,
  which is then dereferenced by the access
  (`lea (%base,%v,8),%tmp; mov (%tmp),%dst`). The `LEA` has to be in the same
  block as the access, but not necessarily in the block of the source load.

The second form is what compilers usually emit when the same address is
reused, and it is frequent in real code. It can be disabled with
`--prefetch-indirect-index=false`.

The value and the register that carries it do not have to be spelled the same
way. A 32-bit load zero-extends into the 64-bit register, so the sequence

```text
  movl  index(%i), %ecx      # 32-bit source load
  movq  data(%rcx), %rax     # gather through the 64-bit alias
```

is a gather of `data[j]` on the value of `index[i]`, and it is the form that
compilers emit for `uint32_t j = index[i];`. Smaller sub-registers (8 and 16
bits) are rejected because they leave the upper bits of the address register
untouched.

Every gather access has to be executed after the source load in every
iteration (the source block dominates the access block, or the access follows
the source load in the same block). In `profile` mode, only gather accesses
that were observed in the BOLT memory profile are considered (see
`--parse-mem-profile`). Accesses that share the same address expression are
merged so that a single prefetch is issued.

### Transformation

For every source load with at least one gather access, the pass inserts the
following sequence right after the source load:

```text
  lea     D*step(IV), %index        # candidate index for iteration i + D
  cmp     Bound, %index
  cmovae  IV, %index                # clamp to the current (valid) index
  mov     index[%index], %value     # duplicate the source load
  prefetcht0 data[%value]           # prefetch the future gather address
```

A single duplicated load can feed several prefetch instructions; the number of
prefetches per source load is limited by `--prefetch-max-per-source`.

The sequence needs one register. When only one general purpose register is dead
at the insertion point, the duplicated load overwrites the advanced index, which
the load itself consumes and which is not needed afterwards:

```text
  lea     D*step(IV), %r        # candidate index for iteration i + D
  cmp     Bound, %r
  cmovae  IV, %r                # clamp to the current (valid) index
  movl    index[%r], %r         # duplicate the source load, %r is dead now
  prefetcht0 data[%r]           # prefetch the future gather address
```

### Sharing the advanced index

Source loads of the same basic block often share the induction variable, the
step and the loop bound (the two endpoints of an edge are the typical case). In
that situation the advanced index is computed and clamped only once and kept in
a register, and the following source loads only issue their duplicated load:

```text
  lea     D*step(IV), %index        # computed for the first source load
  cmp     Bound, %index
  cmovae  IV, %index
  mov     src[%index], %value       # first source load
  prefetcht0 ...
  mov     src2[%index], %value      # second source load, index reused
  prefetcht0 ...
```

The index register is reused only if no instruction between the two source
loads overwrites it, it is not live after the second source load, and a second
dead register is available for the duplicated value. When only one dead register
is available the pass recomputes the clamp for every source load, which is
always correct but costs three more instructions per source load.

## Safety

The transformation does not change the program semantics:

* Prefetch instructions are hints. They never fault and never change
  architectural state.
* The duplicated load is executed at most `D` iterations ahead of the original
  one. If the candidate index is not smaller than the loop bound, it is replaced
  by the current index, which is known to be valid at that point. The
  duplicated load therefore only accesses elements that the loop itself
  accesses.
* Every inserted sequence is only emitted if the flags register and the scratch
  registers are dead after the insertion point, as computed by BOLT's liveness
  analysis, so the sequence cannot clobber a value that the surrounding code or
  a sequence inserted earlier in the same block still needs.
* The access form is restricted so that the register rewritten when the
  prefetch is built is exactly the register that carries the loaded value, or
  its 64-bit parent in the case of a 32-bit load (the duplicated load keeps the
  width of the original one, so the upper half of the address register is still
  zero).
* Functions with exception handling ranges are skipped, because the pass does
  not update exception handling metadata.

When the loop does not match the pattern above, the pass leaves the function
unchanged. Enabling the option on a workload without gather loops is therefore
a no-op, and the reordered binary is bit-identical to the one produced by
original BOLT (verified on SPEC CPU2026 `782.lbm_r`, see below).

## Options

```text
-prefetch-insertion=<none|hot|profile>
-prefetch-distance=<uint>          # iterations to prefetch ahead (default: 8)
-prefetch-min-count=<uint>         # minimum loop back-edge count (default: 1000)
-prefetch-min-mem-count=<uint>     # memory profile samples for 'profile' mode
                                   # (default: 1)
-prefetch-max-per-source=<uint>    # prefetches per source load (default: 2)
-prefetch-max-per-block=<uint>     # source loads per basic block (default: 4)
-prefetch-max-per-function=<uint>  # prefetches per function (default: 8)
-prefetch-nested-loops=<bool>      # consider nested loops (default: true)
-prefetch-indirect-index=<bool>    # LEA-materialized addresses (default: true)
```

`hot` mode uses the branch profile to select hot loops. `profile` mode
additionally requires every gather load to have been observed in the BOLT
memory profile (produced by `perf2bolt` from a `perf.data` file that contains
`mem-loads` events, e.g. recorded with `perf mem record`). This restricts the
transformation to loads that were seen accessing memory in the profiled run and
is the recommended mode when a memory profile is available.

`--prefetch-max-per-block=1` together with
`--prefetch-indirect-index=false --prefetch-nested-loops=false` reproduces the
original, most conservative variant of the pass (one source load per block,
directly indexed gathers only, top-level loops only). It is useful for
workloads with a small working set, where the additional instructions are not
amortized by saved cache misses.

## Usage

```bash
perf mem record -t load -l 100 -- ./application        # optional memory profile
perf2bolt ./application -p perf.data -o app.fdata      # includes mem profile
llvm-bolt ./application -data app.fdata -o app.bolt \
  --reorder-blocks=ext-tsp --reorder-functions=hfsort \
  --prefetch-insertion=profile --prefetch-distance=8
```

## Experimental results

The numbers below are medians of interleaved rounds on the machine described in
the next section. The machine is shared, so absolute times differ between
sessions; the ratios are what matters. The end-to-end numbers are produced by
the driver scripts of `docker/` (see `docker/README.md`), which write them to
`results/bench.<dataset>.txt` and `results/summary.<dataset>.md`; the finer
breakdowns below (`bfs` phase timings, ablation, distance sweep, hardware
counters) were measured in earlier sessions with dedicated scripts that are not
part of that flow.

### Setup

* Machine: 2 x Intel Xeon Gold 6326 (64 cores in total, 24 MB L3 per socket),
  Ubuntu 24.04, gcc 13.3.
* Benchmarks: the four workloads of the `docker/` image, all built with `gcc
  -O2` and linked with `-Wl,-q` so that BOLT can read the relocations:

  | workload | build | what it does |
  | --- | --- | --- |
  | `854.graph500_s` | `-O2 -fopenmp` | graph generation, BFS, Floyd-Warshall |
  | `816.nab_s` | `-O2 -fopenmp` | molecular dynamics |
  | `782.lbm_r` | `-O2` | 3D lattice Boltzmann (streaming stencil) |
  | `734.vpr_r` | `-O2` | FPGA place and route |

* Profile: a branch profile of the test data set, collected with BOLT's
  instrumentation (`-instrument`, `merge-fdata`). The profile only selects the
  hot loops; collecting it on one data set and optimizing for another gives the
  same inserted prefetches and the same speedup (verified on `854.graph500_s`
  train: -5.2% with the test profile, -5.4% with the train profile). A perf
  profile (`perf2bolt`) yields the same six prefetches for `854.graph500_s`,
  but marks a different loop as hot in `816.nab_s` (one without an induction
  variable), where nothing is inserted.
* Measurement: every variant is run the same number of times in an interleaved
  round-robin on a pinned core (`taskset`), the median is reported. The machine
  is shared, so absolute times differ between sessions; only ratios within one
  session are compared. `OMP_NUM_THREADS=1`, i.e. all numbers are
  single-threaded.

The three names used in the tables:

* **raw** -- the input binary, built with `-O2` and no BOLT.
* **original BOLT** -- BOLT with code layout only
  (`--reorder-blocks=ext-tsp --reorder-functions=hfsort -split-functions`).
* **BOLT+prefetch** -- the same invocation plus `--prefetch-insertion=hot`
  (all other prefetch options at their defaults, i.e. distance 8).

`run_all.sh --reps 7` of the container reproduces them (see `docker/README.md`).

### What the pass does on each workload

| workload | data set | prefetches | `.text` differs from original BOLT | reason |
| --- | --- | --- | --- | --- |
| `854.graph500_s` | test/train | 6 | yes | gather loops in `verify_bfs_tree`, `setup_deg_off` |
| `816.nab_s` | test/train | 6 | yes | the neighbor list gathers particle data through an index |
| `782.lbm_r` | test/train | 0 | no | sequential stencil |
| `734.vpr_r` | test/train | 43 | yes | gathers in 17 functions of the placer and the router; no measurable gain (see below) |

For `782.lbm_r`, which gets no prefetches, the output is identical to original
BOLT in every section except `.note.bolt_info`, which records the BOLT command
line of the run (`check.sh` compares the `.text` section byte by byte). Enabling
the pass on such a workload therefore cannot change its behavior or its speed,
and the 2-4% differences between the variants in the table below are the noise
floor of the machine.

### Runtime of the complete workloads

Medians of interleaved rounds, test and train data sets.

| workload | data set | raw | original BOLT | BOLT+prefetch | vs original BOLT |
| --- | --- | --- | --- | --- | --- |
| `854.graph500_s` | test | 5.424 | 5.382 | 5.126 | **-4.8%** |
| `854.graph500_s` | train | 54.127 | 50.989 | 47.987 | **-5.9%** (-11.3% vs raw) |
| `816.nab_s` | test | 1.194 | 1.202 | 1.183 | -1.6% |
| `816.nab_s` | train | 74.970 | 76.049 | 75.096 | -1.3% |
| `782.lbm_r` | test | 4.605 | 4.571 | 4.675 | +2.3% (noise) |
| `782.lbm_r` | train | 47.148 | 45.519 | 47.425 | +4.2% (noise) |
| `734.vpr_r` | test | 18.093 | 18.325 | 18.036 | -1.6% |
| `734.vpr_r` | train | 44.084 | 43.539 | 42.784 | -1.7% |

Across sessions the gain on the complete `854.graph500_s` workload varies
between -2% and -5% (test) and -2% and -3% (train), depending on how loaded the
machine is; the `bfs` phase measurement below is more stable because it excludes
the unaffected phases.

`854.graph500_s` is the only workload whose runtime changes clearly. The two
optimized binaries of `782.lbm_r` are identical apart from `.note.bolt_info`, so
the 2-4% difference between its variants is the noise floor, and the `816.nab_s`
and `734.vpr_r` numbers are of the same order: they say "no regression" rather
than "a gain". `816.nab_s` is the interesting negative case: the pass finds a
gather loop and inserts six prefetches, but the loop is not limited by the
latency of those loads (the working set is small enough for the prefetches to
only add instructions), so its runtime does not change.

### `854.graph500_s` in detail

The benchmark has four phases: `prep` (graph generation), `bfs`
(breadth-first search and its verification), `apsp` (Floyd-Warshall) and
`verify` (comparison of the APSP results). Only `prep` (`setup_deg_off`) and
`bfs` (`verify_bfs_tree`) contain code that matches the pattern.

| function | prefetches | what is prefetched |
| --- | --- | --- |
| `verify_bfs_tree._omp_fn.0` | 4 | `bfs_tree[v0]`, `level[v0]`, `bfs_tree[v1]`, `level[v1]` of the edge `k+8` |
| `setup_deg_off._omp_fn.0` | 2 | the degree/offset arrays of the element `k+8` |

Generated code for the inner loop of `verify_bfs_tree` (two source loads of a
packed edge):

```text
  movq    (%rcx), %rax           # v0 = IJ[k].v0
  leaq    0x80(%rcx), %rdi       # candidate index, 8 edges = 0x80 bytes ahead
  cmpq    %rsi, %rdi
  cmovaeq %rcx, %rdi             # clamp to the current index
  movq    (%rdi), %rdx           # v0' = IJ[k+8].v0
  prefetcht0 (%r12,%rdx,8)       # prefetch bfs_tree[v0']
  prefetcht0 (%r8,%rdx,8)        # prefetch level[v0']
  movq    0x8(%rcx), %rdx        # v1 = IJ[k].v1
  leaq    0x80(%rcx), %rdi
  cmpq    %rsi, %rdi
  cmovaeq %rcx, %rdi
  movq    0x8(%rdi), %rdi        # v1' = IJ[k+8].v1
  prefetcht0 (%r12,%rdi,8)       # prefetch bfs_tree[v1']
  prefetcht0 (%r8,%rdi,8)        # prefetch level[v1']
```

#### Effect on the hot phase, ablation

`bfs` phase only, train data set with 5 rounds and test data set with 9 rounds.
The ablation disables the features one by one:

* `orig` = `--prefetch-max-per-block=1 --prefetch-indirect-index=false
  --prefetch-nested-loops=false` (the conservative variant, 3 prefetches),
* `+block` = additionally several source loads per block (5 prefetches),
* `full` = additionally LEA-materialized addresses and nested loops
  (6 prefetches; the nested loop support does not fire on this benchmark).

| binary | train bfs | vs original BOLT | test bfs | vs original BOLT |
| --- | --- | --- | --- | --- |
| original BOLT | 23.150 | -- | 3.358 | -- |
| `orig` | 22.177 | -4.2% | 3.258 | -3.0% |
| `+block` | 22.153 | -4.3% | 3.291 | -2.0% |
| `full` | 21.864 | **-5.6%** | 3.258 | **-3.0%** |

The data sets differ in the size of the arrays that are accessed through the
gathered index: the test graph has 2^18 vertices and the `bfs_tree`, `level`
and `seen_edge` arrays occupy 8 MB in total, the train graph has 2^20 vertices
and the same arrays occupy 32 MB. The L3 cache of the test machine is 24 MB, so
on the test data set most of the gathers hit in the last-level cache while on
the train data set they miss to memory. On the small data set the additional
instructions of a second source load are only partially amortized (`+block` is
slower than `orig`), and the LEA form is what makes `full` catch up. On the
train data set every additional prefetch pays off.

#### Hardware counters (train, `bfs` phase)

`perf stat` on the complete `bfs` phase, average of two runs:

| binary | cycles | instructions | LLC-load-misses | IPC |
| --- | --- | --- | --- | --- |
| raw | 75.3 G | 57.55 G | 153 M | 0.76 |
| original BOLT | 76.2 G | 58.55 G | 151 M | 0.77 |
| BOLT+prefetch | 72.4 G | 71.60 G | 60 M | 0.99 |

The counter set is multiplexed, so the cycle and miss counts vary by a few
percent between runs; the instruction counts do not. The pass adds 22%
instructions to the phase but removes 60% of the last-level cache load misses
relative to original BOLT, which raises the IPC from 0.77 to 0.99 and lowers the
cycle count by 5%.

#### Prefetch distance

`test` data set, `bfs` phase, 9 rounds, `--prefetch-insertion=hot` with
different `--prefetch-distance` values:

| distance | test bfs | vs original BOLT |
| --- | --- | --- |
| 8 | 3.258 | **-3.0%** |
| 16 | 3.286 | -2.5% |
| 32 | 3.295 | -2.2% |
| 64 | 3.362 | -0.2% |
| 128 | 3.586 | +6.4% |

(measured in a separate session, original BOLT: 3.369 s there; the distance
changes the prefetched address, not the number of inserted prefetches.)

For this data set the latency to hide is a last-level cache hit (about 50
cycles) and eight iterations of the loop are enough. Larger distances issue the
prefetch too early, so the line is evicted from L1 before it is used. For data
sets that miss to memory the optimum moves towards 16-32; 8 is the best default
for the measured benchmark.

### Functional correctness

* `854.graph500_s` validates itself: `verify_bfs_tree` checks the BFS tree and
  the `verify` phase compares the APSP distances computed by Floyd-Warshall
  with the reference Dijkstra results. The `bfs.out`, `apsp.out`, `verify.out`
  and `dist.bin` outputs of BOLT+prefetch are identical to the ones produced by
  raw and by original BOLT, for the test and the train data set.
* `816.nab_s`, `782.lbm_r` and `734.vpr_r` print a checksum, an energy value or
  the placement/route result, which `check.sh` compares between the three
  variants as well (for `vpr` with the path of the binary masked out of its
  echoed command line).
* The BOLT test suite passes with the change, including four tests for this pass
  (`bolt/test/X86/prefetch-insertion{,-multi,-nested,-subreg}.s`).

## Applicability

The optimization is effective on workloads that are limited by the latency of
data cache misses on irregular accesses:

* graph traversal and graph verification (SPEC CPU2026 `854.graph500_s`: -3.0%
  on the `bfs` phase and -4.8% end to end on the test data set, -5.6% on the
  `bfs` phase and -5.9% end to end on the train data set),
* hash table and index lookups over large tables,
* gather loops over index arrays.

It is not expected to help, and is a no-op or neutral, on:

* streaming loops and stencils, which already benefit from hardware prefetchers
  (`782.lbm_r`),
* irregular accesses whose address is not a simple function of a loaded value,
  e.g. B-tree and hash probes of a database, bitmap probes (`bitmap[v >> 6]`)
  or atomic read-modify-write (`fetch_add(&xoff[v], 1)`) -- the last two appear
  in the hot loops of `854.graph500_s` and are not optimized,
* gathers that are not latency-bound, where the prefetches only add
  instructions (`734.vpr_r`: 43 prefetches in 17 functions, no measurable
  change),
* pointer chasing (`p = tree[p]`), where the next address depends on the
  previous load,
* compute-bound code and code limited by the front end (e.g. the `apsp` phase of
  `854.graph500_s`, a streaming Floyd-Warshall loop),
* gather loops whose working set fits in the cache and whose iterations are
  independent enough for the out-of-order core to hide the latency anyway
  (`816.nab_s`: prefetches are inserted, the runtime does not change),
* workloads whose hot loops are too short to amortize the prefetch distance,
* binaries without a profile.

## Limitations

* The scratch register must be dead at the insertion point. In loops with high
  register pressure or with secondary entry points (which make BOLT's liveness
  analysis conservative) no register may be free, and the transformation is
  skipped. This is why the shared index is not always used.
* Only single-exit loops with one induction variable and a compile-time step
  are supported.
* The transformation is not applied to functions with exception handling
  ranges, or to functions whose control flow BOLT cannot model statically
  (`BinaryFunction::isSimple()` is false, e.g. unresolved indirect jumps).
* The prefetch distance is a compile-time constant for the whole binary. It
  should be chosen according to the latency that has to be hidden, which
  depends on the size of the data structures; 8 works well for working sets
  around the size of the last-level cache.
