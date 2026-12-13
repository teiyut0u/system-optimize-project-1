#!/usr/bin/env bash
#
# Optimize every benchmark with the profile collected by profile.sh.
#
#   <name>.obolt      BOLT with code layout only (the baseline)
#   <name>.prefetch   the same invocation plus --prefetch-insertion
#
# The profile is collected once, on the test data set, and both binaries are
# produced once per workload: they do not depend on the data set that is timed
# afterwards.
#
# usage: optimize.sh [--dist N] [--extra "<bolt options>"] [bench...]

set -euo pipefail
. "$(dirname "$0")/lib.sh"

BENCHES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dist)     shift; PDIST=${1:?--dist needs a value} ;;
    --dist=*)   PDIST=${1#--dist=} ;;
    --extra)    shift; PASS_EXTRA=${1:-} ;;
    --extra=*)  PASS_EXTRA=${1#--extra=} ;;
    -*)         die "unknown option '$1'" ;;
    *)          BENCHES+=("$1") ;;
  esac
  shift
done
[ ${#BENCHES[@]} -eq 0 ] && read -r -a BENCHES <<< "$ALL_BENCHES"

mkdir -p "$WORK"

for bench in "${BENCHES[@]}"; do
  bin=$(bench_bin "$bench")
  [ -x "$bin" ] || die "$bench is not built, run build.sh first"
  fdata=$(profile_file "$bench")
  [ -s "$fdata" ] || die "missing profile $fdata, run profile.sh first"
  mkdir -p "$WORK/$bench/log"

  for variant in obolt prefetch; do
    out=$(variant_bin "$bench" "$variant")
    log=$(log_file "$bench" "$variant")
    opts=$LAYOUT_OPTS
    if [ "$variant" = prefetch ]; then
      opts="$opts --prefetch-insertion=hot --prefetch-distance=$PDIST"
      [ -n "$PASS_EXTRA" ] && opts="$opts $PASS_EXTRA"
    fi
    # shellcheck disable=SC2086
    "$BOLT" "$bin" -data "$fdata" -o "$out" $opts > "$log" 2>&1 ||
      { tail -20 "$log"; die "llvm-bolt failed on $bench ($variant)"; }

    inserted=""
    if [ "$variant" = prefetch ]; then
      n=$(prefetch_count "$log")
      inserted=" inserted=${n:-0}"
    fi
    printf '[optimize] %-9s %-8s %s%s\n' "$bench" "$variant" \
      "$(basename "$out")" "$inserted"
  done
done
