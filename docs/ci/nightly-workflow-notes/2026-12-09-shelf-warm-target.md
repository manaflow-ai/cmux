# nightly.yml: shelf-warm-target

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `check-nightly-app-store-shelf`, before Keep the shelf build in the runner's stable target dir.

Why: the R2 seed's key hashes the workspace path, and every elastic runner slot has its own, so this job
missed the seed and compiled about 690 crates cold: 45 min and cut on a loaded runner (nightly runs
48096817891 and 48114731212, 2026-12-08). The runner's stable target dir (scripts/ci/fleet-rust-cache.sh,
as reload-build.yml uses) and a CARGO_HOME beside it keep the last nightly's build on the runner, so the
next build commit compiles only what changed. Before the seed restore: a warm target takes no R2 target,
and the registry lands in the stable CARGO_HOME. Detector: tests/test_ci_nightly_shelf_warm_target.py.
