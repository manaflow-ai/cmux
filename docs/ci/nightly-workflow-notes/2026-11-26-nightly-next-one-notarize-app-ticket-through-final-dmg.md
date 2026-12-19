# nightly.yml: job `nightly-next-one`, step "Notarize app ticket through final DMG"

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Two Apple rounds: the first DMG's ticket is stapled to the app (`stapler staple`, then `stapler validate`
and spctl, in notarize-nightly-dmg.sh), a second DMG is built around the stapled app, signed, notarized
and stapled, and that DMG ships (CMUX_STAPLE_APP_IN_DMG=true). The verify step below requires the app's
own staple (verify-dmg-artifact.sh --require-stapled-app), so a build whose app has no ticket fails the
job and never publishes.

Until 2026-12-07 this job ran one round (CMUX_STAPLE_APP_IN_DMG=false): only the DMG carried a ticket,
and the app Sparkle or nightly-update copies out of it relied on Gatekeeper's online lookup. A Mac whose
lookup failed (error 3, Apple reachable) got "Security policy would not allow process" (-67018) for the
bundled CLI thousands of times in two hours, and the CLI hung at _dyld_start.

Why the two waits stay serial (2026-12-16, run 49876653763: round 1 5.1 min, round 2 4.85 min, 25 s
between them). The shipped DMG's signature and its ticket cover the stapled app's bytes, so the second
submission cannot start before the first ticket exists. Dropping round 1 (one DMG ticket, app checked
online at build time, as cmux#85453 proposes) checks the app on the builder only; the user's Mac whose
online lookup fails is the -67018 case above, and only the app's own staple covers it. Overlap already
runs where it can: CMUX_POST_STAPLE_APP_HOOK starts the deltas from the stapled app while round 2 waits.

Each round waits up to 40 minutes inside the step's 130; a slower build fails this job and the loop's
retry builds again (no hand-off, CMUX_NOTARY_PENDING_ON_TIMEOUT=false).
