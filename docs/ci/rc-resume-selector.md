# Replay RC checkpoints offline

Run `python3 tests/test_nightly_rc_resume_selector.py -v`. The fixture shows how to call
`scripts/rc_resume_selector.py` with synthetic evidence. Nothing here reads Actions,
opens archives, runs a build or grants release authority.

Pass `select(candidate, resume_from, lanes)` a pinned RC identity and a map from
each requested architecture to two stage maps, independent expected pins and
observed receipts. `Pin.archive` is the ZIP SHA-256. `Pin.payload` is the extracted
product SHA-256, or the same final DMG digest for smoke and publication.

Choose compile, prepare, sign, notarize, smoke or publish. Every preceding stage
must match. The plan skips the verified prefix and returns one next step per
architecture. A missing upstream key, conflicting record or pending submission
blocks that lane. Resolve that key or explicitly plan from the first absent stage
with a consistent history. An explicit publish request holds unfinished siblings.
The publisher owns the complete selection policy and every write.

## Boundaries before integration

- A retained `cmux-nightly-unsigned-app` can supply more than one architecture
  only with identical pins and observed slices. It still needs preparation.
  A prepared slice, signed app or DMG cannot substitute for that archive.
- The signed-app naming convention follows #85053. Signing and notarization
  still run in the same job. The planner cannot resume an Apple submission.
  A tested DMG digest alone supplies no launch evidence. Universal needs both slices.
- No authenticated adapter exists here. A future reader must establish repository,
  workflow revision, source, run, attempt, job success, artifact identity, expiry,
  digest, parent lineage and actual bytes independently. The fixture's validity,
  signature, submission and launch assertions are never trusted user inputs.
  Missing data can mean “start” only after proving no attempt is in flight.
- This model is scoped to a single RC run. For public reuse the preparation
  owner must separately prove the unsigned product matches the target compile
  contract for each requested slice, including SDK, linkage, Swift defines,
  asset catalog, embedded helpers and dependency fingerprints. Reject unknown
  or incompatible inputs. On a compatible copy, bind the intended public
  version, build, app identity, feed, profile and daemon manifest to the exact
  release tag. Repeat public signing, notarization, package and launch checks.
  Never carry forward an RC signature, ticket or smoke receipt for changed bytes.
