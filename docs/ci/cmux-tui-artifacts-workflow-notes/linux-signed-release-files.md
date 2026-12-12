Then the signed Linux release files (cmuxterm-hq docs/design/linux-signed-packages.md):
cmux-tui/<sha>/release.json (written once) and cmux-tui/channels/linux-feat-cmux-next.json
(forward only), the same envelope and key with purpose cmux-linux-release, so neither file
stands in for a Cloud machine update. A bucket writer controls every byte in the bucket, the
manifest included, and publish adopts (and attests) whatever Linux bytes the prefix already
serves, so CI signs only bytes equal to this run's own build artifacts (GitHub's artifact store,
--binaries-dir). Bytes another run uploaded first are not signed by this one. Delivery for the
installers, not a gate: a failure is a warning and never holds the Cloud machine channel above.
A run that built nothing (an adopted manifest) has no build artifacts to sign against.
The run that published tree/<key>/ (publish-tree) signs the tree's release.json too: the payload
names the tree's copies (--tree-key) and carries tree_key, and cmux-machine-channel-point.sh
writes it once to tree/<key>/release.json, then to cmux-tui/<sha>/release.json, then the channel,
which so names the tree. Its bytes must be this run's build as well: a tree another run published
first (other bytes) is refused, and this run signs its own commit's files as before. The commits
that share the tree and build nothing get their release.json from mark-tree-commits (an alias).
