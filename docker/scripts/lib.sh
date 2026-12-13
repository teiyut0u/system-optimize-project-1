#!/usr/bin/env bash
#
# Shared helpers for the benchmark driver scripts.
#
# Every path can be overridden from the environment so that the same scripts
# can be used inside the container and in a normal source tree.

set -euo pipefail

SPEC_ROOT=${SPEC_ROOT:-/opt/spec}
WORK=${WORK:-/work}
BOLT=${BOLT:-/opt/bolt/bin/llvm-bolt}
# perf2bolt and merge-fdata are symlinks/dispatched on the name of the tool,
# they live next to llvm-bolt.
BOLT_BIN_DIR=${BOLT_BIN_DIR:-$(dirname "$(readlink -f "$BOLT")")}
PERF2BOLT=${PERF2BOLT:-$BOLT_BIN_DIR/perf2bolt}
MERGE_FDATA=${MERGE_FDATA:-$BOLT_BIN_DIR/merge-fdata}
PROFILE_DIR=${PROFILE_DIR:-$WORK/profiles}
# Where bench.sh and report.sh write their measurements. The image keeps /results
# free for the host directory that is mounted over it, so /results is the
# default; outside the container set RESULT_DIR (or RESULTS) explicitly, e.g.
# RESULT_DIR=$PWD/results ./docker/scripts/bench.sh.
RESULT_DIR=${RESULT_DIR:-${RESULTS:-/results}}
CC=${CC:-gcc}
CXX=${CXX:-g++}
# Compile parallelism for the benchmarks that are built from a generated list of
# translation units. getconf instead of nproc: nproc reports OMP_NUM_THREADS
# when it is set, and it is set to 1 above because the benchmarks are measured
# single-threaded.
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}
# Prefix used to launch the benchmark binaries (e.g. "taskset -c 2").
RUN_PREFIX=${RUN_PREFIX:-}

# All measurements are single-threaded. Besides making the timings comparable
# this is required for the output comparison: the OpenMP benchmarks reduce
# floating point values in a thread-dependent order, so a multi-threaded run
# produces slightly different (but equally valid) results on every execution,
# and check.sh would report a false mismatch. The image sets the same variables
# in its environment; they are set here as well so that the scripts behave the
# same when they are used directly on the host.
export OMP_NUM_THREADS=${OMP_NUM_THREADS:-1}
export OMP_DYNAMIC=false
export OMP_PROC_BIND=false

# Prefetch options of the optimization under test. Override PDIST to sweep the
# prefetch distance, or PASS_EXTRA to disable features (ablation).
PDIST=${PDIST:-8}
PASS_EXTRA=${PASS_EXTRA:-}
LAYOUT_OPTS="--reorder-blocks=ext-tsp --reorder-functions=hfsort -split-functions"

ALL_BENCHES="graph500 nab lbm vpr"

die() { echo "error: $*" >&2; exit 1; }

now_ns() { date +%s%N; }

# --- benchmark registry ----------------------------------------------------

# bench_spec <bench>: name of the SPEC directory, numeric prefix included.
bench_spec() {
  case "$1" in
    graph500) echo "854.graph500_s" ;;
    lbm)      echo "782.lbm_r" ;;
    nab)      echo "816.nab_s" ;;
    vpr)      echo "734.vpr_r" ;;
    *) die "unknown benchmark '$1'" ;;
  esac
}

# bench_name <bench>: name of the executable and of every file derived from it.
# It is the SPEC name without the numeric prefix (854.graph500_s ->
# graph500_s), so the binaries are called e.g. graph500_s.raw,
# graph500_s.obolt and graph500_s.prefetch.
bench_name() {
  echo "$(bench_spec "$1")" | sed 's/^[0-9]*\.//'
}

# "gather" benchmarks contain a loop that the pass matches and inserts
# prefetches for; "noop" benchmarks contain no such loop, and the pass must
# leave the code untouched; "either" is reported but not judged, which is the
# state of a workload until it has been measured once.
bench_kind() {
  case "$1" in
    graph500|nab|vpr)     echo gather ;;
    lbm)                  echo noop ;;
    *) die "unknown benchmark '$1'" ;;
  esac
}

bench_label() {  # short human readable description
  case "$1" in
    graph500) echo "854.graph500_s (graph traversal)" ;;
    lbm)      echo "782.lbm_r (3D streaming stencil)" ;;
    vpr)      echo "734.vpr_r (FPGA place and route)" ;;
    nab)      echo "816.nab_s (molecular dynamics)" ;;
    *)        echo "$1" ;;
  esac
}

# Data sets that are practical to run: every workload of the image is verified
# and timed on both of its data sets. (811.tealeaf_s was dropped for this: its
# train data set is a 2048x3072 grid that needs 18m45s per single-threaded run
# against 10 s for the test grid.)
bench_datasets() { echo "test train"; }

# bench_has_dataset <bench> <dataset>
bench_has_dataset() {
  local ds
  for ds in $(bench_datasets "$1"); do
    [ "$ds" = "$2" ] && return 0
  done
  return 1
}

bench_src_dir() { echo "$SPEC_ROOT/$(bench_spec "$1")/src"; }

bench_data_dir() { echo "$SPEC_ROOT/$(bench_spec "$1")/data/${2:-test}"; }

# run_lines <jobs>: run one command per line of stdin, <jobs> at a time. xargs
# exits with 123 when one of the commands failed, which -e propagates.
run_lines() {
  local jobs=${1:-1}
  if [ "$jobs" -le 1 ]; then
    bash -e
  else
    xargs -d '\n' -n 1 -P "$jobs" bash -e -c
  fi
}

# build_from_spec_script <src-dir> <script-in-src> <output-binary> [jobs]
# Rebuilds a benchmark from the compile/link script that SPEC ships inside its
# source tree ("simple-build-*.sh"). The list of translation units is reused so
# that the rule stays in sync with the sources, but the files are built with the
# flags used for the other workloads: -O2 instead of -O3, no -g, and -Wl,-q on
# the link line so that BOLT can read the relocations. The object files and the
# binary are written outside the source tree, which is read-only inside the
# image, and the compile lines are run <jobs> at a time.
build_from_spec_script() {
  local src=$1 script=$2 out=$3 jobs=${4:-1} objdir
  [ -f "$src/$script" ] || die "no $script in $src"
  objdir=$(mktemp -d "$(dirname "$out")/.obj.XXXXXX")
  # -O3 -> -O2 and no debug information, like the other workloads.
  sed 's/ -O3 / -O2 /; s/ -O3$/-O2/; s/ -g / /' "$src/$script" |
    awk -v obj="$objdir" -v exe="$out" -v cc="$CC" -v cxx="$CXX" '
      # One flat object directory: the source paths become file name prefixes.
      function mangle(t) { gsub(/\//, "_", t); return obj "/" t }
      /^clang/ {
        comp = ($0 ~ / -c /)
        line = ($1 == "clang") ? cc : cxx
        if (!comp) line = line " -Wl,-q"
        prev = ""
        for (i = 2; i <= NF; i++) {
          orig = $i; t = orig
          if (comp) {
            if (prev == "-o") t = mangle(t)
          } else if (t ~ /\.o$/) {
            t = mangle(t)
          } else if (prev == "-o") {
            t = exe
          }
          line = line " " t
          prev = orig
        }
        print line
      }' > "$objdir/build.sh"
  grep -q ' -c ' "$objdir/build.sh" || die "no compile line in $src/$script"
  ( cd "$src" && run_lines "$jobs" < <(grep ' -c ' "$objdir/build.sh") )
  ( cd "$src" && grep -v ' -c ' "$objdir/build.sh" | bash -e )
  rm -rf "$objdir"
}

# --- build -----------------------------------------------------------------

# build_bench <bench> <output-binary>
# All binaries are built at -O2 and linked with -Wl,-q so that BOLT can read
# the relocations. -g keeps the symbol table BOLT needs.
build_bench() {
  local bench=$1 out=$2 src
  src=$(bench_src_dir "$bench")
  [ -d "$src" ] || die "source directory of '$bench' not found: $src"

  case "$bench" in
    graph500)
      local cflags="-std=c18 -DSPEC -DNDEBUG -Ispec_restrict -Ispec_getopt -I. -g -O2 -fopenmp -DSPEC_OPENMP"
      local objdir
      objdir=$(mktemp -d "$(dirname "$out")/.obj.XXXXXX")
      local f
      for f in apsp graph500 graph_generator make_graph omp-csr options prng \
               splittable_mrg utils verify xalloc spec_getopt/getopt; do
        ( cd "$src" && $CC $cflags -c -o "$objdir/$(basename "$f").o" "$f.c" )
      done
      $CC -g -O2 -fopenmp -DSPEC_OPENMP -Wl,-q -o "$out" "$objdir"/*.o -lm
      rm -rf "$objdir"
      ;;
    lbm)
      ( cd "$src" && $CC -std=c18 -DSPEC -DNDEBUG -DSPEC_AUTO_SUPPRESS_THREADING \
          -DSPEC_RATE -g -O2 -Wl,-q -o "$out" lbm.c main.c -lm )
      ;;
    nab)
      local cflags="-std=c18 -DSPEC -DNDEBUG -Ispecrand -Irxspencer -DNOPERFLIB -DNOREDUCE -g -O2 -fopenmp -DSPEC_OPENMP"
      local objdir
      objdir=$(mktemp -d "$(dirname "$out")/.obj.XXXXXX")
      local f
      for f in nabmd sff nblist prm memutil molio molutil errormsg binpos rand2 \
               select_atoms reslib database traceback chirvol specrand/specrand \
               rxspencer/regcomp rxspencer/regerror rxspencer/regexec \
               rxspencer/regfree; do
        ( cd "$src" && $CC $cflags -c -o "$objdir/$(basename "$f").o" "$f.c" )
      done
      $CC -g -O2 -fopenmp -DSPEC_OPENMP -Wl,-q -o "$out" "$objdir"/*.o -lm
      rm -rf "$objdir"
      ;;
    vpr)
      # 734.vpr_r ships a generated compile/link script for 235 translation
      # units; the rule is derived from it (see build_from_spec_script).
      build_from_spec_script "$src" simple-build-vpr-734.sh "$out" "$JOBS"
      ;;
    *)
      die "no build rule for '$bench'"
      ;;
  esac
}

# --- run -------------------------------------------------------------------

# cp_missing <src>... <dst-dir>: copy the files that are not there yet
cp_missing() {
  local dst=${*: -1} src
  for src in "${@:1:$#-1}"; do
    [ -e "$src" ] || continue
    [ -e "$dst/$(basename "$src")" ] && continue
    cp -r "$src" "$dst"/
  done
}

# prepare_run_dir <bench> <dataset> <dir>
# Populates a scratch directory with the inputs of the data set.
prepare_run_dir() {
  local bench=$1 dataset=$2 dir=$3 data
  mkdir -p "$dir"
  data=$(bench_data_dir "$bench" "$dataset")

  case "$bench" in
    graph500)
      cp_missing "$data"/input/* "$dir"/
      ;;
    lbm)
      cp_missing "$data/input/lbm.in" "$dir"/
      cp_missing "$SPEC_ROOT/782.lbm_r/data/all/input/200_200_130_ldc.of" "$dir"/
      ;;
    nab)
      cp_missing "$data/input/control" "$dir"/
      # Each control line names a directory with <name>.pdb and <name>.prm.
      local name
      while read -r name _rest; do
        [ -n "$name" ] || continue
        [ -d "$dir/$name" ] && continue
        cp -r "$SPEC_ROOT/816.nab_s/data/all/input/$name" "$dir"/
      done < "$data/input/control"
      ;;
    vpr)
      cp_missing "$data"/input/* "$dir"/
      # The architecture description is shared by both data sets.
      cp_missing "$SPEC_ROOT/734.vpr_r/data/all/input/stratixiv_arch.timing.xml" "$dir"/
      # The netlist and the reference placement are shipped compressed, and the
      # control file names them without the .xz suffix. The archive is removed
      # after decompression: cp_missing copies it again if a directory is
      # prepared twice, which keeps this step repeatable.
      ( cd "$dir" || exit 1
        for f in ./*.xz; do
          [ -e "$f" ] || continue
          [ -e "${f%.xz}" ] && continue
          xz -d "$f"
        done )
      ;;
  esac
}

# bench_run <bench> <dataset> <binary> <dir>
# Executes one data set of a benchmark in <dir>. Stdout/stderr are redirected
# to files in <dir> so that the outputs can be compared between variants.
bench_run() {
  local bench=$1 dataset=$2 bin=$3 dir=$4
  bin=$(readlink -f "$bin")
  ( cd "$dir" || exit 1
    case "$bench" in
      graph500)
        $RUN_PREFIX "$bin" $(head -1 control.prep) > prep.out 2> prep.err
        $RUN_PREFIX "$bin" $(head -1 control)      > bfs.out  2> bfs.err
        $RUN_PREFIX "$bin" $(sed -n 2p control)    > apsp.out 2> apsp.err
        $RUN_PREFIX "$bin" $(head -1 control.verify) > verify.out 2> verify.err
        ;;
      lbm)
        $RUN_PREFIX "$bin" $(cat lbm.in) > lbm.out 2> lbm.err
        ;;
      nab)
        : > nab.out
        local name seed iters
        while read -r name seed iters; do
          [ -n "$name" ] || continue
          echo "=== $name $seed $iters" >> nab.out
          $RUN_PREFIX "$bin" -d "$name" -i "$iters" --seed "$seed" >> nab.out 2>> nab.err
        done < control
        ;;
      vpr)
        # One vpr run per line of the control file (place, then route).
        : > vpr.out
        local line
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          echo "=== $line" >> vpr.out
          # vpr echoes its command line, which starts with the path of the
          # binary; it is rewritten so that the three variants compare equal.
          $RUN_PREFIX "$bin" $line 2>> vpr.err |
            sed "s|^$bin |CMD |" >> vpr.out
        done < control
        ;;
      *)
        die "no run rule for '$bench'"
        ;;
    esac )
}

# --- statistics ------------------------------------------------------------

# median <file-with-one-number-per-line>: prints the median
median() {
  sort -n | awk '{ a[NR] = $1 } END {
    if (NR == 0) { print "n/a"; exit }
    if (NR % 2) print a[(NR + 1) / 2]; else print (a[NR / 2] + a[NR / 2 + 1]) / 2 }'
}

# fmt_delta <reference> <value>: relative change in percent
fmt_delta() {
  awk -v r="$1" -v v="$2" 'BEGIN {
    if (r == 0) { print "n/a"; exit }
    d = (v - r) / r * 100
    printf "%+.2f%%", d }'
}

prefetch_count() {  # <logfile>
  grep -o "inserted [0-9]* prefetch" "$1" 2>/dev/null | awk '{ print $2 }' | tail -1 || true
}

# --- layout of the work directory ------------------------------------------
#
#   $WORK/<bench>/<name>.raw              input binary (shared by data sets)
#   $WORK/<bench>/<name>.obolt            original BOLT binary
#   $WORK/<bench>/<name>.prefetch         BOLT + prefetch insertion
#   $WORK/<bench>/run/<dataset>/<variant> scratch dir with inputs and outputs
#   $WORK/<bench>/log/<variant>.log       BOLT output of the last optimization
#   $PROFILE_DIR/<name>.fdata             branch profile, always collected on
#                                         the test data set
#
# <name> is the SPEC name without its numeric prefix (bench_name), so the three
# variants of a workload are e.g. graph500_s.raw, graph500_s.obolt and
# graph500_s.prefetch. The profile is collected once and shared by every data
# set, hence the optimized binaries do not depend on the data set either: they
# are produced once per workload and timed on the requested data sets.

bench_bin() { echo "$WORK/$1/$(bench_name "$1").raw"; }

# A benchmark without data sets uses "-" as the label; on disk the directory
# is called "default" so that no path starts with a dash.
dir_dataset() { if [ "$1" = "-" ]; then echo default; else echo "$1"; fi; }

variant_bin() {  # <bench> <raw|obolt|prefetch>
  case "$2" in
    raw)      bench_bin "$1" ;;
    obolt)    echo "$WORK/$1/$(bench_name "$1").obolt" ;;
    prefetch) echo "$WORK/$1/$(bench_name "$1").prefetch" ;;
    *)        die "unknown variant '$2'" ;;
  esac
}

run_dir() { echo "$WORK/$1/run/$(dir_dataset "$2")/$3"; }

log_file() { echo "$WORK/$1/log/$2.log"; }

profile_file() { echo "$PROFILE_DIR/$(bench_name "$1").fdata"; }

variant_list() { echo "raw obolt prefetch"; }
