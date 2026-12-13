#!/usr/bin/env python3
"""Render the current figures and tables of design_document.md.

End-to-end data comes from results/bench.{test,train}.txt (written by
docker/scripts/bench.sh); the controlled microbenchmark comes from
design_document/assets/data/microbench.csv.

    figures.py                             # render assets/*.svg|png + tables.md

No third-party dependency: the charts are written as SVG directly and
rsvg-convert (if installed) rasterizes them to PNG for viewers that do not
display SVG.
"""

import collections
import csv
import os
import shutil
import statistics
import subprocess

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
DATA = os.path.join(ROOT, "design_document", "assets", "data")
RESULTS = os.path.join(ROOT, "results")
OUT = os.path.join(ROOT, "design_document", "assets")

C_RAW, C_BOLT, C_PREF = "#9aa5b1", "#4c78a8", "#e45756"
C_GOOD, C_BAD = "#2e8b57", "#c0392b"
C_GRID, C_TEXT, C_MUTED = "#d9dde1", "#24292f", "#57606a"

LABEL = {"raw": "raw", "obolt": "original BOLT", "prefetch": "BOLT+prefetch"}
COLOUR = {"raw": C_RAW, "obolt": C_BOLT, "prefetch": C_PREF}
BENCH_LABEL = {"graph500": "854.graph500_s", "nab": "816.nab_s",
               "lbm": "782.lbm_r", "vpr": "734.vpr_r",
               "tealeaf": "811.tealeaf_s", "sqlite": "708.sqlite_r"}
FONT = "DejaVu Sans, Helvetica, Arial, sans-serif"


def esc(s):
    return (str(s).replace("&", "&amp;").replace("<", "&lt;")
            .replace(">", "&gt;"))


class SVG:
    def __init__(self, width, height):
        self.w, self.h = width, height
        self.body = []

    def rect(self, x, y, w, h, fill, stroke="none"):
        self.body.append(f'<rect x="{x:.1f}" y="{y:.1f}" width="{max(w, 0):.1f}" '
                         f'height="{max(h, 0):.1f}" fill="{fill}" stroke="{stroke}"/>')

    def line(self, x1, y1, x2, y2, stroke=C_GRID, width=1):
        self.body.append(f'<line x1="{x1:.1f}" y1="{y1:.1f}" x2="{x2:.1f}" '
                         f'y2="{y2:.1f}" stroke="{stroke}" stroke-width="{width}"/>')

    def text(self, x, y, s, size=12, anchor="start", fill=C_TEXT,
             weight="normal"):
        self.body.append(f'<text x="{x:.1f}" y="{y:.1f}" font-size="{size}" '
                         f'font-family="{FONT}" text-anchor="{anchor}" '
                         f'fill="{fill}" font-weight="{weight}">{esc(s)}</text>')

    def polyline(self, pts, colour, width=2):
        self.body.append('<polyline fill="none" stroke="%s" stroke-width="%d" '
                         'points="%s"/>' % (colour, width, " ".join(
                             f"{x:.1f},{y:.1f}" for x, y in pts)))

    def circle(self, x, y, r, colour):
        self.body.append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="{r}" fill="{colour}"/>')

    def legend(self, x, y, items):
        for name, colour in items:
            self.rect(x, y - 9, 11, 11, colour)
            self.text(x + 15, y, name, size=11)
            x += 15 + 8 * len(name) + 22
        return x

    def save(self, name):
        svg = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{self.w}" '
               f'height="{self.h}" viewBox="0 0 {self.w} {self.h}">\n'
               f'<rect width="{self.w}" height="{self.h}" fill="white"/>\n'
               + "\n".join(self.body) + "\n</svg>\n")
        path = os.path.join(OUT, name + ".svg")
        with open(path, "w") as f:
            f.write(svg)
        png = os.path.join(OUT, name + ".png")
        if shutil.which("rsvg-convert"):
            subprocess.run(["rsvg-convert", "-z", "2", "-o", png, path], check=True)
        print(f"[figures] {os.path.relpath(path, ROOT)}")


def load(name):
    return list(csv.DictReader(open(os.path.join(DATA, name + ".csv"))))


def groups(rows, keys, value="seconds"):
    d = collections.defaultdict(list)
    for r in rows:
        d[tuple(r[k] for k in keys)].append(float(r[value]))
    return {k: (statistics.median(v), min(v), max(v), len(v))
            for k, v in d.items()}


def ticks(lo, hi, target=5):
    span = hi - lo
    if span <= 0:
        return [lo]
    raw = span / target
    mag = 10 ** (len(str(int(abs(raw)))) - 1) if raw >= 1 else 0.1
    for m in (1, 2, 2.5, 5, 10, 20):
        if raw <= mag * m:
            step = mag * m
            break
    out, v = [], (int(lo / step) - 1) * step
    while v <= hi + step * 0.001:
        if v >= lo - step * 0.001:
            out.append(round(v, 10))
        v += step
    return out


def fmt_pct(v):
    if abs(v) < 0.005:
        return "0.00%"
    return f"{v:+.2f}%"


# --- horizontal divergent bars --------------------------------------------

def hbar_panel(s, x0, y0, width, rows, vmax, title=None, rowh=26, label_w=200,
               note=None):
    """rows: [(label, value_in_percent, extra_text)]"""
    if title:
        s.text(x0, y0, title, size=13, weight="bold")
        y0 += 12
    plot_l, plot_r = x0 + label_w, x0 + width - 60
    zero = plot_l + (plot_r - plot_l) / 2
    scale = (plot_r - plot_l) / 2 / vmax
    top = y0 + 8
    h = rowh * len(rows)
    for t in ticks(-vmax, vmax):
        x = zero + t * scale
        s.line(x, top, x, top + h + 6, C_GRID)
        s.text(x, top + h + 22, "0" if t == 0 else f"{t:+.0f}%", size=10,
               anchor="middle", fill=C_MUTED)
    s.line(zero, top, zero, top + h + 6, "#8b949e", 1)
    for i, (label, value, extra) in enumerate(rows):
        y = top + i * rowh
        s.text(plot_l - 10, y + 14, label, size=12, anchor="end")
        colour = C_GOOD if value < 0 else C_BAD
        s.rect(min(zero, zero + value * scale), y + 3, abs(value * scale),
               rowh - 9, colour)
        tx = zero + value * scale
        if value < 0 and tx - plot_l < 60:
            # the bar reaches the left edge: put the value inside it
            s.text(tx + 6, y + 15, fmt_pct(value), size=11, fill="white",
                   weight="bold")
        else:
            s.text(tx + (6 if value >= 0 else -6), y + 15, fmt_pct(value),
                   size=11, anchor="start" if value >= 0 else "end",
                   fill=colour, weight="bold")
        if extra:
            s.text(plot_l - 10, y + 27, extra, size=9, fill=C_MUTED,
                   anchor="end")
    if note:
        s.text(x0, top + h + 38, note, size=10, fill=C_MUTED)
    return top + h + 45


# --- vertical grouped bars -------------------------------------------------

def vbar_panel(s, x0, y0, width, group_labels, series, vmax, title=None,
               height=170, fmt="{:.2f}", unit="", show_values=False, vmin=0.0):
    """series: [(name, colour, [value per group])]"""
    if title:
        s.text(x0, y0, title, size=13, weight="bold")
        y0 += 14
    plot_t, plot_b = y0 + 16, y0 + height
    y_of = lambda v: plot_b - (v - vmin) / (vmax - vmin) * (plot_b - plot_t)
    for t in ticks(vmin, vmax):
        y = y_of(t)
        s.line(x0, y, x0 + width, y, C_GRID)
        s.text(x0 - 8, y + 4, f"{t:g}{unit}", size=10, anchor="end", fill=C_MUTED)
    if vmin < 0:
        s.line(x0, y_of(0), x0 + width, y_of(0), "#8b949e", 1)
    gw = width / len(group_labels)
    bw = min(28.0, gw / (len(series) + 1.2))
    for i, gl in enumerate(group_labels):
        gx = x0 + i * gw
        for j, (name, colour, vals) in enumerate(series):
            v = vals[i]
            bx = gx + (gw - bw * len(series)) / 2 + j * bw
            y0b, y1b = y_of(max(v, 0)), y_of(min(v, 0))
            s.rect(bx, y0b, bw - 2, max(y1b - y0b, 0.5), colour)
            if show_values and abs(v) >= (0.5 if unit == "%" else 0.005):
                s.text(bx + bw / 2 - 1, min(y0b, y1b) - 5, fmt.format(v), size=9,
                       anchor="middle", fill=C_MUTED)
        s.text(gx + gw / 2, plot_b + 18, gl, size=12, anchor="middle")


# --- figure 1: end-to-end --------------------------------------------------

def load_results():
    """Read the authoritative medians written by docker/scripts/bench.sh."""
    rows = []
    for ds in ("test", "train"):
        path = os.path.join(RESULTS, f"bench.{ds}.txt")
        if not os.path.exists(path):
            continue
        for line in open(path):
            bench, dataset, raw, obolt, prefetch = line.split()
            for variant, value in (("raw", raw), ("obolt", obolt),
                                   ("prefetch", prefetch)):
                rows.append({"bench": bench, "dataset": dataset,
                             "variant": variant, "seconds": value})
    return rows


def fig_e2e():
    rows = load_results()
    m = groups(rows, ["bench", "dataset", "variant"])
    pairs = sorted({(r["bench"], r["dataset"]) for r in rows},
                   key=lambda p: (p[0] != "graph500", p[0], p[1]))
    data = []
    for b, ds in pairs:
        o, p = m[(b, ds, "obolt")][0], m[(b, ds, "prefetch")][0]
        data.append((f"{BENCH_LABEL[b]} ({ds})", 100 * (p - o) / o,
                     f"raw {m[(b, ds, 'raw')][0]:.2f}s  original BOLT {o:.2f}s  "
                     f"prefetch {p:.2f}s"))
    vmax = max(max(abs(d[1]) for d in data) * 1.2, 1.0)
    s = SVG(780, 70 + 40 * len(data) + 60)
    s.text(210, 26, "runtime relative to original BOLT (median of interleaved "
           "rounds)", size=12, fill=C_MUTED)
    hbar_panel(s, 30, 42, 730, data, vmax, rowh=40,
               note="negative = BOLT+prefetch is faster; absolute medians are "
                    "shown under each workload name")
    s.save("fig-e2e")


# --- figure 2: microbenchmark ---------------------------------------------

def fig_microbench():
    rows = load("microbench")
    m = groups(rows, ["working_set_mb", "variant"], value="ns_per_access")
    sets = ["2", "32", "128"]
    variants = ["layout", "prefetch-8", "prefetch-16"]
    colours = {"layout": C_BOLT, "prefetch-8": C_PREF, "prefetch-16": "#f2a154"}
    s = SVG(760, 520)
    s.text(70, 26, "single gather loop: nanoseconds per gather access (median of "
           "9 rounds)", size=13, weight="bold")
    series = [(v, colours[v], [m[(ws, v)][0] for ws in sets]) for v in variants]
    vmax = max(m[(ws, v)][0] for ws in sets for v in variants) * 1.2
    vbar_panel(s, 70, 56, 560, [f"{ws} MiB data" for ws in sets], series, vmax,
               height=150, fmt="{:.2f}", show_values=True)

    cnt = groups(load("microbench_counters"), ["working_set_mb", "variant", "event"],
                 value="value")
    events = [("cycles", "cycles"), ("instructions", "instructions"),
              ("LLC-load-misses", "LLC misses")]
    s.text(70, 268, "same loop with 128 MiB of data, relative to code layout only",
           size=13, weight="bold")
    rel = []
    for ev, label in events:
        base = cnt[("128", "layout", ev)][0]
        rel.append((label, (cnt[("128", "prefetch-8", ev)][0] - base) / base * 100))
    rel_series = [("prefetch-8", C_PREF, [v for _, v in rel])]
    lo = min(0.0, min(v for _, v in rel) * 1.3)
    hi = max(0.0, max(v for _, v in rel) * 1.3)
    vbar_panel(s, 70, 300, 560, [label for label, _ in rel], rel_series, hi,
               height=130, fmt="{:+.1f}%", unit="%", show_values=True, vmin=lo)
    s.legend(70, 500, [(LABEL["obolt"], C_BOLT), ("prefetch-8 (D=8)", C_PREF),
                       ("prefetch-16 (D=16)", "#f2a154")])
    s.save("fig-microbench")


# --- tables ---------------------------------------------------------------

def tables():
    e2e = load_results()
    m = groups(e2e, ["bench", "dataset", "variant"])
    pairs = sorted({(r["bench"], r["dataset"]) for r in e2e},
                   key=lambda p: (p[0] != "graph500", p[0], p[1]))
    out = ["# Measurements used by design_document.md", "",
           "End-to-end medians from `results/bench.{test,train}.txt`;",
           "the microbenchmark is the independent single-gather experiment.", "",
           "| workload | data | raw | original BOLT | BOLT+prefetch | vs raw | vs original BOLT |",
           "| --- | --- | --- | --- | --- | --- | --- |"]
    for b, ds in pairs:
        raw = m[(b, ds, "raw")][0]
        ob = m[(b, ds, "obolt")][0]
        pf = m[(b, ds, "prefetch")][0]
        out.append(f"| {BENCH_LABEL[b]} | {ds} | {raw:.3f} | {ob:.3f} | "
                   f"{pf:.3f} | {100 * (pf - raw) / raw:+.2f}% | "
                   f"**{100 * (pf - ob) / ob:+.2f}%** |")
    out += ["", "| working set | layout (ns/gather) | D=8 | D=16 |",
            "| --- | --- | --- | --- |"]
    micro = groups(load("microbench"), ["working_set_mb", "variant"], "ns_per_access")
    for mb in ("2", "32", "128"):
        base = micro[(mb, "layout")][0]
        d8 = micro[(mb, "prefetch-8")][0]
        d16 = micro[(mb, "prefetch-16")][0]
        out.append(f"| {mb} MiB | {base:.2f} | {d8:.2f} "
                   f"({100 * (d8 - base) / base:+.1f}%) | {d16:.2f} "
                   f"({100 * (d16 - base) / base:+.1f}%) |")
    text = "\n".join(out)
    with open(os.path.join(OUT, "tables.md"), "w") as f:
        f.write(text + "\n")
    print(text)


def main():
    for fn in (fig_e2e, fig_microbench, tables):
        fn()


if __name__ == "__main__":
    main()
