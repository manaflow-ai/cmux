# Nightly build source from the host's git mirror first

Leo, 2026-12-05: "let's just do whatever it takes to get CI reliably auditable and fixable and fast".

Every nightly job that checks out the build ref downloaded this run's source pack (an artifact of about
350 MB) and indexed it. Over the last 10 nightly-next runs: download p50 about 110 s, max 300 s (11 jobs);
unpack p50 about 124 s, max 313 s, and one unpack hit its 5-minute timeout (9 jobs). The cost is
`git index-pack` of the whole pack on a busy host, plus the transfer.

The hosts that run these jobs keep a full cmux git mirror (`/var/lib/cmux-git/cmux.git` on the owned Linux
hosts, `$GLAEDA_GIT_MIRROR_DIR/cmux.git` on the owned Macs), the same one `.github/actions/mirror-checkout`
reads. A commit is the same objects by hash in the mirror and in the pack, so the step
`Check out the build source from the host's git mirror` runs `scripts/ci/nightly-source.sh mirror`, which
makes the same sparse checkout with the mirror's objects lent through `objects/info/alternates`. When it
succeeds the download and the pack are skipped; when the host has no ready mirror, or the mirror lacks the
commit, it leaves nothing behind and the download and unpack run as before.

Measured on the same hosts and commit (`scripts/measure/nightly-source-unpack.sh`), pack unpack against
mirror checkout, two runs each, both trees identical and clean:

| Host (load / cores) | Pack unpack | Mirror checkout |
| --- | --- | --- |
| 128-core Linux host (153 / 128) | 28 s, 28 s | 18 s, 17 s |
| 96-core Linux host (110 / 96) | 18 s, 17 s | 11 s, 13 s |

These bench numbers leave out the download (p50 110 s in the runs above), which the mirror path skips.
The script comes from the workflow commit in the mirror (the build commit as a fallback), so the step needs
no checkout first.

The borrowed `.git` stays valid: the mirrors never drop an object (gc.auto 0, geometric repack), and the
runner hooks reset a borrower that misses one after a reseed.
