# nightly.yml nightly-next-prebuild: compile run N+1 while run N signs

Leo, 2026-11-25: "the publishing notarizing step, like that doesn't need to take over the entire machine ... give it
relatively ample for its needs, reservations ... Just keep the train going like 24/7, constantly. And, making sure that like
these asynchronous things, like they don't randomly wait each other forever and deadlock".
Leo, 2026-11-12, against jobs split across Macs: "Why isn't it just like the single machine does the thing end to end?"

nightly-next-one held its signing Mac 31-35 min per run (run 46210843601: Release build 560 s, tui bundle 284 s, codesign
65 s, notarize 252 s, deltas wait 152 s, R2 publish 64 s, size budget 69 s, variant upload 66 s). Notarizing and
publishing wait on Apple and R2, so the Mac sits idle while the next run's compile could use it.

How it works, behind `vars.NIGHTLY_NEXT_PREBUILD == 'on'` (off by default):

- `nightly-next-prebuild` runs on the compile-only guest runner of the Mac the signer pick took (`guest_pin`, labels
  `glaeda-trusted-next-compile-guest` and `glaeda-host-<host>-compile-guest`; hq `compile-guest-runner.sh`). That runner is a
  non-admin user that cannot reach the signing keys. It runs nightly-next-one's own compile and cmux-tui bundle steps (the
  same YAML anchors), packs the unsigned app and uploads `cmux-nightly-prebuilt-app-<run_id>`.
- glaeda gives nightly-next-one the `reserved` class (`GLAEDA_JOB_CLAIM=reserved`, its units minus a reserve) and the guest
  the `prebuild-guest` class (that reserve), so the guest never queues behind a signer (glaeda#3258).
- nightly-next-one's "Take the prebuilt app" step waits for the archive, downloads it, and unpacks it to
  `prebuilt-app-staging`; "Install the prebuilt app" moves it into build-universal once "Start Release DerivedData empty"
  has cleared it. `hit=true` skips every compile step through the existing product-reuse seam, and the cmux-tui bundle step
  re-reads the app's own version file. It then holds the slot for codesign, notarize, DMG, deltas and publish only.
- With no matching prebuild (flag off, no guest runner, guest failed or late) it compiles itself, as before.

Bounds, each a PATCH with its root fix (a start signal from the guest runner instead of a clock):

- the guest job not started 90 s after nightly-next-one reached its take step: compile here;
- a started prebuild not finished in 25 min: compile here;
- the jobs or artifacts API failing: compile here;
- the guest's gate step skips the prebuild when nightly-next-one has already passed its take step.

nightly-next-one has no `needs` link to the guest job, so a guest runner that never starts cannot block the signer. No run
is ever cancelled by this. One signing Mac stays the only signer.
