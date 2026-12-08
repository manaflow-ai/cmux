# nightly-next-prebuild: the Release compile leaves the signer Macs

Leo, 2026-12-08: "STOP HAVING THE FUCKING MACS FO ANYTHING BUT SIGN / DO THE BUILDS THE COMPILES ELESEWHERE / OTHER MACS".
Leo, 2026-12-08: "OVERLAP NOW".

Before this change, `nightly-next-prebuild` ran only on the compile-only guest runner of the signer Mac that the pick
chose (`guest_pin`), so the compile still used that Mac's cores. No signer has a guest runner, so with
`vars.NIGHTLY_NEXT_PREBUILD` on the job was skipped and `nightly-next-one` compiled on the signer anyway.

nightly-next-one on the signer Macs, successful runs 2026-12-05 to 12-08 (p50 minutes; the job, the Release build
step, and "Set up runner", which is the wait for the whole Mac):

| signer | n | job | Release build | Set up runner |
|---|---|---|---|---|
| ultra1 | 20 | 30.5 | 6.1 | 0.1 |
| cmux32 | 28 | 34.7 | 11.4 | 0.1 |
| cmux15 | 11 | 44.1 | 14.2 | 0.6 |
| cmux14 | 1 | 81.1 | 21.1 | 31.7 |
| cmux30 | 2 | 88.0 | 23.3 | 19.3 |

Now:

- `runs-on` is the nightly-only build pool (`vars.CI_NIGHTLY_ONLY_RUNNER`, else `glaeda-nightly-only-m4pro`). These are
  owned, nightly-only runners that already run `decide`, the picks and, in the split mode, `build-nightly-app`. No
  signer Mac carries the label.
- The job no longer needs the signer pick or its guest pin, so it starts right after resolve and source admission,
  alongside the pick. It is skipped when admission finds the source already published, and it runs only on the
  `nightly-next` track (rc and classic are unchanged).
- `nightly-next-one` keeps its own seam (`nightly_prebuild.py take`): it waits for the archive, installs it, skips
  every compile step, and holds the signer only for codesign, notarize, DMG, smoke and publish. With no archive (the
  flag is off, or the job failed, did not start within 90 s of the take step, or did not finish within 25 min), it
  compiles itself, as before. That fallback keeps a nightly from stalling when the build pool is down.

To roll back, set `vars.NIGHTLY_NEXT_PREBUILD` to anything but `on`.
