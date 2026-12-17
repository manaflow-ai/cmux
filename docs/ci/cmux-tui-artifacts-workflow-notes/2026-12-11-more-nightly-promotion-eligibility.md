nightly-next is promoted only to a commit whose cmux-tui tree is published
and whose cmux-next Release compile passed, so the nightly builds its tip
with the tip's own nightly.yml and daemon. cmux-next.yml asks when the
Release compile passes; this job asks when the tree is ready (just
published, or already published by an earlier commit with the same key),
so whichever finishes last requests it. It requests the newest
feat-cmux-next push with this tree and a green Release compile, so a
commit whose own run here was replaced by a newer push is not lost.
