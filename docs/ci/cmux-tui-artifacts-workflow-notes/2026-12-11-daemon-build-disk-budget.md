This job's own disk need, before the caches land. A pool runner's start hook cleans in line only under
one job's need (17 GiB, CMUX_DISK_JOB_BYTES); this job's build is more: job 139544478509 (warm) had a
17 GiB cmux-tui/target after dropping incremental state and its strip removed 18.4 GiB of workspace
output, and every cold run on 2026-11-26 (jobs 139822655314 139828684050 139840540957 139842323699
139853990320 139880904479) lost its runner "No space left on device" 10-17 min into cargo test. So the
pool's own clean runs again here at 24 GiB (that target, the registry, the save archive), within its
own 120 s bound; it keeps this job's checkout, refuses nothing, and is absent off the pool. It runs before
the disk floor below, which frees only this workspace's target: the other runners' leftovers go first.
