#!/usr/bin/env python3
"""Render results/bench.<dataset>.txt as a markdown table.

The driver scripts of docker/ write the medians of the interleaved rounds to
results/bench.<dataset>.txt:

    <bench> <dataset> <raw> <original BOLT> <BOLT+prefetch>

This script only formats them and computes the percentages relative to the raw
binary and to original BOLT, so that the numbers quoted in the design document
can be re-derived from the files the container produced.

usage: summarize_results.py [--results DIR]
"""

import argparse
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

LABEL = {
    "graph500": "854.graph500_s（图遍历）",
    "nab": "816.nab_s（分子动力学）",
    "lbm": "782.lbm_r（流式 stencil）",
    "vpr": "734.vpr_r（FPGA 布局布线）",
    "tealeaf": "811.tealeaf_s（热扩散）",
    "sqlite": "708.sqlite_r（SQLite）",
}


def pct(new, base):
    return (new - base) / base * 100.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--results", default=os.path.join(ROOT, "results"))
    args = ap.parse_args()

    rows = []
    for name in sorted(os.listdir(args.results)):
        if not name.startswith("bench.") or not name.endswith(".txt"):
            continue
        for line in open(os.path.join(args.results, name)):
            fields = line.split()
            if len(fields) != 5:
                continue
            bench, dataset, raw, obolt, prefetch = fields
            raw, obolt, prefetch = float(raw), float(obolt), float(prefetch)
            rows.append((bench, dataset, raw, obolt, prefetch))

    if not rows:
        print(f"no bench.*.txt under {args.results}", file=sys.stderr)
        return 1

    print("| workload | data set | raw | original BOLT | BOLT+prefetch | "
          "vs raw | vs original BOLT |")
    print("| --- | --- | --- | --- | --- | --- | --- |")
    for bench, dataset, raw, obolt, prefetch in rows:
        print(f"| {LABEL.get(bench, bench)} | {dataset} | {raw:.3f} | "
              f"{obolt:.3f} | {prefetch:.3f} | {pct(prefetch, raw):+.2f}% | "
              f"**{pct(prefetch, obolt):+.2f}%** |")
    return 0


if __name__ == "__main__":
    sys.exit(main())
