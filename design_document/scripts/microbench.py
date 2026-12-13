#!/usr/bin/env python3
"""Controlled microbenchmark for the prefetch insertion pass.

The SPEC workloads are end-to-end applications; this script isolates the effect
of the transformation with a single gather loop whose working set size is the
only parameter:

    for (i = 0; i < n; ++i) {
      j = index[i];     /* source load  */
      sum += data[j];   /* gather load  */
    }

`data` is 2 MB, 32 MB or 128 MB, i.e. it fits in the last-level cache of the
test machine (24 MB per socket) or it does not.  The loop is compiled at -O2,
profiled with BOLT instrumentation and optimized three times: code layout only,
layout + prefetch insertion with distance 8 and with distance 16.

The hardware counters are collected for all three working sets, but only the
32 MB and 128 MB ones are used for the mechanism claim in the report: they agree
in sign with the timing.  At 2 MB the counters show a lower cycle count than the
layout-only binary while the timing is higher, and perf stat records neither
elapsed time nor frequency, so the discrepancy cannot be attributed.

Output: design_document/assets/data/microbench.csv
    working_set_mb, variant, distance, round, ns_per_access, checksum

The program measures the loop itself (clock_gettime around the loop) and prints
a checksum, so that the variants can be compared both for speed and for output
equality.

usage: microbench.py [--cpu N] [--rounds 9] [--bolt PATH] [--work tmp/microbench]
"""

import argparse
import csv
import os
import re
import shutil
import statistics
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, "design_document", "assets", "data")

SOURCE = r"""
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static double now(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + 1e-9 * ts.tv_nsec;
}

int main(int argc, char **argv) {
  long n = atol(argv[1]);      /* entries in the index array */
  long m = atol(argv[2]);      /* entries in the gathered array */
  int reps = atoi(argv[3]);    /* passes over the index array */
  int *index = malloc(n * sizeof(*index));
  long *data = malloc(m * sizeof(*data));
  unsigned long long r = 88172645463325252ULL;
  for (long i = 0; i < m; ++i)
    data[i] = (long)i;
  for (long i = 0; i < n; ++i) {          /* xorshift, uniform over data[] */
    r ^= r << 13; r ^= r >> 7; r ^= r << 17;
    index[i] = (int)(r % (unsigned long long)m);
  }
  long sum = 0;
  double t0 = now();
  for (int rep = 0; rep < reps; ++rep)
    for (long i = 0; i < n; ++i) {
      int j = index[i];
      sum += data[j];
    }
  double t = now() - t0;
  printf("sum=%ld ns_per_access=%.4f\n", sum, t * 1e9 / (n * (long)reps));
  free(index);
  free(data);
  return 0;
}
"""

LAYOUT = ["--reorder-blocks=ext-tsp", "--reorder-functions=hfsort",
          "-split-functions"]

# working set in 64-bit words -> MiB
WORKING_SETS = [(1 << 18, 2), (1 << 22, 32), (1 << 24, 128)]
N = 2_000_000          # index entries per pass
REPS = 8               # passes over the index array
VARIANTS = [("layout", None), ("prefetch-8", 8), ("prefetch-16", 16)]


def run(argv, cwd=None, capture=False):
    env = dict(os.environ, OMP_NUM_THREADS="1")
    res = subprocess.run(argv, cwd=cwd, env=env, text=True,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if res.returncode != 0:
        sys.exit(f"command failed: {' '.join(argv)}\n{res.stdout}")
    return res.stdout if capture else ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bolt", default=os.path.join(ROOT, "tmp", "build-rel", "bin",
                                                   "llvm-bolt"))
    ap.add_argument("--work", default=os.path.join(ROOT, "tmp", "microbench"))
    ap.add_argument("--cpu", type=int, default=None)
    ap.add_argument("--rounds", type=int, default=9)
    args = ap.parse_args()
    prefix = ["taskset", "-c", str(args.cpu)] if args.cpu is not None else []

    work = args.work
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    src = os.path.join(work, "gather.c")
    with open(src, "w") as f:
        f.write(SOURCE)
    raw = os.path.join(work, "gather")
    run(["gcc", "-std=c18", "-D_POSIX_C_SOURCE=200809L", "-O2", "-g", "-Wl,-q",
         "-o", raw, src])

    # profile: BOLT instrumentation, executed on the medium working set
    inst = os.path.join(work, "gather.instrumented")
    fdata_files = os.path.join(work, "prof.fdata")
    run([args.bolt, raw, "-instrument", f"-instrumentation-file={fdata_files}",
         "-instrumentation-file-append-pid", "-o", inst])
    run(prefix + [inst, str(N), str(1 << 22), str(REPS)], cwd=work)
    files = [os.path.join(work, f) for f in os.listdir(work)
             if f.startswith("prof.fdata.")]
    fdata = os.path.join(work, "gather.fdata")
    run([os.path.join(os.path.dirname(args.bolt), "merge-fdata"), "-q", "-o", fdata]
        + files)

    bins = {}
    for name, dist in VARIANTS:
        out = os.path.join(work, name)
        extra = [] if dist is None else ["--prefetch-insertion=hot",
                                         f"--prefetch-distance={dist}"]
        log = run([args.bolt, raw, "-data", fdata, "-o", out] + LAYOUT + extra,
                  capture=True)
        n = 0
        for line in log.splitlines():
            if "inserted " in line and "prefetch" in line:
                n = int(line.split("inserted ")[1].split()[0])
        print(f"[microbench] {name}: {n} prefetches, {os.path.getsize(out)} bytes")
        bins[name] = out

    rows, sums = [], {}
    for words, mib in WORKING_SETS:
        for rnd in range(1, args.rounds + 1):
            for name, dist in VARIANTS:
                out = run(prefix + [bins[name], str(N), str(words), str(REPS)],
                          cwd=work, capture=True)
                m = re.search(r"sum=(-?\d+) ns_per_access=([0-9.]+)", out)
                if not m:
                    sys.exit(f"cannot parse output of {name}: {out!r}")
                sums.setdefault((mib, name), set()).add(int(m.group(1)))
                rows.append([mib, name, dist if dist else 0, rnd,
                             f"{float(m.group(2)):.4f}", m.group(1)])
    # every variant must compute the same checksum for a given working set
    for (mib, name), values in sums.items():
        assert len(values) == 1, f"checksum unstable for {name} at {mib} MiB"

    # hardware counters for layout vs prefetch-8, to explain the outcome
    counters = []
    for words, mib in WORKING_SETS:
        for name in ("layout", "prefetch-8"):
            for _ in range(2):
                out = run(prefix + ["perf", "stat", "-x,", "-e",
                                    "cycles,instructions,LLC-load-misses", "--",
                                    bins[name], str(N), str(words), str(REPS)],
                          cwd=work, capture=True)
                for line in out.splitlines():
                    parts = line.split(",")
                    if len(parts) >= 3 and parts[0].isdigit() and \
                            parts[2] in ("cycles", "instructions", "LLC-load-misses"):
                        counters.append([mib, name, parts[2], parts[0]])
    with open(os.path.join(OUT, "microbench_counters.csv"), "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["working_set_mb", "variant", "event", "value"])
        w.writerows(counters)

    os.makedirs(OUT, exist_ok=True)
    path = os.path.join(OUT, "microbench.csv")
    with open(path, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["working_set_mb", "variant", "distance", "round",
                    "ns_per_access", "checksum"])
        w.writerows(rows)
    print(f"[microbench] {os.path.relpath(path, ROOT)}: {len(rows)} rows")
    by = {}
    for mib, name, _, _, v, _ in rows:
        by.setdefault((mib, name), []).append(float(v))
    for mib in [m for _, m in WORKING_SETS]:
        base = statistics.median(by[(mib, "layout")])
        line = "  ".join(f"{n}={statistics.median(by[(mib, n)]):.2f}"
                         f"({100 * (statistics.median(by[(mib, n)]) - base) / base:+.1f}%)"
                         for n, _ in VARIANTS)
        print(f"[microbench] {mib:4d} MiB  {line}")


if __name__ == "__main__":
    main()
