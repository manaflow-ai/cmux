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

## Test publication without a deployment

Run `python3 -IB tests/test_stable_candidate_preview.py CandidatePublish`.
It calls `scripts/stable_candidate_publish.py` with a synthetic object store.
Pass `publish` a list of packages, each with only the nine pins in
`stable-candidate-preview.yml`. Selection accepts any subset of ARM64, Intel
and universal with distinct artifacts from one run, attempt, workflow revision,
source and build. An unsupported destination stops the entire selection
before any writes. Select ARM64 alone to publish that lane independently.
It verifies the producer, both launch results, and the NEXT Sparkle signature
on the pinned DMG. It checks the crash baseline against the current feed,
checks both rollback ledgers and the canary, and asks for the current Sentry
verdict. A lost feed compare-and-swap ends the attempt. Retry with the same
pins. Matching objects are reused and conflicting ones stop the retry.

Only the ARM64 `stable-next-signed` handoff has these receipts. The version
RC is `com.cmuxterm.app.rc` and its prepare mode omits the signed appcast.
NEXT Stable needs `com.cmuxterm.app.nightly.cmux-next-stable` and a signed
`appcast-arm64.xml`. An Intel or universal release needs a corresponding
Stable producer, slice verification, launch evidence and approved feed route.
Never relabel an RC or substitute another lane's source or digest.

There is no live dispatch in this change. To deploy, register a manual
`stable-candidate-publish.yml` and deliver its reviewed code to protected
`nightly-next`, the only branch allowed by `release-next`. Keep the preview
on `main` read-only. Use the existing owned Linux publish runner and concurrency
group. Bind the helper to repository GETs with Actions and contents read access,
the reviewed `stable_next.merge_feed`, the existing Sentry policy and the
conditional R2 writer. Supply only the existing publish credentials in the
protected job. Object creation must be write-once, feed replacement must match
the original SHA-256, and only a confirmed missing object may return `None`.
Verify the public feed after the origin readback. No signing key is needed.

## Public release handoffs

The original manual `release.yml` run uses the public `com.cmuxterm.app` identity and
GitHub latest feed. On a branch, it also [embeds the branch name as the SSH
daemon release tag](https://github.com/manaflow-ai/cmux/blob/7aca6513865c32dfd73d8fa9216af6e1c1355fb5/.github/workflows/release.yml#L868-L882)
before signing. [Run 49676786085](https://github.com/manaflow-ai/cmux/actions/runs/49676786085)
therefore targets `rc%2Fv2.0.0-latest` in the embedded download URLs. Changing
an external appcast cannot retarget a signed Info.plist to `v2.0.0`. The tag
also resolves to `09baa46f99f8`, while the run uses `7aca6513865c`.
The manual job retains `cmux-release-variant-*` for one day. Only a tag push
enters that revision's `publish-release` job.

### Generate the public publisher input

This path requires a protected RC commit with the [tag routing change](https://github.com/manaflow-ai/cmux/pull/85066)
and a publisher on main that recognizes its exact workflow and helper files.
A release prepared on an older RC does not gain this behavior when main changes.

1. In the manual Release workflow, set `prepare_tag` to the intended unused
   version, `prepare_sha` to the full RC commit, and `prepare_draft_id` to
   the existing private draft for that tag and exact commit. Select `all` or
   `universal`. Sparkle 2.8.1 requires a universal first item on public latest.
2. After staging completes, an authorized version-tag push at that commit
   checks the receipts on Linux and stops before any Mac build. Copy the
   candidate JSON from its summary. Without a matching draft preparation,
   a tag still runs the ordinary release build. Ambiguous or incomplete
   staging stops both paths.
3. In [Publish a prepared public macOS release](https://github.com/manaflow-ai/cmux/actions/workflows/publish-prepared-release.yml)
   on protected main, paste the JSON into `candidate`. The default `check`
   mode verifies live draft assets, the tag target, signed release evidence,
   and feed preconditions without writing. Only explicit `publish` mode
   finalizes the draft. Keep the original JSON for retries.

To generate the JSON directly from a known preparation, use its exact
checkout and a GitHub CLI session with Actions read access. Substitute
the real run ID and attempt for these example numbers.

```sh
python3 -IB .github/scripts/public_release_tag.py --run 23 --attempt 2
```

The command reads the receipt ZIPs and package digests. It uses the three
appcast SHA-256 digests on the latest public GitHub release as the expected
old feed pins. The publisher independently compares them with R2 before
writing. The generator never downloads DMGs or writes to GitHub or R2. Generate the input within the one-day artifact retention window.
If an old feed changed, investigate the intervening publication before using
new pins. Never retarget a tag to make an older preparation match.
