# Measurements used by design_document.md

End-to-end medians from `results/bench.{test,train}.txt`;
the microbenchmark is the independent single-gather experiment.

| workload | data | raw | original BOLT | BOLT+prefetch | vs raw | vs original BOLT |
| --- | --- | --- | --- | --- | --- | --- |
| 854.graph500_s | test | 5.251 | 5.242 | 5.061 | -3.62% | **-3.45%** |
| 854.graph500_s | train | 48.710 | 47.238 | 46.386 | -4.77% | **-1.80%** |
| 782.lbm_r | test | 4.468 | 4.464 | 4.469 | +0.02% | **+0.11%** |
| 782.lbm_r | train | 43.214 | 42.991 | 43.045 | -0.39% | **+0.13%** |
| 816.nab_s | test | 1.182 | 1.174 | 1.173 | -0.76% | **-0.09%** |
| 816.nab_s | train | 74.380 | 74.530 | 74.588 | +0.28% | **+0.08%** |
| 734.vpr_r | test | 17.898 | 17.795 | 17.792 | -0.59% | **-0.02%** |
| 734.vpr_r | train | 42.523 | 42.238 | 41.940 | -1.37% | **-0.71%** |

| working set | layout (ns/gather) | D=8 | D=16 |
| --- | --- | --- | --- |
| 2 MiB | 2.35 | 2.59 (+10.3%) | 2.41 (+2.9%) |
| 32 MiB | 8.96 | 10.71 (+19.6%) | 9.24 (+3.2%) |
| 128 MiB | 10.77 | 11.61 (+7.8%) | 10.89 (+1.1%) |
