# &bring-mirror-checkout-action

Where: nightly.yml, job `resolve-nightly-cmux-tui-client`, its `&bring-mirror-checkout-action`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

The host's cmux mirror (the Linux runners' /var/lib/cmux-git, the Macs' fleet mirror) holds the build ref: the
workspace borrows its objects, full history, no network, and actions/checkout's github.com fetch (58 s in run
46142021653) is skipped. No ready mirror, a repair pending, a commit it lacks or any failure: checkout runs as before.
