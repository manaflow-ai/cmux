# reducer cache

Moved from .github/workflows/cmux-next.yml (the workflow size guard, tests/test_ci_workflow_file_size.py), above `- name: Test sidebar layout reducer`.

Cache: a fresh job directory compiled this crate's test profile cold, 21m35s of the tip Swift suite that its 135-minute timeout then cancelled (job 141192989108, 2026-11-29). On a self-hosted Mac outside pull requests, the target dir is the host's stable one (scripts/ci/fleet-rust-cache.sh), under its own project key so only these trusted runs write it. Detector: tests/test_ci_layout_reducer_warm_target.py.
