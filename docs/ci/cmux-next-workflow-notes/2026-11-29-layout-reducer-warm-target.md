# cmux-next.yml: step "Test sidebar layout reducer"

Moved out of `.github/workflows/cmux-next.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Cache: a fresh job directory compiled this crate's test profile cold, 21m35s of the tip Swift suite that
its 135-minute timeout then cancelled (job 141192989108, 2026-11-29). On a self-hosted Mac outside pull
requests, the target dir is the host's stable one (scripts/ci/fleet-rust-cache.sh), under its own project
key so only these trusted runs write it. Detector: tests/test_ci_layout_reducer_warm_target.py.
