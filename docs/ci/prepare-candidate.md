# Inspect a Nightly or RC candidate

Run `python3 -I scripts/prepare_candidate_plan.py < candidate.json` in a reviewed
checkout. It reads GitHub Actions metadata and logs with the existing GitHub CLI.
It does not build, sign, dispatch, download a package, or publish. The output is
diagnostic. A successful check confers no release authority.

For example, the following request selects one real ARM artifact. This historical
example will stop matching when its logs or artifact expire.

```json
{
  "track": "nightly-next",
  "run_id": 49640123868,
  "attempt": 1,
  "workflow_sha": "7ad81643fce47b789cc88fc0ef7be5ee2a839a84",
  "source_sha": "7ad81643fce47b789cc88fc0ef7be5ee2a839a84",
  "build": "4964012386801",
  "variants": "arm64",
  "artifacts": {
    "arm64": {
      "id": 16931049787,
      "zip_sha256": "7e383a1c1dad8f8401067a5157ad9d30db7d4b5f53409bcf52d7f49099b39c4e",
      "dmg_sha256": "777242443ff238e61650ff3990b80cd3c198c261523f997247738fb482be1285"
    }
  }
}
```

Use the producer run head for `workflow_sha` and the resolver's built SHA for
`source_sha`. Supply the ID and GitHub ZIP digest of each selected
`cmux-nightly-variant-<arch>` and the matching tested digest of its immutable DMG.
The planner checks run and attempt identity, the source resolution, the notary
and verification steps, the upload ID and test evidence. It refuses mixed
sources, changed digests and unexpected refs. Missing or changed receipt formats
can prevent a match. It does not prove Mach-O slices or inspect signatures.

| Track | Existing build routes | Planner selection |
| --- | --- | --- |
| `nightly-next` | The one-job route produces ARM64. The matrix can also produce Intel as an optional lane. | `arm64`, `x86_64`, `split` |
| `rc` | Version branches `rc/vX.Y.Z` support single variants, split or all three. Auto normally selects split. | `arm64`, `x86_64`, `universal`, `split` |
| Stable | Currently signs, smokes and serves ARM64 only. | Separate Stable preview of an already signed package |

For `split`, supply independent entries for `arm64` and `x86_64`. A missing Intel
entry is unfinished. A conflicting Intel receipt is rejected. Both leave a
matched ARM result intact and return a nonzero status for the pair. A universal
DMG has one identity and cannot stand in for two thin DMGs. No selection falls
back to the newest run. Arbitrary commits and unsigned dry builds can be used
for compilation experiments outside this planner.

## Proposed split between preparation and publication

These jobs are a design for follow-up work. This change adds neither job.

1. **prepare-candidate** runs manually from a protected workflow revision.
   The existing `nightly.yml` option `build_only` measures an unsigned compile.
   To retain finished packages, use the matrix's signed variant upload and
   `verify-final-dmg-nightly` tested digest before `publish-nightly`. For the
   one-job path, stop after final DMG verification, smoke and required matrix
   checks, before requesting a write token or running any publication step.
   Store the DMG here. Its current variant can be reconstructed from R2 after
   the feed write, which cannot support independent preparation.
2. A Nightly or RC package needs the final Stable identity, signing,
   notarization, stapling and tests on the resulting bytes. Reuse the Stable
   sign handoff and both smoke outputs. Retain the signed DMG, signed appcast
   item and per-architecture receipt after both tests match its digest.
   Use immutable, attempt-specific artifact IDs. Include the repository,
   workflow revision, actor, run and attempt, resolved source, build, identity,
   verified slices, signing and test job IDs, digests and expiration.
   Retry only a missing lane. Recheck every referenced receipt and reject
   mismatched sources or expired artifacts. Never treat log text as approval.
3. **publish-candidate** requires a separate explicit selection of those
   retained IDs. There is no push, branch-creation, completion or schedule
   trigger from preparation. Recheck trusted producer and artifact identity,
   signatures, architecture, both smoke digests, live pull and canary state,
   crash checks and monotonic feed order. Only the final guarded publish job
   may receive feed or release write credentials. Reuse the existing feed
   compare-and-swap and rollback rules. Retry a failed write from the same
   retained package after checking live state again.

The default branch currently schedules the tick at minute 5 of hours 04–14 UTC
and checks the Los Angeles night window before dispatching on `nightly-next`.
The `release-next` environment permits only `nightly-next`. Before enabling the
split, isolate signing and publishing permissions. A read-only workflow on
`main` neither changes that policy nor makes signing credentials available.
