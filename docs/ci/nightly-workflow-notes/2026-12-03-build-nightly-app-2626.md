# nightly.yml: job `build-nightly-app`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The build commit's own tree gets 120 s; then an older published tree is bundled, only when its client
serves every cmux subcommand this app spawns (`cmux --contract`, scripts/ci/app_client_contract.py;
require-app-cmux-tui-tree.sh holds publish to that proof). A refused tree leaves the full wait.
