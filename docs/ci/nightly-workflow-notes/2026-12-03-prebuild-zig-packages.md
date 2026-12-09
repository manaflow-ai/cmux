# Cache Zig packages

Where: nightly.yml, job `nightly-next-prebuild`, step "Cache Zig packages". Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

Restore only: the guest reads nightly-next-one's Zig and helper caches and saves none, so this job adds no
cache save beyond the ones nightly-next-one already makes (tests/test_ci_no_run_scoped_cache_keys.py).
