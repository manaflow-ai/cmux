# Moved comment: - name: Restore pinned Bun 1.4.4 from the CI cache bucket

Moved from cmux-next.yml (above `- name: Restore pinned Bun 1.4.4 from the CI cache bucket`) to keep the file under
the size margin of tests/test_ci_workflow_file_size.py.

Bun even when the web bundles were restored: build-cloud-v2-bridge.sh compiles the app's
bin/cmux-cloud-v2-bridge with it, and the DEV app of run 47986334872 shipped with no Cloud
("warning: no bun on PATH") because these steps were skipped (cloud-chat-proof run 48127109428).
