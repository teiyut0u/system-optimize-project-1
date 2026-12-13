# syntax=docker/dockerfile:1.7
#
# Docker image for the BOLT software data prefetch insertion project.
#
#   docker build -f docker/Dockerfile -t bolt-prefetch:dev .
#   docker run --rm -it bolt-prefetch:dev            # prints usage
#   docker run --rm -it -v $PWD/results:/results bolt-prefetch:dev run_all.sh
#
# The build context is the root of the llvm-project tree. Only the parts that
# are needed to build llvm-bolt and to run the benchmarks are sent to the
# daemon, see docker/Dockerfile.dockerignore.
#
# Stage 1 (builder)   builds llvm-bolt from this (patched) source tree.
# Stage 2 (runtime)   contains llvm-bolt, the benchmark sources, the SPEC data
#                     sets used by the experiments and the driver scripts.

ARG UBUNTU_TAG=24.04

# ---------------------------------------------------------------------------
# Stage 1: build llvm-bolt
# ---------------------------------------------------------------------------
FROM docker.io/library/ubuntu:${UBUNTU_TAG} AS builder

ARG DEBIAN_FRONTEND=noninteractive
ARG BOLT_JOBS=32
ARG BOLT_BUILD_TYPE=Release
ARG CCACHE_DIR=/ccache

ENV TZ=UTC

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates build-essential cmake ninja-build python3 zstd ccache \
      libjemalloc-dev zlib1g-dev libzstd-dev pkg-config && \
    rm -rf /var/lib/apt/lists

WORKDIR /src
COPY . /src

# Release + assertions: fast enough for the image, and the emitted code is
# independent of how llvm-bolt itself was compiled. Assertions are kept so
# that a malformed input is diagnosed instead of silently misoptimized.
# Only the X86 target and only the bolt project are built, which keeps the
# build at a few minutes on a many-core machine.
RUN --mount=type=cache,target=${CCACHE_DIR},sharing=locked \
    cmake -G Ninja -S llvm -B /build \
      -DCMAKE_BUILD_TYPE=${BOLT_BUILD_TYPE} \
      -DLLVM_ENABLE_ASSERTIONS=ON \
      -DLLVM_ENABLE_PROJECTS=bolt \
      -DLLVM_TARGETS_TO_BUILD=X86 \
      -DLLVM_TARGET_ARCH=X86 \
      -DLLVM_ENABLE_LIBXML2=OFF \
      -DLLVM_INCLUDE_TESTS=OFF \
      -DLLVM_INCLUDE_EXAMPLES=OFF \
      -DLLVM_INCLUDE_BENCHMARKS=OFF \
      -DLLVM_INCLUDE_DOCS=OFF \
      -DLLVM_BUILD_DOCS=OFF \
      -DLLVM_ENABLE_DOXYGEN=OFF \
      -DLLVM_ENABLE_OCAMLDOC=OFF \
      -DLLVM_ENABLE_SPHINX=OFF \
      -DLLVM_ENABLE_TERMINFO=OFF \
      -DLLVM_ENABLE_LIBPFM=OFF \
      -DBOLT_ENABLE_RUNTIME=ON \
      -DLLVM_CCACHE_BUILD=ON \
      -DCCACHE_DIR=${CCACHE_DIR} \
      -DCMAKE_INSTALL_PREFIX=/opt/bolt \
      -DCMAKE_EXE_LINKER_FLAGS="-Wl,--push-state -Wl,-whole-archive -ljemalloc_pic -Wl,--pop-state -lpthread -lstdc++ -lm -ldl"

# install-bolt installs the whole "bolt" component (llvm-bolt, perf2bolt,
# llvm-boltdiff, llvm-bolt-heatmap, merge-fdata, llvm-bolt-binary-analysis) and
# depends on the metatarget that builds all of them.
RUN --mount=type=cache,target=${CCACHE_DIR},sharing=locked \
    cmake --build /build -j "${BOLT_JOBS:-$(nproc)}" \
      --target install-bolt install-bolt_rt

# Drop the debug info of the installed tools (keeps the symbol table).
RUN find /opt/bolt -type f -exec strip --strip-debug {} + 2>/dev/null || true

# ---------------------------------------------------------------------------
# Stage 2: runtime image
# ---------------------------------------------------------------------------
FROM docker.io/library/ubuntu:${UBUNTU_TAG} AS runtime

ARG DEBIAN_FRONTEND=noninteractive

ENV TZ=UTC \
    BOLT=/opt/bolt/bin/llvm-bolt \
    OMP_NUM_THREADS=1 \
    OMP_DYNAMIC=false \
    OMP_PROC_BIND=false

# gcc is needed to build the benchmarks at -O2 with relocations kept, the
# remaining packages are the libraries llvm-bolt links against plus the tools
# used by the driver scripts (objcopy for the .text comparison, python3 for
# the report, gdb/less for poking at results).
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates gcc g++ make binutils libgomp1 zlib1g libzstd1 xz-utils \
      libjemalloc2 python3 time procps less file && \
    rm -rf /var/lib/apt/lists

COPY --from=builder /opt/bolt /opt/bolt

# Benchmark sources and the SPEC data sets used by the experiments. The
# benchmarks are GPL/BSD licensed and redistributable; only the inputs and the
# control files of the test and train data sets are included (the refspeed
# input, which is 1 GB and is not exercised here, is filtered out by
# docker/Dockerfile.dockerignore).
COPY workload/cpu2026/benchspec/CPU/854.graph500_s /opt/spec/854.graph500_s
COPY workload/cpu2026/benchspec/CPU/782.lbm_r       /opt/spec/782.lbm_r
COPY workload/cpu2026/benchspec/CPU/816.nab_s       /opt/spec/816.nab_s
COPY workload/cpu2026/benchspec/CPU/734.vpr_r       /opt/spec/734.vpr_r

COPY docker/scripts /opt/scripts

RUN chmod +x /opt/scripts/*.sh && mkdir -p /work /results && \
    ln -s /opt/bolt/bin/llvm-bolt /usr/local/bin/llvm-bolt && \
    ln -s /opt/bolt/bin/perf2bolt /usr/local/bin/perf2bolt

WORKDIR /work
ENTRYPOINT ["/opt/scripts/entrypoint.sh"]
CMD ["help"]
