# nightly.yml: job `resolve-nightly-cmux-tui-client`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The host's cmux mirror (the Linux runners' /var/lib/cmux-git, the Macs' fleet mirror) holds the build ref: the
workspace borrows its objects, full history, no network, and actions/checkout's github.com fetch (58 s in run
46142021653) is skipped. No ready mirror, a repair pending, a commit it lacks or any failure: checkout runs as before.
