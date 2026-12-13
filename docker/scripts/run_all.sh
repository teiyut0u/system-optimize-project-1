#!/usr/bin/env bash
#
# End to end driver: build, profile, optimize, check and measure every
# benchmark, then print a summary.
#
# The profile is always collected on the test data set (see profile.sh).
# --dataset selects the data sets that are verified and timed; "both" (the
# default) runs the three variants on the test and on the train input. The
# optimized binaries are produced once per workload, since neither the profile
# nor the optimization depends on the data set they are later timed on.
#
# usage: run_all.sh [--reps N] [--dataset both|test|train] [--cpu N]
#                   [--dist N] [--profile-mode perf|instrument|auto] [bench...]
#
# Environment: PIN_CPU, PDIST, PROFILE_MODE, PASS_EXTRA, WORK, RESULT_DIR,
#              DATASET, REPS.

set -euo pipefail
DIR=$(dirname "$0")
. "$DIR/lib.sh"

REPS=${REPS:-5}
DATASET=${DATASET:-both}
PROFILE_ARGS=()
OPT_ARGS=()
BENCHES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --reps)           shift; REPS=${1:?--reps needs a value} ;;
    --reps=*)         REPS=${1#--reps=} ;;
    --dataset)        shift; DATASET=${1:?--dataset needs a value} ;;
    --dataset=*)      DATASET=${1#--dataset=} ;;
    --cpu)            shift; PIN_CPU=${1:?--cpu needs a value} ;;
    --cpu=*)          PIN_CPU=${1#--cpu=} ;;
    --dist)           shift; OPT_ARGS+=(--dist "${1:?--dist needs a value}") ;;
    --dist=*)         OPT_ARGS+=("$1") ;;
    --profile-mode)   shift; PROFILE_ARGS+=(--mode "${1:?}") ;;
    --profile-mode=*) PROFILE_ARGS+=("$1") ;;
    -*)               die "unknown option '$1'" ;;
    *)                BENCHES+=("$1") ;;
  esac
  shift
done
[ -n "${PIN_CPU:-}" ] && export PIN_CPU

case "$DATASET" in
  both)       DATA_SETS="test train" ;;
  test|train) DATA_SETS=$DATASET ;;
  *)          die "unknown data set '$DATASET' (both, test or train)" ;;
esac

echo "== build ==============================================================="
"$DIR/build.sh" ${BENCHES[@]+"${BENCHES[@]}"}

echo
echo "== profile (test data set) ============================================="
"$DIR/profile.sh" ${PROFILE_ARGS[@]+"${PROFILE_ARGS[@]}"} ${BENCHES[@]+"${BENCHES[@]}"}

echo
echo "== optimize ============================================================"
"$DIR/optimize.sh" ${OPT_ARGS[@]+"${OPT_ARGS[@]}"} ${BENCHES[@]+"${BENCHES[@]}"}

for ds in $DATA_SETS; do
  echo
  echo "== check ($ds) ========================================================="
  "$DIR/check.sh" --dataset "$ds" ${BENCHES[@]+"${BENCHES[@]}"}

  echo
  echo "== bench ($ds) ========================================================="
  BENCH_ARGS=(--reps "$REPS" --dataset "$ds")
  [ -n "${PIN_CPU:-}" ] && BENCH_ARGS+=(--cpu "$PIN_CPU")
  "$DIR/bench.sh" "${BENCH_ARGS[@]}" ${BENCHES[@]+"${BENCHES[@]}"}

  echo
  echo "== summary ($ds) ======================================================="
  "$DIR/report.sh" "$ds"
done
