# Comments moved out of nightly.yml

These notes sat as comments in .github/workflows/nightly.yml. They moved here so the file stays under the 480,000-byte guard.

- A post-publish, promotion or restore dispatch publishes nothing classic: the gate is skipped with decide.
- Metadata and runner-preflight share the handoff gate.
- A failed marker upload must not leave the app queued on the normal fallback.
- The seeded shelf build: 22.4 -> 15.8 min median (2026-12-01).
- Missing for a variant whose verify-signed-nightly leg failed.
- One full signer runtime plus time for setup and cleanup.
- A fresh manual NEXT publish signs in one job and publishes in another.
- Choose when the signer can take the app, so a Release build cannot age the placement.
- The pool tokens stay behind the routing environment, as this file's other routing jobs keep them
- (tests/test_supplychain_security.py).
- Use the feed writer's build and commit, including a split publisher's recovered DMG.
- The cmux-bot App key stays behind the routing environment, as this file's other routing jobs keep it
- (tests/test_supplychain_security.py).
