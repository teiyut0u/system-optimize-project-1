#!/usr/bin/env bash
#
# Build the benchmark binaries at -O2 with relocations kept.
#
# usage: build.sh [--force] [bench...]

set -euo pipefail
. "$(dirname "$0")/lib.sh"

FORCE=0
BENCHES=()
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    -*)      die "unknown option '$arg'" ;;
    *)       BENCHES+=("$arg") ;;
  esac
done
[ ${#BENCHES[@]} -eq 0 ] && read -r -a BENCHES <<< "$ALL_BENCHES"

for bench in "${BENCHES[@]}"; do
  bin=$(bench_bin "$bench")
  if [ -x "$bin" ] && [ $FORCE -eq 0 ]; then
    echo "[build] $bench: $bin (up to date)"
    continue
  fi
  mkdir -p "$(dirname "$bin")"
  echo "[build] $bench: $(bench_label "$bench")"
  build_bench "$bench" "$bin"
  printf '[build] %s: %s bytes\n' "$bench" "$(stat -c %s "$bin")"
done
