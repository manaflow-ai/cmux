# &x26node

Where: nightly.yml, job `build-nightly-app`, its `&x26node`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

The build tree's own pin: the nightly product key hashes that tree, and
web-bundle-key.py keys the bundles on the same file. A build tree from before
.node-version has no file; web-bundle-key.py keys such a tree on
PRE_NODE_VERSION_FILE_NODE, so it is built with that Node too.
