# Docker image

Reproducible environment for the BOLT software data prefetch insertion pass:
`llvm-bolt` built from this tree, four SPEC CPU2026 workloads built at `-O2`,
the profiling tooling, and driver scripts that build, profile, optimize, verify
and measure every workload.

```
docker/build.sh                            # ~15 min, ~640 MB image, tag bolt-prefetch:dev
docker run --rm -it bolt-prefetch:dev help
docker run --rm -it -v $PWD/results:/results bolt-prefetch:dev run_all.sh --cpu 2
```

## What is in the image

| path | content |
| --- | --- |
| `/opt/bolt/bin` | `llvm-bolt`, `perf2bolt`, `llvm-bolt-heatmap`, `merge-fdata` (Release + assertions) |
| `/opt/spec` | `854.graph500_s`, `782.lbm_r`, `816.nab_s`, `734.vpr_r`: sources and the test/train data sets |
| `/opt/scripts` | driver scripts (see below) |
| `/work` | scratch space: binaries, profiles, run directories |
| `/results` | measurements (`bench.<dataset>.txt`, `summary.<dataset>.md`); the default mount point for the host directory that receives them |

The image is built in two stages. The `builder` stage compiles `llvm-bolt` from
this tree with `-DLLVM_ENABLE_PROJECTS=bolt -DLLVM_TARGETS_TO_BUILD=X86
-DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_ASSERTIONS=ON` and installs it into
`/opt/bolt`. Release keeps the image small (a Debug `llvm-bolt` is 1.3 GB) and
does not change the code that the pass emits; assertions are kept so that a
malformed input is diagnosed instead of silently misoptimized. The `runtime`
stage adds gcc (to build the benchmarks), the libraries `llvm-bolt` links
against and the workloads.

`docker/build.sh` stages the build context in `tmp/docker-context` first: only
`llvm/` (without the tests and the documentation), `cmake/`, `bolt/`,
`third-party/`, `libc/` (needed by the LLVM build), the four benchmark trees and
`docker/` are sent to the daemon, which is about 305 MB instead of the ~13 GB of
the full tree.

## Scripts

| script | purpose |
| --- | --- |
| `build.sh` | build the benchmarks at `-O2` with `-Wl,-q` |
| `profile.sh` | collect branch profiles (`fdata`) on the test data set |
| `optimize.sh` | produce the `<name>.obolt` and `<name>.prefetch` binaries |
| `check.sh` | prefetch counts, `.text` comparison, output comparison |
| `bench.sh` | interleaved timing of the three variants |
| `report.sh` | markdown summary of the last measurements |
| `run_all.sh` | all of the above, on the test and on the train data set |
| `help.sh` | usage text, also printed when the container starts without a command |
| `entrypoint.sh` | dispatches the first argument to the scripts |

Outside the container:

| script | purpose |
| --- | --- |
| `build.sh` | stage the context and build the image |
| `launch.sh` | start the container, mounting the host `perf` when usable |

`docker/launch.sh` starts the container. It mounts the host `perf` into it when
the host has one that is allowed to count events:

```
bash docker/launch.sh                            # interactive shell
bash docker/launch.sh run_all.sh --reps 5        # one of the scripts
bash docker/launch.sh --dry-run run_all.sh       # only print the docker command
bash docker/launch.sh --no-perf run_all.sh       # force the instrumentation path
bash docker/launch.sh --work /data/work --results /data/results bench.sh
bash docker/launch.sh --perf /usr/bin/perf perf stat -e cycles true
bash docker/launch.sh --root run_all.sh          # run as root instead of $(id -u)
```

The container runs as the invoking user by default (`--user UID:GID` to choose,
`--root` for uid 0), so the files that the scripts write into `./results` and
`./tmp/cwork` stay owned by that user. Added capabilities such as
`CAP_PERFMON` belong to uid 0 in the container, so `--root` is the way to keep
perf mode available when the daemon grants the capability only there.

The host binary (and the shared libraries that the image does not provide) are
mounted read-only, and `$PERF` is exported so that `profile.sh` uses it.
`perf_event_open` is blocked by the default seccomp profile of docker unless the
container holds `CAP_PERFMON`, so `launch.sh` probes the container and adds the
capability when it is needed and the daemon accepts it. Without a usable host
perf the container is started anyway and the profiling uses the instrumentation
path; the line `[launch.sh] perf: ...` says which case applies.

All in-container scripts accept benchmark names and default to all four.
Useful options:

```
run_all.sh                                      # test and train, 5 rounds
run_all.sh --dataset train --reps 7 --cpu 2     # train only, pinned to cpu 2
run_all.sh --dist 16                            # prefetch distance
run_all.sh --profile-mode perf                  # perf instead of instrumentation
PASS_EXTRA="--prefetch-max-per-block=1 --prefetch-indirect-index=false \
  --prefetch-nested-loops=false" run_all.sh      # the conservative variant
```

The three binaries of a workload are named after the SPEC benchmark without
its numeric prefix: `graph500_s.raw` (unoptimized), `graph500_s.obolt` (original
BOLT, code layout only) and `graph500_s.prefetch` (the same plus
`--prefetch-insertion`). They are produced once per workload, because neither
the profile nor the optimization depends on the data set: `--dataset` selects
the input they are verified and timed on.

## Workloads and data sets

| benchmark | data sets | pass |
| --- | --- | --- |
| `graph500` (`854.graph500_s`) | test, train | inserts 6 prefetches, -4.8% / -5.9% vs original BOLT |
| `nab` (`816.nab_s`) | test, train | inserts 6 prefetches, no measurable change |
| `lbm` (`782.lbm_r`) | test, train | inserts nothing, code identical to original BOLT |
| `vpr` (`734.vpr_r`) | test, train | inserts 43 prefetches, -1.6% / -1.7% vs original BOLT |

Every workload of the image is verified and timed on both of its data sets. The
percentages are the medians of interleaved rounds (`results/summary.*.md`); they
were measured on a shared machine on which 782.lbm_r, whose two optimized
binaries are byte-identical, still differs by 2-4% between variants. Only the
`graph500` change is clearly larger than that noise floor, so the `vpr` and
`nab` numbers say "no regression" rather than "a gain"; re-measure with more
rounds (`run_all.sh --reps 7`) on an idle machine to tighten them.

`734.vpr_r` is built from the compile and link lines of the
`simple-build-vpr-734.sh` script that SPEC ships (235 translation units, C and
C++17), with `$CC`/`$CXX` instead of `clang`/`clang++` and `-O2` instead of
`-O3` like the other workloads; `build_from_spec_script` in
`docker/scripts/lib.sh` rewrites the script, writes the object files to a
scratch directory and runs the compile lines `JOBS` at a time (about one minute
on 64 cores). Its netlist and reference placement are shipped compressed and
the control file names them without the `.xz` suffix, so `prepare_run_dir`
decompresses them; the two command lines of the control file (place, then
route) are run in sequence and their output is compared with the binary path
masked out, because vpr echoes its own command line.

## Workloads that were tried and dropped

`811.tealeaf_s` was in an earlier version of this image. Its test data set
(512x512 grid) runs in 10 s, but the train data set of the same code is a
2048x3072 grid with 20 time steps and needs 18m45s per single-threaded run:
one verification round plus two timing rounds would cost about three hours, and
the pass inserts nothing in it anyway. `734.vpr_r` replaces it: same category
(the pass runs but the workload is not its target pattern), test and train both
take a minute or less.

`708.sqlite_r` has no usable test data set (0.17 s), and `714.cpython_r` runs in
0.9 s: the timings of their test data sets are dominated by process start-up, so
the prefetch pass is measured on noise. `766.femflow_r` (a deal.II CFD solver,
354 translation units, 120 MB binary, 4.6 s / 110 s for the test and the train
input) was workable but only inserted 7 prefetches for a +0.4% change, and
`735.gem5_r` inserts 27 prefetches when it is profiled with instrumentation but
none from a perf profile of its 2 s test input. Neither adds anything the four
workloads above do not already show, so they are not part of the image.

## Profiles

`llvm-bolt` needs a branch profile; without one it does not know which loops
are hot. Two sources are supported:

* **instrumentation** (default): BOLT instruments a copy of the binary
  (`-instrument`), the instrumented binary is executed and the counters are
  merged with `merge-fdata`. The counts are exact, no privileges required, the
  run is 20-40% slower than the plain binary.
* **perf** (`--profile-mode perf`): `perf record -e cycles:u -j any,u`
  followed by `perf2bolt`. `perf` cannot be installed into the image (a perf
  binary has to match the kernel it runs on, and the container uses the kernel
  of the host), so the image contains none. `docker/launch.sh` mounts the perf
  of the host instead, when the host has one and allows it to count events; it
  adds `--cap-add=CAP_PERFMON` when `perf_event_paranoid` requires it.

Both paths produce the same `fdata` format, so the measurements are comparable;
the profile only selects the hot loops and their back-edge counts. One profile
per benchmark is collected, always on the test data set (`profile.sh` has no
data set option), and it is used for every data set the workload is timed on:
profiling the test and the train data set of `854.graph500_s` gives the same
inserted prefetches and the same speedup.

Perf sampling is sparser than the exact counters, so a short input may not
reach the threshold of the pass. `profile.sh --profile-mode perf` repeats a run
until `PERF_MIN_SECONDS` (default 5) of execution have been recorded. For
`854.graph500_s` two runs of the test input (12 s, single-threaded) yield 10.8k
samples and 343k branch stack entries, which is enough: the pass inserts the
same six prefetches as the instrumented profile, and no sample-count warning is
printed. The instrumented path is still the default, because its counts are
exact and it is what the measurements in `results/` were recorded with.

The two paths do not always mark the same loop as hot: `816.nab_s` gets six
prefetches from an instrumentation profile, but the hot loop of its perf profile
has no induction variable and gets none.

`check.sh` therefore reports a zero count for a workload with a gather loop
instead of failing (`--require-prefetch` makes it fail, which is the assumption
of the documented measurements).

## Measurements

Timings are medians over interleaved rounds: every round runs `raw`,
`original BOLT` and `BOLT+prefetch` back to back, so a slowly changing machine
load affects all of them equally. Pin the runs to a core with `--cpu N` (the
scripts then run the benchmarks under `taskset -c N`), or replace the pinning
with a `docker run --cpuset-cpus=N` when the container is started directly, and
use at least five rounds.

`bench.sh` writes `bench.<dataset>.txt` and `report.sh` writes
`summary.<dataset>.md` to `$RESULT_DIR`, which defaults to `/results` (mount a
host directory there to keep them, as in the examples above).
`docker/launch.sh` mounts `./results` of the repository by default, so
`bash docker/launch.sh run_all.sh` is enough on a fresh checkout. Override it
with --results DIR (or `-e RESULT_DIR=...` / `-e RESULTS=...`) when running the
scripts outside the container. Everything else the scripts produce - binaries,
profiles, BOLT logs and the run directories - stays under `/work`.

`check.sh` verifies, for every workload:

* the number of prefetches the pass inserted,
* that `.text` differs from `original BOLT` exactly for the workloads where
  prefetches were inserted, i.e. that the pass is a no-op otherwise,
* that all three variants produce the same output,

and it does so for every data set given on the command line (`test` by
default, `run_all.sh` covers both).

## Notes

* `854.graph500_s` and `816.nab_s` are OpenMP programs; the scripts set
  `OMP_NUM_THREADS=1`, so the numbers are single-threaded and comparable.
* The `refspeed` data set (1 GB) and the two large `nab` data bases are not
  included; the experiments use the `test` and `train` data sets.

## Reproducing the numbers

The numbers quoted in `bolt/docs/PrefetchInsertion.md`, `results/` and this file
are produced by the scripts of the image; the full flow is `build -> profile ->
optimize -> check -> bench`, i.e. `run_all.sh`:

```bash
# build, profile, optimize, verify and time every workload
# (5-10 min for the test data set, the train data sets dominate a full run)
bash docker/launch.sh run_all.sh --cpu 61 --reps 7
```

On the host, without the container, point the scripts at the tree instead:

```bash
export SPEC_ROOT=$PWD/workload/cpu2026/benchspec/CPU
export WORK=$PWD/tmp/exp BOLT=$PWD/tmp/build-rel/bin/llvm-bolt
export RESULT_DIR=$PWD/results
docker/scripts/build.sh && docker/scripts/profile.sh --mode instrument && \
  docker/scripts/optimize.sh && docker/scripts/check.sh && \
  docker/scripts/bench.sh --reps 7 --dataset test --cpu 61
```

The per-round samples are kept (`$WORK/<bench>/timing.<dataset>.txt`, i.e.
`tmp/exp/<bench>/timing.<dataset>.txt` when `WORK=$PWD/tmp/exp`), so the medians
of `bench.<dataset>.txt` and `summary.<dataset>.md` can be re-derived without
re-running anything.

## Shipping the image

`docker/build.sh` rebuilds the image from this tree (a few minutes with a warm
ccache). To hand over the built image instead, export and load it:

```bash
docker save bolt-prefetch:dev | zstd -T0 -o bolt-prefetch-dev.tar.zst   # ~200 MB
docker load -i bolt-prefetch-dev.tar.zst                                # on the target
docker run --rm -v $PWD/results:/results bolt-prefetch:dev run_all.sh --cpu 2 --reps 7
```
