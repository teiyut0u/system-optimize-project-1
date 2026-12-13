#!/usr/bin/env bash
#
# Print a summary of the measurements as a markdown table, and write it to
# $RESULT_DIR/summary.md.
#
# usage: report.sh [dataset]

set -euo pipefail
. "$(dirname "$0")/lib.sh"

DATASET=${1:-${DATASET:-test}}
IN="$RESULT_DIR/bench.$DATASET.txt"
[ -s "$IN" ] || die "no measurements in $IN, run bench.sh first"

out="$RESULT_DIR/summary.$DATASET.md"
{
  echo "# BOLT prefetch insertion: measurements ($DATASET data set)"
  echo
  echo "Times are medians of interleaved rounds, in seconds."
  echo "raw = unoptimized binary, obolt = original BOLT (code layout only),"
  echo "prefetch = the same BOLT run with \`--prefetch-insertion=hot\`"
  echo "and \`--prefetch-distance=$PDIST\`."
  echo
  echo "| workload | data | raw | original BOLT | BOLT+prefetch | vs raw | vs original BOLT |"
  echo "| --- | --- | --- | --- | --- | --- | --- |"
} > "$out"

while read -r bench dataset raw obolt prefetch; do
  label=$(bench_label "$bench")
  kind=$(bench_kind "$bench")
  if [ "$kind" = noop ]; then
    label="$label (not applicable)"
  fi
  printf '| %s | %s | %s | %s | %s | %s | %s |\n' "$label" "$dataset" \
    "$raw" "$obolt" "$prefetch" "$(fmt_delta "$raw" "$prefetch")" \
    "$(fmt_delta "$obolt" "$prefetch")" >> "$out"
done < "$IN"

{
  echo
  echo "Prefetches inserted by the pass:"
  echo
  echo "| workload | data | prefetches | .text differs from original BOLT |"
  echo "| --- | --- | --- | --- |"
} >> "$out"

for bench in $ALL_BENCHES; do
  dataset=$DATASET
  if ! bench_has_dataset "$bench" "$dataset"; then
    continue
  fi
  # Skip the workloads that were not part of this run.
  [ -x "$(variant_bin "$bench" obolt)" ] || continue
  {
    n=$(prefetch_count "$(log_file "$bench" prefetch)"); n=${n:-0}
    a=$(variant_bin "$bench" obolt)
    b=$(variant_bin "$bench" prefetch)
    if [ -x "$a" ] && [ -x "$b" ]; then
      tmpd=$(mktemp -d)
      objcopy -O binary --only-section=.text "$a" "$tmpd/a"
      objcopy -O binary --only-section=.text "$b" "$tmpd/b"
      if cmp -s "$tmpd/a" "$tmpd/b"; then diff="no"; else diff="yes"; fi
      rm -rf "$tmpd"
    else
      diff="n/a"
    fi
    printf '| %s | %s | %s | %s |\n' "$(bench_label "$bench")" "$dataset" \
      "$n" "$diff" >> "$out"
  }
done

cat "$out"
echo
echo "[report] written to $out"
