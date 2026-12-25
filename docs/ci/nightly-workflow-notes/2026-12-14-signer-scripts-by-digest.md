# nightly.yml: signer jobs admit their scripts by digest

RFD 0217, "signer only signs, compile anywhere": a job on the signing Mac runs signing steps and nothing else.
Before this change `nightly-next-pkg` and `generate-nightly-deltas` each minted a git token on the signer and
made a sparse checkout of the build ref, just to read a few scripts.

Now the pool job `resolve-nightly-cmux-tui-client` packs the scripts those jobs need (`git archive` of the
workflow commit, step `scripts-pack`), uploads the pack as `nightly-scripts-<sha>`, and publishes its sha256 as the
job output `scripts_sha256`. The signer job downloads the pack (`*nightly-scripts-download`) and the
`*admit-signer-scripts` step compares the archive's sha256 with that job output before it unpacks anything.
This follows docs/design/signer-service.md "Content-addressed admit": the signer trusts a digest taken from
GitHub job outputs, never the archive's own claim. It also follows docs/design/owned-ci-secrets.md: the step
declares no git token, so the signer holds none.

- Mismatch: the job fails before any credential is read.
- No pack (the pool job was skipped or its upload failed): the step reads `scripts/` at `$GITHUB_SHA` from the
  host's verified git mirror (`glaeda-verified`, no `glaeda-repair-pending`). No github.com fetch either way.
- Neither: the job fails closed.

The scripts are the workflow commit's (`github.sha`), the same rule `.publish-tooling` already used, not the build
ref's. Both jobs unpack into `$GITHUB_WORKSPACE` (relative `./scripts/ci/...` callers) and `.publish-tooling`.
To give a signer job more scripts, add their paths to the `scripts-pack` archive list.
The anchor's expected digest is `join(needs.*.outputs.scripts_sha256, '')`, the one producer among the job's needs,
so `sign-live-code-variant` and `recover-nightly-next-notarization` reuse it with their own pool producers
(2026-12-14-signer-license-facts.md).
