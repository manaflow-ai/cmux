# nightly.yml: the signer's delta run makes no GitHub call

RFD 0217, "signer only signs, compile anywhere": a job on the signing Mac runs signing steps and nothing else.
Before this change `generate-nightly-deltas` fetched the delta bases (the earlier builds' DMGs) from the GitHub
release a second time, after `build-nightly-deltas` had already fetched them on a pool Mac. For that fetch the
signer job minted the release App token, put the gh wrappers on PATH and waited through GitHub API rate limits:
three steps that sign nothing.

Now `build-nightly-deltas` (keyless, `NIGHTLY_DELTAS_PREBUILD_ONLY=1`) moves the bases it fetched, with their
upload dates (`dates.json`), into `nightly-delta/prebuilt/bases/` and uploads them with the prebuilt deltas.
`generate-nightly-deltas` downloads that artifact as before and passes `SPARKLE_PREBUILT_BASES_DIR`, so
`scripts/ci/generate-nightly-deltas.sh` takes the handed bases and makes no GitHub call. The three gh setup steps
and the job's `GH_TOKEN` are gone.

- The bases are bytes `generate_appcast` diffs and signs, the same trust as the prebuilt deltas beside them.
  `drop-previous-nightlies-with-other-sparkle-key.sh` still checks each base's key on the signer.
- Only regular files named like an earlier build of this variant are taken; a symlink anywhere in the handed
  directory refuses all of them.
- No handed bases (the prebuild was skipped or its upload failed): the build keeps its full-only feed. A delta
  is never worth failing a nightly, and the signer does not fall back to fetching.
