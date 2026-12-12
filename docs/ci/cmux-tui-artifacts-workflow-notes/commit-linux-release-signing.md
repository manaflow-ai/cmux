The signed Linux release file of every commit this run built (cmux-tui/<sha>/release.json, and its
tree's when this run published the tree), on a feat-cmux-next or nightly-next push. The NEXT NIGHTLY
ships feat-cmux-next commits, and cmux-linux-nightly-follow.sh (point-machine-channel, every
feat-cmux-next push) re-signs linux-nightly.json for the NIGHTLY's commit only when that commit has a
release.json. point-machine-channel signed the feat ones, but a newer push's point replaces a pending
one, so most built trees got no file, and mark-tree-commits found no tree file to alias for the commits
that adopted them: the NIGHTLY of 2026-11-27 (c6ff1246, tree 96376a3c) had none, and linux-nightly
stayed on 0a6830e6 from 2026-11-26 08:46Z. This job has no concurrency group, so no later push
replaces it. --commit-only: no channel moves here; point-machine-channel moves linux-feat-cmux-next
from this file (linux-release-sign.sh keeps a published one), linux-nightly follows the NIGHTLY's appcast.
The payload's channel is feat-cmux-next, as every per-commit file's: a file is written once and
verified for its signer's channel, so a nightly one would refuse a later feat commit of the same
tree (and its channel's copy of the kept bytes); the follow step re-signs it for nightly (repoint).
The same rule as feat: only bytes equal to this run's own build artifacts are signed. Delivery for the
installers, not a gate: a failure is a warning.
