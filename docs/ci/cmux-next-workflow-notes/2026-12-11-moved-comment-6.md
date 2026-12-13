# Moved comment: OVERMAC_RUNNER: ${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || github.event

Moved from cmux-next.yml (above `OVERMAC_RUNNER: ${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || github.event_name == 'pull_request' && git`) to keep the file under
the size margin of tests/test_ci_workflow_file_size.py.

The side runner is the packed overmac route when owned GUI/session labels are full. A fork's pull
request (or a fork's own copy) gets hosted macos-26, which is never an online owned runner, so no overmac.
