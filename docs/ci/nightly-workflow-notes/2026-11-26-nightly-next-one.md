# nightly.yml: job `nightly-next-one`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The signer label, a literal (one-mini mode too): no variable picks where signing secrets go. The pick only
narrows it to one signer runner; its pin always starts with the label. Why: docs/ci/nightly-workflow-notes.md#note-33

Run 47736886324 (2026-12-07) showed what an unpinned runs-on costs. Its pick chose signer A and its job queued in
signer A's push group from 02:39Z to 03:31Z (52 min) while signer A and signer C sat idle. The previous push,
run 47727630581, had also picked signer A and so held that group, but its job took the bare label and ran on signer B
until 03:31:09Z. Our job started 3 s later. The runs-on now takes the pick's pin when the pick ran for this attempt,
so the group a build holds is the host it runs on. The `startsWith(pin, '["glaeda-trusted-next-signing",')` check
keeps signing secrets on the literal label: a missing, stale or malformed pin falls back to the bare label, as before.
Detector: the slot wait (nightly-next-one `started_at` minus `created_at`) on push runs, and the job's runner host
compared with the pick's `host=` line.
