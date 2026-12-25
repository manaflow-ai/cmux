#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Test the R2 workspace delta".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
bash scripts/ci/tests/cargo-target-delta.test.sh
# The delta with rustc's incremental state is over a single PUT's 5 GiB (seed run 45982767555).
bash scripts/ci/tests/r2-cache-multipart.test.sh
# A restore killed by its step timeout left half a cargo target in place (machine channel run 46003645716).
bash scripts/ci/tests/r2-cache-restore.test.sh
# One download per object per metal host, every runner slot reading the host's copy (fleet infra item F).
bash scripts/ci/tests/r2-cache-host-store.test.sh
# Why: 2026-11-29-at-land-2.md
bash scripts/ci/tests/cargo-groups-memory.test.sh
# The same cap for a single cargo build (repro-capsule journey job 140983092431).
bash scripts/ci/tests/cargo-mem-jobs.test.sh
# Why: 2026-11-29-at-land-2.md
bash scripts/ci/tests/cargo-mem-env.test.sh
# Thin legs get incremental back only with 24 GiB; a 14 GiB slot SIGKILLed acpmux under it (#65225).
bash scripts/ci/tests/thin-incremental.test.sh
# acpmux and cmux-tui-core compiling at once went past cloud-journey-pr's 14 GiB runner (run 46147374990).
bash scripts/ci/tests/rustc-heavy-lock.test.sh
