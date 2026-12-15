After publish and verify-publish, as the fallback for cmux-machine-channel.yml's points: it moves the channel when
the early job skipped or failed, and otherwise finds it current and keeps it.
A push that builds nothing (its tree already published, as a PR-first merge's tree is by the lane
head's run, or another run owns its key) has no build, publish or verify-publish, so it
moves the channel from the manifest adopt-commit-manifest wrote (or found) instead: the fat
cmux-tui/<sha>/ names, the first URL updater/channel.rs allowed_urls accepts. No machine/ copy of
such a commit exists (only cmux-machine-channel.yml uploads one, from its own build).
93d73d7b (run 43479235288) adopted its manifest at 18:07:54Z and, before this, the channel waited
for the next built commit at 18:22Z. The channel still never moves back (web-ota-pointer.py newer).
It never moves for identical code either (cmux-machine-channel-point.sh --same-tree): a channel on
a commit with this commit's tree key stays, so an adopted tree does not swap a machine's thin
build for the fat build of the same source, and the fat build of the commit the early job pointed
at is kept out by its same commit.
