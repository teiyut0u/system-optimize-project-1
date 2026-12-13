# BOLT prefetch insertion: measurements (test data set)

Times are medians of interleaved rounds, in seconds.
raw = unoptimized binary, obolt = original BOLT (code layout only),
prefetch = the same BOLT run with `--prefetch-insertion=hot`
and `--prefetch-distance=8`.

| workload | data | raw | original BOLT | BOLT+prefetch | vs raw | vs original BOLT |
| --- | --- | --- | --- | --- | --- | --- |
| 854.graph500_s (graph traversal) | test | 5.251 | 5.242 | 5.061 | -3.62% | -3.45% |
| 816.nab_s (molecular dynamics) | test | 1.182 | 1.174 | 1.173 | -0.76% | -0.09% |
| 782.lbm_r (3D streaming stencil) (not applicable) | test | 4.468 | 4.464 | 4.469 | +0.02% | +0.11% |
| 734.vpr_r (FPGA place and route) | test | 17.898 | 17.795 | 17.792 | -0.59% | -0.02% |

Prefetches inserted by the pass:

| workload | data | prefetches | .text differs from original BOLT |
| --- | --- | --- | --- |
| 854.graph500_s (graph traversal) | test | 6 | yes |
| 816.nab_s (molecular dynamics) | test | 6 | yes |
| 782.lbm_r (3D streaming stencil) | test | 0 | no |
| 734.vpr_r (FPGA place and route) | test | 43 | yes |
