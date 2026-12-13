#!/usr/bin/env bash
#
# Usage text shown when the container is started without arguments.

set -e
. "$(dirname "$0")/lib.sh"

cat <<EOF
BOLT software data prefetch insertion -- benchmark image

llvm-bolt : /opt/bolt/bin/llvm-bolt ($( "$BOLT" --version 2>/dev/null | head -3 | tr '\n' ' ' ))
gcc       : $(gcc --version | head -1)
workloads : $ALL_BENCHES
work dir  : $WORK   (scratch: binaries, profiles, BOLT logs, run directories)
res dir   : $RESULT_DIR   (measurements: bench.<dataset>.txt, summary.<dataset>.md;
            mount a volume here, e.g. -v \$PWD/results:/results)

Typical use:

  # 1) everything: build, profile, optimize, check, measure, report
  docker run --rm -v \$PWD/results:/results bolt-prefetch:dev run_all.sh

  # 2) the same, pinning the measurements to one CPU of the host
  docker run --rm --cpuset-cpus=2 -v \$PWD/results:/results \\
      bolt-prefetch:dev run_all.sh --cpu 2 --reps 7

  # 3) only the train data set, distance sweep
  docker run --rm -v \$PWD/results:/results bolt-prefetch:dev \
      run_all.sh --dataset train --dist 16

Scripts (all accept benchmark names, default: all of them):

  help                this text
  build.sh            build the benchmarks at -O2 with -Wl,-q
  profile.sh          collect branch profiles on the test data set (BOLT
                      instrumentation; --profile-mode perf uses the perf that
                      docker/launch.sh mounts, too sparse for these inputs)
  optimize.sh         produce original BOLT and BOLT+prefetch binaries
  check.sh            prefetch counts, .text comparison, output comparison
  bench.sh            interleaved timing of raw / original BOLT / prefetch
  report.sh           markdown summary of the last measurements
  run_all.sh          all of the above, test and train data sets

Benchmarks:

$(for b in $ALL_BENCHES; do printf '  %-9s %-38s %s\n' "$b" "$(bench_kind "$b")" "$(bench_label "$b")"; done)

Each workload yields three binaries named after the SPEC benchmark without its
numeric prefix: <name>.raw, <name>.obolt (original BOLT, code layout only) and
<name>.prefetch (the same plus --prefetch-insertion). They are produced from
one profile, collected on the test data set, and are therefore identical for
the test and the train run: run_all.sh times all three of them on both data
sets.

The pass is a no-op on the benchmarks marked "noop": nothing is inserted and
the code is identical to original BOLT, which the check script verifies by
comparing the .text section.

Options of the optimization under test (see bolt/docs/PrefetchInsertion.md):

  --prefetch-insertion=hot          enable the pass (gather loads only)
  --prefetch-distance=N             iterations to prefetch ahead (default 8)
  --prefetch-max-per-block=N        source loads handled per basic block
  --prefetch-nested-loops=BOOL      also look at nested loops
  --prefetch-indirect-index=BOOL    also handle LEA-materialized addresses

PASS_EXTRA="--prefetch-max-per-block=1 --prefetch-indirect-index=false" \\
  docker run --rm -e PASS_EXTRA bolt-prefetch:dev optimize.sh

Ablation of the individual features is done with that environment variable.
EOF
