#!/usr/bin/env bash
#
# Collect a BOLT profile (fdata) for every benchmark, always on the test data
# set.
#
# Two sources of profiles are supported:
#
#   instrument    (default) BOLT's own instrumentation: an instrumented copy of
#                 the binary is built, executed and the resulting counters are
#                 merged with merge-fdata. The counts are exact, it needs no
#                 privileges and it runs 20-40% slower than the plain binary.
#
#   perf          perf record -e cycles:u -j any,u, converted with perf2bolt.
#                 The image has no perf of its own; docker/launch.sh mounts the
#                 host one when it is usable there, and adds CAP_PERFMON when
#                 the host needs it. It does not modify the binary, but it
#                 samples, so the back-edge counts it reports are lower than the
#                 exact ones. On 854.graph500_s, two runs of the single-threaded
#                 test input (12 s of execution) give 10.8k samples and 343k
#                 branch stack entries, which is enough: the pass inserts the
#                 same 6 prefetches as with the instrumented counts. The
#                 threshold it has to reach is --prefetch-min-count (default
#                 1000), so a workload whose hot loops run fewer iterations
#                 than that on the test input would need PERF_MIN_SECONDS to be
#                 raised.
#
# One profile per benchmark is collected, from its test data set, and is used
# to optimize the binary for every data set: it only selects the hot loops and
# their back-edge counts, which are the same for the test and the train input
# of these benchmarks. Profiling the test data set keeps the instrumentation
# run short (the APSP phase of 854.graph500_s on the train data set dominates
# it by an order of magnitude), and every workload of the image has a test data
# set that runs long enough to be profiled.
#
# The counting mode records every branch exactly, so one run is enough. In perf
# mode the workload is executed repeatedly until the recorded time reaches
# PERF_MIN_SECONDS (default 5), and PERF_FREQ (default 999) sets the sampling
# frequency; see the note above on why that is still too sparse.
#
# usage: profile.sh [--mode perf|instrument|auto] [bench...]

set -euo pipefail
. "$(dirname "$0")/lib.sh"

# Internal mode used as the payload of `perf record` below: runs the test data
# set of a benchmark PROFILE_RUNS times and exits.
if [ "${1:-}" = --exec-run ]; then
  shift
  for ((i = 0; i < ${PROFILE_RUNS:-1}; i++)); do
    bench_run "$@"
  done
  exit 0
fi

# perf binary to use; docker/launch.sh points this at the host binary it mounts
# into the container.
PERF=${PERF:-perf}
PERF_FREQ=${PERF_FREQ:-999}
PERF_MIN_SECONDS=${PERF_MIN_SECONDS:-5}

MODE=${PROFILE_MODE:-instrument}
BENCHES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --mode)      shift; MODE=${1:?--mode needs a value} ;;
    --mode=*)    MODE=${1#--mode=} ;;
    -*)          die "unknown option '$1'" ;;
    *)           BENCHES+=("$1") ;;
  esac
  shift
done
[ ${#BENCHES[@]} -eq 0 ] && read -r -a BENCHES <<< "$ALL_BENCHES"

DATASET=test

if [ "$MODE" = auto ]; then
  if "$PERF" record -q -o /dev/null -e cycles:u -- true 2>/dev/null; then
    MODE=perf
  else
    MODE=instrument
  fi
fi
echo "[profile] mode: $MODE, data set: $DATASET"

mkdir -p "$PROFILE_DIR"

for bench in "${BENCHES[@]}"; do
  bin=$(bench_bin "$bench")
  [ -x "$bin" ] || die "$bench is not built, run build.sh first"
  bench_has_dataset "$bench" "$DATASET" ||
    die "$bench has no '$DATASET' data set, a profile cannot be collected"

  out=$(profile_file "$bench")
  scratch="$WORK/$bench/profile"
  rm -rf "$scratch"
  mkdir -p "$scratch"

  if [ "$MODE" = perf ]; then
    prepare_run_dir "$bench" "$DATASET" "$scratch/run"
    # Time one run first: the workload is repeated so that perf collects
    # enough samples on the short test inputs.
    start=$(now_ns)
    bench_run "$bench" "$DATASET" "$bin" "$scratch/run" 1>/dev/null 2>&1 ||
      die "test run of $bench failed"
    elapsed_ms=$(( ($(now_ns) - start) / 1000000 ))
    runs=1
    if [ "$elapsed_ms" -gt 0 ]; then
      runs=$(( (PERF_MIN_SECONDS * 1000 + elapsed_ms - 1) / elapsed_ms ))
      [ "$runs" -lt 1 ] && runs=1
    fi
    echo "[profile] $bench: ${elapsed_ms} ms per run, $runs run(s) under perf"
    PROFILE_RUNS=$runs \
      "$PERF" record -q -o "$scratch/perf.data" -e cycles:u -j any,u \
        -F "$PERF_FREQ" -- \
        "$0" --exec-run "$bench" "$DATASET" "$bin" "$scratch/run" 1>/dev/null
    "$PERF2BOLT" "$bin" -p "$scratch/perf.data" -o "$out" \
      > "$scratch/perf2bolt.log" 2>&1 ||
      { cat "$scratch/perf2bolt.log"; die "perf2bolt failed for $bench"; }
  else
    inst="$WORK/$bench/raw.instrumented"
    "$BOLT" "$bin" -instrument \
      -instrumentation-file="$scratch/prof.fdata" \
      -instrumentation-file-append-pid \
      -o "$inst" > "$scratch/instrument.log" 2>&1 ||
      { cat "$scratch/instrument.log"; die "instrumentation failed for $bench"; }
    prepare_run_dir "$bench" "$DATASET" "$scratch/run"
    bench_run "$bench" "$DATASET" "$inst" "$scratch/run" 1>/dev/null 2>&1 ||
      die "instrumented run of $bench failed"
    shopt -s nullglob
    files=("$scratch"/prof.fdata.*)
    shopt -u nullglob
    [ ${#files[@]} -gt 0 ] || die "no profile written by the instrumented $bench"
    "$MERGE_FDATA" -q -o "$out" "${files[@]}" > /dev/null
  fi

  printf '[profile] %-9s %-5s %s (%s bytes)\n' "$bench" "$DATASET" "$out" \
    "$(stat -c %s "$out")"
done
