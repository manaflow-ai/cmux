# 2026-11-26-nightly-next-one-1

Above `- name: Notarize app ticket through final DMG` (job `nightly-next-one`) in `.github/workflows/nightly.yml`.

Two Apple rounds: the first DMG's ticket is stapled to the app (`stapler staple`, then `stapler validate`
and spctl, in notarize-nightly-dmg.sh), a second DMG is built around the stapled app, signed, notarized
and stapled, and that DMG ships (CMUX_STAPLE_APP_IN_DMG=true). The verify step below requires the app's
own staple (verify-dmg-artifact.sh --require-stapled-app), so a build whose app has no ticket fails the
job and never publishes.

Until 2026-12-07 this job ran one round (CMUX_STAPLE_APP_IN_DMG=false): only the DMG carried a ticket,
and the app Sparkle or nightly-update copies out of it relied on Gatekeeper's online lookup. A Mac whose
lookup failed (error 3, Apple reachable) got "Security policy would not allow process" (-67018) for the
bundled CLI thousands of times in two hours, and the CLI hung at _dyld_start.

Each round waits up to 40 minutes inside the step's 130; a slower build fails this job and the loop's
retry builds again (no hand-off, CMUX_NOTARY_PENDING_ON_TIMEOUT=false).
