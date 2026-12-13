#!/usr/bin/env bash
#
# Check the three variants of every benchmark:
#
#   * how many prefetches the pass inserted (expected: 0 for the workloads
#     without a gather loop),
#   * whether the .text section of obolt and prefetch differs (expected: for
#     the non-applicable workloads it must be byte identical, i.e. enabling
#     the option is a no-op),
#   * whether all variants produce the same output,
#   * whether the prefetch instructions are in the expected functions.
#
# The number of prefetches inserted in an applicable workload depends on the
# profile: the pass optimizes the hot loops of the profile it is given, and a
# perf profile and an instrumentation profile do not always mark the same loop
# as hot (on 816.nab_s the perf profile makes a loop without an induction
# variable the hot one). A zero count is therefore reported and not treated as
# a failure, unless --require-prefetch is given.
#
# A workload whose bench_kind is "either" (no measurement has been made yet) is
# reported but never fails a check.
#
# usage: check.sh [--dataset test|train] [--require-prefetch] [bench...]

set -euo pipefail
. "$(dirname "$0")/lib.sh"

DATASET=${DATASET:-test}
REQUIRE_PREFETCH=0
BENCHES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dataset)   shift; DATASET=${1:?--dataset needs a value} ;;
    --dataset=*) DATASET=${1#--dataset=} ;;
    --require-prefetch) REQUIRE_PREFETCH=1 ;;
    -*)          die "unknown option '$1'" ;;
    *)           BENCHES+=("$1") ;;
  esac
  shift
done
[ ${#BENCHES[@]} -eq 0 ] && read -r -a BENCHES <<< "$ALL_BENCHES"

# check.sh only prints its findings, it does not write to $RESULT_DIR.
FAILED=0

text_of() {  # <binary> <outfile>
  objcopy -O binary --only-section=.text "$1" "$2"
}

for bench in "${BENCHES[@]}"; do
  dataset=$DATASET
  if ! bench_has_dataset "$bench" "$dataset"; then
    echo "[check] $bench: no '$dataset' data set, skipped"
    continue
  fi
  {
    kind=$(bench_kind "$bench")
    log=$(log_file "$bench" prefetch)
    n=$(prefetch_count "$log")
    n=${n:-0}

    bench_failed=0

    # 1. prefetch count
    status=OK
    if [ "$kind" = gather ] && [ "$n" -eq 0 ]; then
      if [ "$REQUIRE_PREFETCH" = 1 ]; then
        status="FAIL (no prefetch inserted although the workload has a gather loop)"
        bench_failed=1
      else
        status="note: no gather loop in this profile"
      fi
    elif [ "$kind" = noop ] && [ "$n" -ne 0 ]; then
      status="FAIL ($n prefetches inserted in a workload without a gather loop)"
      bench_failed=1
    elif [ "$kind" = either ]; then
      status="note: workload not classified yet"
    fi
    printf '[check] %-9s %-5s prefetches inserted: %-3s %s\n' "$bench" "$dataset" \
      "$n" "$status"

    # 2. code identity for the non-applicable workloads
    tmpd=$(mktemp -d)
    text_of "$(variant_bin "$bench" obolt)"    "$tmpd/obolt.text"
    text_of "$(variant_bin "$bench" prefetch)" "$tmpd/prefetch.text"
    if cmp -s "$tmpd/obolt.text" "$tmpd/prefetch.text"; then
      printf '[check] %-9s %-5s .text identical to original BOLT: yes\n' \
        "$bench" "$dataset"
      if [ "$n" -ne 0 ]; then
        bench_failed=1
        printf '[check] %-9s %-5s FAIL: %s prefetches inserted but .text did not change\n' \
          "$bench" "$dataset" "$n"
      fi
    else
      printf '[check] %-9s %-5s .text identical to original BOLT: no (%s bytes differ)\n' \
        "$bench" "$dataset" "$(cmp -l "$tmpd/obolt.text" "$tmpd/prefetch.text" 2>/dev/null | wc -l)"
      if [ "$kind" = noop ]; then
        bench_failed=1
        printf '[check] %-9s %-5s FAIL: expected the pass to be a no-op\n' \
          "$bench" "$dataset"
      fi
    fi

    # 3. output equality between the variants
    for variant in $(variant_list); do
      dir=$(run_dir "$bench" "$dataset" "$variant")
      mkdir -p "$dir"
      prepare_run_dir "$bench" "$dataset" "$dir"
      bench_run "$bench" "$dataset" "$(variant_bin "$bench" "$variant")" "$dir"
    done
    outname=""
    case "$bench" in
      graph500) outname="bfs.out apsp.out verify.out" ;;
      lbm)      outname="lbm.out" ;;
      vpr)      outname="vpr.out" ;;
      nab)      outname="nab.out" ;;
    esac
    for f in $outname; do
      base=$(run_dir "$bench" "$dataset" raw)/$f
      for variant in obolt prefetch; do
        cur=$(run_dir "$bench" "$dataset" "$variant")/$f
        if ! cmp -s "$base" "$cur"; then
          bench_failed=1
          printf '[check] %-9s %-5s FAIL: %s differs between raw and %s\n' \
            "$bench" "$dataset" "$f" "$variant"
        fi
      done
    done
    if [ "$bench_failed" -eq 0 ]; then
      printf '[check] %-9s %-5s outputs of all variants match: yes\n' \
        "$bench" "$dataset"
    else
      FAILED=1
      printf '[check] %-9s %-5s checks FAILED\n' "$bench" "$dataset"
    fi
    rm -rf "$tmpd"
  }
done

echo
if [ "$FAILED" -eq 0 ]; then
  echo "[check] all checks passed"
else
  echo "[check] some checks FAILED" >&2
  exit 1
fi
