# acpmux tree cache: read-only on these jobs

Moved from two identical step comments to keep cmux-next.yml under the size margin (tests/test_ci_workflow_file_size.py).

acpmux-tree-cache.sh restores through the public URL. No save credentials: they are secrets of the next-cache-writer
environment, which this job does not enter, so they were always empty here and
tests/test_ci_pull_request_caches_are_read_only.py refuses a job naming them outside it.
