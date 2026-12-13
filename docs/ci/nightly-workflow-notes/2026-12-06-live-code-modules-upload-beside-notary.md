# sign-live-code-variant uploads the module outputs beside Apple's wait (2026-12-06)

Leo's ask (build and packaging speed): "Find opportunities to reduce both wall-clock time and physical resource
consumption."

Four sign-live-code-variant jobs on 2026-12-06 spent 569, 653, 1203 and 1266 s in "Notarize the variant and its
DMG" and then 81, 365, 850 and 1694 s in "Publish the variant and its module outputs". Publish uploaded the DMG and
`live-code-modules-<commit>.tar.gz` together (each with a full readback from R2), then the record
`live-code-<commit>.json`. The module outputs come from build-live-code-variant unchanged: nothing in the signing or
notarization touches them, so they waited on Apple for no reason.

Now "Start the module outputs upload beside Apple's wait" (right after the overlay download) runs
`live-code-variant.sh upload-start`, which starts the same write-once upload and readback
(`publish-nightly-next-r2.py upload`) in the background and returns. Publish (with `LIVE_CODE_MODULES_UPLOAD`)
uploads the DMG, waits for that upload's exit status, uploads the module outputs itself when the background upload did
not pass (or never started: the start step is `continue-on-error`), and only then writes the record. The record stays
the last write and still names both files with their sizes and SHA-256s, so readers see the same objects in the same
order of availability as before. The upload is write-once and accepts identical bytes, so the fallback after a partial
background attempt is safe.

Why not overlap the two Apple submissions: the second DMG (CMUX_STAPLE_APP_IN_DMG) holds the app stapled with the
ticket the first submission returns, so its bytes do not exist until the first answer is in. The two waits are a
chain; the stapled app is kept as shipped.

If notarization fails, the module outputs may already be on R2 with no record naming them; nothing reads them without
the record. A later run of the same commit that rebuilt the overlay has other tarball bytes, and the write-once key
refuses them; that was already so for any second run of a commit whose variant published, and now also covers a
commit whose first variant failed notarization.

Superseded 2026-12-13: the module outputs upload moved to its own Linux job, upload-live-code-modules, which runs
beside the signer from the overlay artifact; `upload-start` is gone. See
`2026-12-13-live-code-variant-signer-split.md`.
