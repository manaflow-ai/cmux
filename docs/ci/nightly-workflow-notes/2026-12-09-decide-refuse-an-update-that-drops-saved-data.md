# nightly.yml: job `decide`, step "Refuse an update that could drop saved cookies or passwords"

nightly-next only, when decide builds. It stops a NEXT nightly before it builds when installing it, or going back
from it to the nightly people run now, could make Chromium delete saved cookies, passwords, cards or other Safe
Storage values. That is how #75865 (CEF 159) and #76493 each signed everyone out on 2026-12-07.

- Script: `scripts/cmux-next/safe_storage_keys.py nightly`. It takes the live commit from the feed's newest
  `cmux:sourceCommit` (else decide's published commit), fetches both commits blobless through `net-retry.sh`, and
  compares them (`check`). It lives in `scripts/cmux-next/`, not `scripts/ci/` (a copy of cmux-infra), because it reads
  the app's own key list.
- The check compares `scripts/cmux-next/safe-storage-keys.json`, `cef-manifest.json` and `Resources/Info.plist` at
  the two commits. The app's own list is `CEFSafeStorageKeyTag.swift`; `CEFSafeStorageKeyTagTests` keeps the JSON
  equal to it. It refuses when:
  - this build does not know a key the live nightly knows, or knows it with another salt (the update deletes it);
  - this build's Chromium uses a key the live nightly does not know (a rollback deletes everything);
  - this build ships a Chromium major its key list was not checked against.
- A new key ships in two nightlies: first one that knows it while its Chromium still uses the old key, then the
  Chromium that uses it.
- Fails closed: an unreadable feed and no published commit, a failed fetch, or an unreadable file fails the job.
- A refusal also turns decide's `should_build` output false, so jobs gated on `always()` (the push retry) skip too.
- The decide job drops a mirror-borrowing `.git` store only after this step. The check fetches both commits through that
  store, so cleanup before it leaves `git -C . fetch` with no repository and fails every source-pinned Nightly. Keep
  this step first: safe_storage_keys.py fetches HEAD_SHA and PUBLISHED_SHA into `$GITHUB_WORKSPACE/.git` (run
  48810249363 failed "not a git repository" with the drop first).
- Tests: `tests/test_cmux_next_safe_storage_keys.py` (each refusal on real commits, and the step end to end) and
  `tests/test_ci_nightly_push_throttle.py` (the wiring and the sparse checkout).
- Order: the step runs before the git store is dropped: safe_storage_keys.py fetches HEAD_SHA and PUBLISHED_SHA into
  `$GITHUB_WORKSPACE/.git` (run 48810249363 failed "not a git repository" with the drop first).
