# Moved comment: needs: [compile-status]

Moved from cmux-next.yml (above `needs: [compile-status]`) to keep the file under
the size margin of tests/test_ci_workflow_file_size.py.

The fleet Release compile is a marked check (TRACKED in scripts/ci/pr_red_checks_comment.py), not a required
one; its red lands on the status comment's checks line. Green on a first attempt starts no runner.
