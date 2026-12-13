#!/usr/bin/env bash
#
# Build the image.
#
# The build context is staged in a temporary directory first: the llvm-project
# tree is ~6 GB, and the daemon only needs the sources of llvm-bolt plus the
# four benchmarks. Staging keeps `docker build` fast and independent of how
# well the dockerignore patterns prune the tree.
#
# usage: docker/build.sh [tag] [-- extra docker build options]
#        (tag defaults to bolt-prefetch:dev, the tag docker/launch.sh looks for)
#
# Environment: BOLT_JOBS (compile parallelism inside the image, default: nproc)

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TAG=${1:-bolt-prefetch:dev}
shift || true
CTX=${CTX:-$ROOT/tmp/docker-context}

BENCHES="854.graph500_s 782.lbm_r 816.nab_s 734.vpr_r"

echo "[build.sh] staging the build context in $CTX"
rm -rf "$CTX"
mkdir -p "$CTX"

# LLVM: everything except the tests, documentation and the examples, which are
# the bulk of the tree and are not needed to build llvm-bolt.
tar -C "$ROOT" -cf - \
  --exclude=llvm/test \
  --exclude=llvm/docs \
  --exclude=llvm/unittests \
  --exclude=llvm/benchmarks \
  --exclude=llvm/examples \
  --exclude=bolt/docs \
  --exclude=bolt/test \
  --exclude=bolt/unittests \
  --exclude=bolt/utils/docker \
  --exclude=bolt/utils/docker-tests \
  cmake llvm bolt third-party \
  | tar -C "$CTX" -xf -

# llvm/CMakeLists.txt requires the libc directory to exist even though libc is
# not built here, and llvm/lib/Support builds against libc/shared.
tar -C "$ROOT" -cf - \
  --exclude=libc/test \
  --exclude=libc/docs \
  --exclude=libc/benchmarks \
  --exclude=libc/utils \
  libc \
  | tar -C "$CTX" -xf -

# Benchmarks: sources plus the test and train data sets. The refspeed data set
# of 854.graph500_s alone is 1 GB and is not exercised by the experiments, and
# the two large protein data bases of 816.nab_s are only used by refspeed.
# shellcheck disable=SC2086
tar -C "$ROOT" -cf - \
  --exclude='*/data/refspeed' \
  --exclude='*/data/refrate' \
  --exclude='*/data/*/output' \
  --exclude='*/data/*/reftime' \
  --exclude='*/data/*/refpower' \
  --exclude='*/Docs' \
  --exclude='*/Spec' \
  --exclude='*/version.txt' \
  --exclude='816.nab_s/data/all/input/1am0' \
  --exclude='816.nab_s/data/all/input/3j1n' \
  $(for b in $BENCHES; do echo "workload/cpu2026/benchspec/CPU/$b"; done) \
  | tar -C "$CTX" -xf -

mkdir -p "$CTX/docker"
cp -a "$ROOT/docker/Dockerfile" "$ROOT/docker/scripts" "$CTX/docker/"

echo "[build.sh] context size: $(du -sh "$CTX" | cut -f1)"

exec docker build -f "$CTX/docker/Dockerfile" -t "$TAG" "$@" "$CTX"
