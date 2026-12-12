# 2026-12-09-nightly-next-one-overlap-keyless-deltas

The "Start the nearest bases and the notes fetch (no key, no token)" step in
`nightly-next-one` begins historical DMG and notes retrieval before notarization.
These inputs do not depend on the new DMG.

The separate "Start the nearest deltas and the notes fetch (no key, no token)"
step runs after successful notarization and signing-keychain cleanup, before
verification and launch smoke. BinaryDelta needs the completed immutable DMG:
starting it before notarization could read missing or stale bytes and wait for
historical downloads on the notarization critical path. Both launchers retain
their existing keyless environment and skip on quick builds, paused or test
notarization, and runs that left their slot. The existing join and publication
gates remain unchanged.
