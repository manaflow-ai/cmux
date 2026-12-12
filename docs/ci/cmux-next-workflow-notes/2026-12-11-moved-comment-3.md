# Moved comment: CARGO_INCREMENTAL: "0"

Moved from cmux-next.yml (above `CARGO_INCREMENTAL: "0"`) to keep the file under
the size margin of tests/test_ci_workflow_file_size.py.

The R2 target is restored across hosts and incremental state is stripped before save. Keep Cargo's
compiler inputs deterministic and let the fleet wrapper or R2 target provide the reusable outputs.
