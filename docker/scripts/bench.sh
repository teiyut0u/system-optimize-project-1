#!/usr/bin/env bash
#
# Interleaved timing of the three variants (raw / obolt / prefetch).
#
# Every round runs every variant once, back to back, so that a slowly changing
# machine load affects all variants equally. The median over the rounds is
# reported. Results are also written to $RESULT_DIR/bench.<dataset>.txt.
#
# The binaries are the same for every data set (the profile comes from the test
# data set, see profile.sh); --dataset only selects which input they are timed
# on.
#
# usage: bench.sh [--reps N] [--dataset test|train] [--cpu N] [bench...]

set -euo pipefail
. "$(dirname "$0")/lib.sh"

REPS=${REPS:-5}
DATASET=${DATASET:-test}
BENCHES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --reps)      shift; REPS=${1:?--reps needs a value} ;;
    --reps=*)    REPS=${1#--reps=} ;;
    --dataset)   shift; DATASET=${1:?--dataset needs a value} ;;
    --dataset=*) DATASET=${1#--dataset=} ;;
    --cpu)       shift; PIN_CPU=${1:?--cpu needs a value} ;;
    --cpu=*)     PIN_CPU=${1#--cpu=} ;;
    -*)          die "unknown option '$1'" ;;
    *)           BENCHES+=("$1") ;;
  esac
  shift
done
[ ${#BENCHES[@]} -eq 0 ] && read -r -a BENCHES <<< "$ALL_BENCHES"
[ -n "${PIN_CPU:-}" ] && RUN_PREFIX="taskset -c $PIN_CPU"

mkdir -p "$RESULT_DIR"
RESULT="$RESULT_DIR/bench.$DATASET.txt"
: > "$RESULT"

printf '%-9s %-6s %9s %9s %9s   %10s %10s\n' bench dataset raw obolt prefetch \
  'obolt/raw' 'pref/obolt'

for bench in "${BENCHES[@]}"; do
  dataset=$DATASET
  # Skip the benchmarks that have no data set with this name.
  if ! bench_has_dataset "$bench" "$dataset"; then
    echo "[bench] $bench: no '$dataset' data set, skipped" >&2
    continue
  fi
  {
    tmp="$WORK/$bench/timing.$dataset.txt"
    : > "$tmp"

    for r in $(seq "$REPS"); do
      for variant in $(variant_list); do
        bin=$(variant_bin "$bench" "$variant")
        [ -x "$bin" ] || die "variant $variant of $bench is missing"
        dir=$(run_dir "$bench" "$dataset" "$variant")
        mkdir -p "$dir"
        prepare_run_dir "$bench" "$dataset" "$dir"

        start=$(now_ns)
        bench_run "$bench" "$dataset" "$bin" "$dir"
        end=$(now_ns)
        awk -v s="$start" -v e="$end" -v v="$variant" \
          'BEGIN { printf "%s %.3f\n", v, (e - s) / 1e9 }' >> "$tmp"
      done
    done

    med() { awk -v v="$1" '$1 == v { print $2 }' "$tmp" | median; }
    raw=$(med raw); obolt=$(med obolt); prefetch=$(med prefetch)

    printf '%-9s %-6s %9s %9s %9s   %10s %10s\n' "$bench" "$dataset" \
      "$raw" "$obolt" "$prefetch" "$(fmt_delta "$raw" "$obolt")" \
      "$(fmt_delta "$obolt" "$prefetch")"
    printf '%s %s %s %s %s\n' "$bench" "$dataset" "$raw" "$obolt" "$prefetch" \
      >> "$RESULT"
  }
done

echo
echo "[bench] median of $REPS rounds, columns: bench dataset raw obolt prefetch"
echo "[bench] results written to $RESULT"
