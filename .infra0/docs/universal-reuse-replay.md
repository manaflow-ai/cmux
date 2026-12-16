# Exact-input ARM to universal replay

This is offline R&D, not a workflow or a live reuse receipt. `scripts/ci/universal_reuse_plan.py`
only compares supplied inventories. It never downloads, builds, signs or publishes. Its positive result
is `compatible-offline`, always with `live_verified: false`. A negative result is a proposed
`fallback-full-universal` decision; no production caller consumes it.

## Pinned observations, 2026-12-15

- Nightly [49652413124](https://github.com/manaflow-ai/cmux/actions/runs/49652413124), attempt 1,
  source `e1d77bff536eeb94a8075f5c9879d409edb13f98`, ARM only.
- Frozen RC [49401538246](https://github.com/manaflow-ai/cmux/actions/runs/49401538246),
  source `2e97f08bd44510a47e37a779a0c1eab7df57d653`. Its Intel output cannot be paired with this Nightly.
- Nightly's unsigned prebuild artifact `16934724220`, `cmux-nightly-prebuilt-app-49652413124`,
  is 731,039,637 compressed bytes (697.17 MiB). GitHub ZIP digest:
  `0f7a2628cd1b08943c8ab76935da27d43cf7244b6a9aeccaa5475f9e0bbf0863`.
  This is an artifact ZIP digest, not the embedded tarball digest or a verified local file.
  Its reported expiration is 2026-12-16T21:58:00Z.
- The 16-artifact inventory contains no `cmux-nightly-arm64-product-*` record and no Intel product.
  The existing lookup cannot claim a hit merely because a prebuilt archive exists.
- GitHub's [compile job metadata](https://github.com/manaflow-ai/cmux/actions/runs/49652413124/job/152930996750)
  reports the Release build step at 21:43:47–21:56:44 UTC: **777 seconds (12m57s)**.
  The complete job took 24m49s. These are observed step/job durations, not measured future savings.
  The [signer job](https://github.com/manaflow-ai/cmux/actions/runs/49652413124/job/152948918319)
  installed the prebuilt app and skipped its own Release build. This demonstrates same-run handoff,
  not Nightly-to-RC universal reuse.

## What can be reused

| Work | Exact-input candidate | Work still required |
| --- | --- | --- |
| ARM compiled/linked app and frameworks | Existing unsigned ARM slices | Download, rehash, authenticate producer and compare input/toolchain contracts |
| Intel executable/frameworks | No matching output in selected Nightly | Compile and link x86_64 from **e1d77bff536eeb94a8075f5c9879d409edb13f98** |
| Universal Mach-O | Combine already-linked ARM and Intel slices with lipo | Architecture and ABI validation; merge matching dSYMs and verify UUID correspondence |
| Already-universal dependencies | Keep identical binaries | Verify dependency identity/digest and both architectures |
| Shared resources | Keep identical bytes | Compare inventories; regenerate target icons/identity resources during packaging |
| ARM browser-host and CEF snapshot | Copy permitted ARM-only payloads | Verify the exceptions and target resource inventory |
| Signed Nightly app/DMG | Not a final universal RC package | Target identity, entitlements, signing, notarization and final verification |
| Frozen RC DMGs | Separate retention/publish-only lane | #9132 matches exact tested bytes; it does not authorize recombination |

Successful lipo assembly itself is not a relink. ARM should need no recompile or relink when its full
input contract matches; missing Intel slices still need both. A mismatch keeps the full universal
build fallback. New universal bytes and target identity require fresh signing/notarization. There is
no measured live reusable Mach-O count, reusable byte total, Intel build duration or end-to-end speedup.

## Existing implementation and limits

Inspected infra base `f5ddeae0272d56e8126a23c98659cd1524ba869f`:
`nightly_arm64_product_reuse.py`, `job_input_fingerprint.py`, `nightly_prebuild.py`,
`nightly_release_product_reuse.py`, `lipo_merge_app_bundles.py`, and
`nightly-steps/app-build-release.sh`. The current source includes #9128's recorded-attempt handling.
The existing identity-neutral key deliberately excludes packaging identity and entitlements.
The merger checks architectures, carries ARM-only resources, and merges matching dSYMs best-effort.
It does **not** independently compare ABI contracts, entitlements or shared-resource hashes.
The build shell falls back to full universal on merger failure.

The prototype adds a stricter, independent **offline inventory comparison**, without changing those
paths. A target pins source, architecture-neutral compile inputs, toolchain, flags, intended final
entitlements policy and each producer's repository/run/attempt/job/artifact/archive digest. Every
binary entry supplies its architecture set, content digest, length and a normalized ABI contract hash;
resource entries supply content digest and length. Shared resources must match, already-universal
binaries must be byte-identical, and only the browser-host subtree and architecture-named CEF snapshots
may be unmatched. All stages must be `unsigned-compile`; signed channel artifacts are refused.

**Not yet implemented:** authenticated inventory generation, actual Mach-O load-command/ABI inspection,
entitlements extraction, full bundle/symlink inventory coverage, local archive rehashing and binding of
these inventories to downloaded bytes. Matching supplied hashes does not prove those properties. The
fixture ABI and policy hashes are synthetic. This planner must not be wired into production as a trust
boundary. A future integration needs those producers/validators first, then a same-source Intel output
and native validation. The job-log redirect was forbidden from this Cloud host. Artifact bytes were not downloaded or
unpacked here; no fleet or Mac builds, signing, workflow dispatch or publication occurred.

## Replay

```
python3 -IB cmux/tests/test_universal_reuse_plan.py
python3 -IB cmux/tests/test_rc_packaging_reuse.py
python3 -IB cmux/test_unwired_guards_run.py
```

The first suite runs the planner CLI, the actual `lipo_merge_app_bundles.py` CLI and the actual
`app-build-release.sh` entry point in temporary directories. Xcode, lipo and external build dependencies
are fixture executables; no native compile or Apple signature verification is claimed. It proves:
source/input/toolchain/flags, architecture, ABI, entitlements-policy, resources and pinned provenance
mismatches are refused by the offline planner; positive fixtures merge; real merge-entry rejection
invokes the unchanged full-build fallback; absence of reuse keeps the original universal build path.

Coordination: [#9128](https://github.com/manaflow-ai/cmux-infra/pull/9128) observed head
`0aa5da17ed25fab7bec59fc10a5e37f55fc08c99`; [#9132](https://github.com/manaflow-ai/cmux-infra/pull/9132)
observed head `e0444cb977f4d991c3bbd86063e30a7bb055b6fa`. Scope posted to #9132. Its matcher,
existing TUI handoff, and product `nightly.yml` are unchanged.
