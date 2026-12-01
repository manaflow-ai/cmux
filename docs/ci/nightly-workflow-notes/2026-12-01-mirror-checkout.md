# The build ref's checkout borrows the host's git mirror

Moved out of nightly.yml (the workflow file size guard) beside `&bring-mirror-checkout-action`:

The host's cmux mirror (the Linux runners' /var/lib/cmux-git, the Macs' fleet mirror) holds the build ref: the
workspace borrows its objects, full history, no network, and actions/checkout's github.com fetch (58 s in run
46142021653) is skipped. No ready mirror, a repair pending, a commit it lacks or any failure: checkout runs as before.
