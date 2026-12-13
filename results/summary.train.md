# BOLT prefetch insertion: measurements (train data set)

Times are medians of interleaved rounds, in seconds.
raw = unoptimized binary, obolt = original BOLT (code layout only),
prefetch = the same BOLT run with `--prefetch-insertion=hot`
and `--prefetch-distance=8`.

| workload | data | raw | original BOLT | BOLT+prefetch | vs raw | vs original BOLT |
| --- | --- | --- | --- | --- | --- | --- |
| 854.graph500_s (graph traversal) | train | 48.710 | 47.238 | 46.386 | -4.77% | -1.80% |
| 816.nab_s (molecular dynamics) | train | 74.380 | 74.530 | 74.588 | +0.28% | +0.08% |
| 782.lbm_r (3D streaming stencil) (not applicable) | train | 43.214 | 42.991 | 43.045 | -0.39% | +0.13% |
| 734.vpr_r (FPGA place and route) | train | 42.523 | 42.238 | 41.940 | -1.37% | -0.71% |

Prefetches inserted by the pass:

| workload | data | prefetches | .text differs from original BOLT |
| --- | --- | --- | --- |
| 854.graph500_s (graph traversal) | train | 6 | yes |
| 816.nab_s (molecular dynamics) | train | 6 | yes |
| 782.lbm_r (3D streaming stencil) | train | 0 | no |
| 734.vpr_r (FPGA place and route) | train | 43 | yes |
