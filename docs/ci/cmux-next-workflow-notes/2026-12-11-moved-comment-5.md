# Moved comment: - name: No new unbounded calls in acpmux

Moved from cmux-next.yml (above `- name: No new unbounded calls in acpmux`) to keep the file under
the size margin of tests/test_ci_workflow_file_size.py.

Every call has a deadline and an answer. A new acpmux call that can block forever (a Command's
.output()/.status()/.wait() or a socket connect with no timeout in reach) fails; the ratchet holds today's.
