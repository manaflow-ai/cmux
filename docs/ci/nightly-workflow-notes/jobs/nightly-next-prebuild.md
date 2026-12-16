# nightly.yml, job `nightly-next-prebuild`: why its steps are as they are

nightly.yml carries one `# Why:` line per job, pointing here; each step's notes are listed below, in file order (2026-12-14, RFD 0217: per-step `# Why:` lines kept the file on its 480,000-byte guard, tests/test_ci_workflow_file_size.py; tests/test_nightly_why_index.py keeps it this way).

- the job: [2026-12-03-nightly-next-prebuild.md](../2026-12-03-nightly-next-prebuild.md)
- the job: [2026-11-29-nightly-next-prebuild.md](../2026-11-29-nightly-next-prebuild.md)
- the job: [nightly-next-prebuild.md](../nightly-next-prebuild.md)
- `runs-on`: [2026-12-03-nightly-next-prebuild-runs-on.md](../2026-12-03-nightly-next-prebuild-runs-on.md)
- step *clear-stale-git-locks-self-hos-2: [2026-12-11-the-overlay-runs-once-after-the.md](../2026-12-11-the-overlay-runs-once-after-the.md)
- step `Cache Zig packages`: [2026-12-03-prebuild-zig-packages.md](../2026-12-03-prebuild-zig-packages.md)
- step `&one-product-no-handoff`, `GH_TOKEN_SPARES`: [2026-12-10-the-handoff-reads-go-out-on-the-ci-pool-l7039.md](../2026-12-10-the-handoff-reads-go-out-on-the-ci-pool-l7039.md)
- step `&one-product-no-handoff`, `NIGHTLY_NEXT_PREBUILD`: [2026-12-13-nightly-next-prebuild-l7859.md](../2026-12-13-nightly-next-prebuild-l7859.md)
- step *x37: [x37.md](../x37.md)
- step `Stop when nightly-next-one stopped waiting for this prebuild`: [2026-12-11-prebuild-asks-gate-before-tree-wait.md](../2026-12-11-prebuild-asks-gate-before-tree-wait.md)
- step `Stop when nightly-next-one stopped waiting for this prebuild`: [2026-12-09-prebuild-regate.md](../2026-12-09-prebuild-regate.md)
- step `Pack the prebuilt app`, `CMUX_BUILD_CLEAN_ENV`: [2026-12-11-build-clean-env.md](../2026-12-11-build-clean-env.md)
- step `Expect this job's digest`: [2026-12-11-signer-digest.md](../2026-12-11-signer-digest.md) (checked here, off the signer)
- step `Seed the direct LAN handoff`: [2026-12-12-nightly-next-prebuild.md](../2026-12-12-nightly-next-prebuild.md)
- step `Record arm64 product for RC reuse`: [2026-12-12-rc-arm64-product-reuse.md](../2026-12-12-rc-arm64-product-reuse.md)
- step `Restore the published web bundles (cmux-next)`: [nightly-workflow-notes.md#note-56](../../nightly-workflow-notes.md#note-56)
