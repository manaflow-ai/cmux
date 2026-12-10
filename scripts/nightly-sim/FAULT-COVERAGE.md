# NIGHTLY / DEV failure-injection coverage

Run `python3 scripts/nightly-sim/fault_matrix.py` to execute the selected real-script fixtures. The existing `sim.py` exercises workflow decisions separately. The manifest `fault-matrix.json` is the coverage ledger; runtime rows are counted only when every referenced executable group passes. A row can still have remaining gaps. Keep graph-only and pending coverage separate from runtime evidence.

The harness strips inherited credentials, uses a temporary HOME/TMPDIR for each group, and allows local Git and loopback HTTP fixtures. It never supplies a production publisher or signing identity. The deny proxy is a defense in depth, not an OS-level sandbox. Do not add a test that needs a real external endpoint, production key, or real release destination. The separate existing CI-scripts anonymous ref check still uses network.

## Failure ledger

| Class | Workflow boundary | Evidence | Level | Checks | Remaining gap |
| --- | --- | --- | --- | --- | --- | --- |
| empty-workspace | nightly.yml / nightly-next-one / Adopt the Nightly build source reservation | #79566; #79529 | graph | claim-exit-127.json | Cold checkout itself is exercised by warm-checkout; exact adoption before checkout still pending #79566/#79529; claim exit 127 is a different failure. |
| missing-dependencies | cmux-next.yml / DEV compile cache and reusable Release product | DEV cache/reuse tests | runtime | dev-cache, dev-product | Cache miss/corruption falls back; missing native dependencies still need fixtures. |
| stale-source-mirror | nightly.yml / Checkout build ref (warm nightly-next builder) | run 45744507889 | runtime | warm-checkout | Real local Git fixtures cover fresh workspace, stale mirror fallback, no-token refusal and repair-pending mirror; actual fleet mirror churn still needs canary. |
| cross-volume | nightly.yml / Build the web bundles (cmux-next) | #79571 | pending | #79571 | Stub EXDEV proof in open PR; require real separate-volume fixture before marking runtime covered. |
| missing-rust-target | nightly.yml / Build the web bundles (cmux-next) | #79571 | pending | #79571 | Test target absent, target install fails, private pinned toolchain succeeds and fails. |
| network-interruption | nightly.yml / warm checkout and artifact downloads | runs 40466772597, 41478567483 | runtime | git-network, artifact-transport | Bounded retry, partial cleanup, stalled-range resume; extend to feed writes. |
| artifact-corruption | NIGHTLY artifact download; DEV CAS/Release reuse; unsigned resume | run 41478567483; unsigned resume digest guard | runtime | artifact-transport, dev-cache, dev-product, unsigned-resume | Digest mismatch, same-length substitution, preserve good cache. |
| queue-starvation | cmux-tui-artifacts.yml / build; nightly.yml / signer routing | #79422 | graph | signer-missing.json | Watchdog + attempt-2 reroute tests pending #79422 and companion main PR. |
| worker-termination | nightly.yml / background build and joins; scripts/dev-build.py | worker dies before status receipt | runtime | worker-kill, dev-worker | Real isolated process group kill; DEV process ownership fixture. |
| interrupted-signing-notary | nightly.yml / notarization and handoff | #79331; cmux-infra#4285 | runtime | notary-handoff, unsigned-resume | Timeout handoff and reject failed/other-channel state; default-keychain and nested staple need separate proof. |
| duplicate-superseded | nightly.yml / concurrency and publish lease | nightly-sim scenarios | graph | duplicate-sha.json, newest-wins.json, two-signers.json, racing-publish.json | Graph only; add actual lease failure and worker crash test. |
| success-without-feed | nightly.yml / upload and readback | 2026-12-10 04:03–04:50Z | graph | silent-success.json, silent-success-with-noise.json, today-2026-12-10-no-publish.json | Graph invariant rejects a successful publisher without a feed or structured skip even with unrelated warning; real feed readback needs a local-store fixture. |
| rollback-resume | nightly-next-rollback.yml; nightly.yml / restore signed or unsigned input | unsigned-resume; rollback tests | runtime | rollback, unsigned-resume, notary-handoff | Local rollback planning and exact-attempt resume; atomic feed write/readback interruption remains open. |

## Adding a regression

1. Record the incident run, exact failed step, host assumptions and source SHA.
2. Reproduce with the historical version or a targeted mutation that removes the fix. Capture the failure signature and ensure the assertion fails.
3. Run the corrected real script with fake external tools or local services; assert exact source identity, expected receipt, no partial publication, and safe cleanup where applicable.
4. Add the scenario and/or exact runtime test selector here. Keep a class pending until the actual boundary is exercised. Record the negative control separately from the positive control.
5. For Apple behavior, actual cross-volume APFS semantics and runner scheduling, retain a small authorized Mac/fleet canary. Never infer real production acceptance from a stub.
