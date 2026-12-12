# Moved comment: - name: Cache the web bundles under this source key

Moved from cmux-next.yml (above `- name: Cache the web bundles under this source key`) to keep the file under
the size margin of tests/test_ci_workflow_file_size.py.

Saved from feat-cmux-next pushes only: its readers (ci-web.yml, cmux-next-base-autofix.yml) run on
the base, and this run's Mac jobs get the bundles by artifact, so a pull request's entry went unread.
