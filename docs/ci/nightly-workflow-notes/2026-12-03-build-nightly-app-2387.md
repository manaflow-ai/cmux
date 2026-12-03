# nightly.yml: job `build-nightly-app`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The build tree's own pin: the nightly product key hashes that tree, and
web-bundle-key.py keys the bundles on the same file. A build tree from before
.node-version has no file; web-bundle-key.py keys such a tree on
PRE_NODE_VERSION_FILE_NODE, so it is built with that Node too.
