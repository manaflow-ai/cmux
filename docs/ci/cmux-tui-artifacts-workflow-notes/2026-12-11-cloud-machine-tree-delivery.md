Cloud machines keep their cmux-tui and cmux-tui-hook on the newest
feat-cmux-next build by themselves (the updater role of `cmux host run`,
cmux-tui/crates/cmux-host/src/updater): they read the signed
cmux-tui/channels/cloud-machine.json, the commit-addressed URL, sha256
and size of each Linux binary, and update when idle. The payload is
checked against a download of each binary
(scripts/ci/cmux-machine-channel.py) and signed with the web update
key (scripts/ci/cmux-machine-channel-point.sh with
scripts/cmux-next/web-ota-pointer.py, the same envelope; the machine
checks the purpose and channel, the app's web updater refuses any
channel but its own). Only this checkout's scripts touch the key. An
older run never moves the channel back (web-ota-pointer.py newer).

The thin machine-channel build and its point run in cmux-machine-channel.yml, on every
feat-cmux-next push that changes the tree (MACHINE_CHANNEL_THIN, LINUX_X86_64_FIRST: x86_64 first, then
both targets): here they waited for the
coalesce window (cmux#54889: 75 of 97 merge-to-channel minutes). point-machine-channel below
is the fallback after publish.
