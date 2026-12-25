# recover-nightly-next-notarization: its GitHub calls run on the pool, the signer holds no GitHub token

RFD 0217 (Leo, 2026-12-11: "signer only signs, compile anywhere").

The continue step used to download each candidate run's recovery artifact with `gh run download` and check the build's lineage with `gh api` (`nightly-next-recovery-lineage.sh`). For that the signer minted the release App token, installed the gh App-token wrapper and the rate-limit wrapper. None of that is signing.

- `find-nightly-next-recovery` (a pool Mac) now runs `scripts/ci/nightly-steps/recover-stage-pending.sh` when it finds something: for each candidate in the finder's order it downloads the artifact, checks its manifest and checks its lineage, on the job's own token (the finder's release secrets stay the routing App and cmux-bot, `tests/test_nightly_next_recovery.py`). Survivors go to `<run id>/` beside `staged.json`, and the step's `staged` output lists them in the same order.
- The staged directory is uploaded as `nightly-next-recovery-staged` (kept 1 day, overwritten on a re-run attempt) and the signer downloads it into `recovery/`, where the continue loop always read it.
- The signer checks each manifest again (it checks the DMG's sha256 against the manifest), checks both feeds, and notarizes in the same order, so the newest accepted candidate still wins and `newer_stapled_pending` is unchanged. `publish-final-gate.sh` still checks the recovered build's lineage again before anything publishes.
- The signer job keeps only its signing secrets (App Store Connect, the Developer ID certificate, the Sparkle key). It mints no GitHub token and calls no GitHub API; `CANDIDATES` is now `needs.find-nightly-next-recovery.outputs.staged`.
