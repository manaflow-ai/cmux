# Unified per-architecture arbitrary-stage resume and pre-warm manifest

Run `python3 tests/test_release_stage_resume.py -v` or invoke `scripts/release_stage_resume.py`
directly with a JSON checkpoint manifest (`schema: "cmux-release-stage-resume/1"`). This planner is
pure and read-only: it never queries GitHub Actions, opens archives, touches signing or notarization
credentials, or writes release assets.

## Canonical stage order

Every release track (`nightly-next`, `rc`, `stable-next`, `release`) and requested architecture
(`arm64`, `x86_64`, `universal`) uses the same six-stage pipeline:

```text
compile -> assemble -> sign -> notarize -> verify -> publish
```

Legacy stage aliases from `scripts/rc_resume_selector.py` (`prepare` -> `assemble`, `smoke` ->
`verify`) are accepted and normalized to the canonical names so existing RC receipts remain
compatible.

## Arbitrary-stage resume (`resume`)

`plan_resume(candidate, resume_from, lanes)` verifies every stage preceding the first absent
checkpoint per architecture:

- Exact `Candidate` identity (`source` 40-hex commit, `track`, `tag`, `version`, `build`, `run`).
- Exact 64-hex `archive` and `payload` SHA-256 digests, positive `attempt` and artifact `id`.
- Strict parent lineage (`previous == receipt.parent`) and monotonic attempt numbers.
- Required Mach-O slices (`("arm64", "x86_64")` for `universal`, `(arch,)` for single-arch; a
  shared universal `compile` archive may supply multiple lanes only with identical pins and slices).
- Stage-specific proof: `notarize` requires the same attempt as `sign`, a non-empty submission ID,
  and `status == "accepted"`; `verify` requires the exact notarized DMG payload digest and launch
  smoke evidence for every required slice; `publish` requires the verified DMG payload digest.
- No duplicate artifact IDs across lanes (except verified shared universal `compile` archives).
- Fail-closed publication barrier: when `resume_from == "publish"`, any blocked architecture holds
  all sibling lanes (`next == "hold"`).

## Credential-free arbitrary-stage pre-warm (`warm`)

`plan_warm(candidate, target_stage, lanes)` computes the exact credential-free pre-warm actions
(`credentials_required: false`) that can be pre-staged ahead of any target stage per architecture:

- If a lane is already verified through `target_stage`, `warm` is `"already-verified"` with zero
  redundant actions.
- If a prerequisite checkpoint is missing, drifted, expired, or untrusted, `warm` is `"blocked"`
  with the exact failing `<arch>/<stage>/<field>` key.
- Otherwise `warm` returns `"ready"` (or `"prerequisite-pending"` when earlier stages must finish
  first) along with the deterministic credential-free warm action list for `target_stage`.

## CLI

```bash
python3 scripts/release_stage_resume.py resume --manifest path/to/manifest.json --stage verify --archs arm64,x86_64 --json
python3 scripts/release_stage_resume.py warm --manifest path/to/manifest.json --stage sign --archs universal --json
```

Exit codes: `0` actionable/complete, `2` one or more lanes blocked or held, `64` invalid CLI or
manifest input.
