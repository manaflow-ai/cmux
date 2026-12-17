This commit's tree-commit marker, the one nightly-next promotion
needs, written here after verifying the current key and before the legacy
publish. The later mark-tree-commits job also covers earlier commits.
Only this commit (--window 1); mark-tree-commits still walks the last
40 from here and from the tip, and the markers are write-once, so a
second write of the same marker is a no-op. A failure here only
leaves the marker to that job.
