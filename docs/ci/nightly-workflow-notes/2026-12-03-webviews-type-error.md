# Hand a type error with no machine fix to fixit-handoff

Where: nightly.yml, job `early-nightly-webviews`, step "Hand a type error with no machine fix to fixit-handoff". Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

The one-job loop's only type check: without this a red reached no fixer (2026-11-25 01:59-04:26Z, four
nightlies; fixit-handoff.yml had never run). The checks step may continue on error, so !cancelled(), not failure().
