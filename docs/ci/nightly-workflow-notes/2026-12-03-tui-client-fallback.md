# CMUX_TUI_TREE_CLIENT_FALLBACK

Where: nightly.yml, job `build-nightly-app`, its `CMUX_TUI_TREE_CLIENT_FALLBACK`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

The build commit's own tree gets 120 s; then an older published tree is bundled, only when its client
serves every cmux subcommand this app spawns (`cmux --contract`, scripts/ci/app_client_contract.py;
require-app-cmux-tui-tree.sh holds publish to that proof). A refused tree leaves the full wait.
