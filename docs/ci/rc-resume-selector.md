# Replay RC checkpoints offline

Run `python3 tests/test_nightly_rc_resume_selector.py -v`. The fixture shows how to call
`scripts/rc_resume_selector.py` with synthetic evidence. The planner never reads Actions,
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

## Retrieve a prepared slice before reserving a signer

On a non-signing machine with existing read access through GitHub CLI, run
`python3 scripts/rc_fetch_prepared.py --help`. Pin one failed Nightly RC push and
the successful preparation job that uploaded the chosen variant. Use the full
source SHA and branch recorded for the run, the artifact ID and ZIP SHA-256
from its upload, and the inner SHA-256 from that job's `nightly-prepared-app`
notice. A fallback job that reused a primary upload is not the producer.

```sh
python3 scripts/rc_fetch_prepared.py --run "$run" --attempt "$attempt" --branch "$branch" \
  --source "$sha" --arch "$arch" --job "$producer_job" --artifact "$artifact_id" \
  --zip-sha256 "$zip_digest" --tar-sha256 "$tar_digest" --out "$arch-$artifact_id.tar.gz"
```

The command makes five metadata reads of up to 20 seconds each, including a
final check for a superseding attempt. It allows one 180-second transfer by ID.
For an existing ZIP, add `--archive PATH` to skip the transfer. Lookup failures,
transfer failures and digest failures stop separately. Retry only the missing
slice. A verified sibling file is never overwritten. No workflow is dispatched.

The output is an opaque RC tarball. No app is unpacked or executed. This
command does not admit a failed run for signing, prove compatibility with
a different commit, or turn a prepared app into a public release candidate.
The existing signer and publisher checks still apply.

### Reuse the verified ZIP on the Mac LAN

On an owned, non-signing Mac with the existing runner environment and node
product store, add `--lan-cache` to the recovery command above. It checks the
same GitHub metadata, tries that Mac's immutable store, then asks the installed
trusted LAN helper for the exact ZIP digest for up to 60 seconds. A miss uses
the normal GitHub download. With `--archive PATH --lan-cache` the supplied ZIP
is the source. After both digests and the producer are verified, a best-effort
cache fill has 30 seconds. Use a fresh output path for each recovery.

On a protected RC push, a successful primary preparation passes its per-slice
pins to the signer. A signer-only retry can use that retained ZIP when GitHub
supplies the earlier job outputs. On a cache hit the signer checks the upload
and exact producer attempt through GitHub, verifies the ZIP and inner tarball
and leaves the usual restore and signing checks in charge. Missing pins, an
unavailable helper or a rejected cache entry leave the ranged GitHub download
and its fallback in place. No archive is executed by either transfer tool.

Linux prepares the original archive off the Mac LAN. The first transfer still
needs the durable upload or a separately retained copy. Runs created before
the workflow emitted pins cannot use the new signer path.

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
