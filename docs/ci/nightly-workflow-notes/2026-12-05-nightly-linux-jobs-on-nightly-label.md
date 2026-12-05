# Nightly Linux jobs on the nightly label (2026-12-05)

`early-nightly-webviews` ("nightly webview checks before the signer") and `place-nightly-next-hedge` ran on the
shared `cmux-linux` label. When that label's queue is long they wait behind every PR's Linux jobs: on run 47487073551
both sat queued for 15+ minutes while the signer had already started, and `wake-nightly-next-tick` needs
`early-nightly-webviews`, so the next nightly tick waited with them.

They now take the nightly's own label (`cmux-gcp-nightly-x64`) on a first attempt of a push, schedule or plain
dispatch, the same rule `prepare-nightly-variant` and `resolve-nightly-cmux-tui-client` already use; a re-run and a
loop retry keep `cmux-linux`. In the same run, `nightly App Store shelf` and `resolve-nightly-cmux-tui-client` started
within seconds on that label.
