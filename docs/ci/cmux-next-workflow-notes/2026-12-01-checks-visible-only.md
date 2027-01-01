# 2026-12-01-checks-visible-only

Above the step `Lists draw only the visible rows` (job `checks`) in `.github/workflows/cmux-next.yml`.

Leo, 2026-11-18: "there are so many places where I'm pretty sure we're just drawing the whole list. And we need to
be able to guard against that."

scripts/cmux-next/check-visible-only.py on the whole tree: a file with more eager-list hits than its row in
visible-only-baseline.tsv (or hits and no row) fails, and so does a row above its file's count. Until this step the
check ran only inside prepush-gate.py, which judges what a push adds. Two pull requests merged with a hit in a new
file before any gate had judged that head on the tip (#45106: merged 2026-11-19 17:40Z, its fast gates reported
failure at 20:25Z; #46112: merged 2026-11-29 with no fast-gates verdict on its head, its own commit older than the
check), and after a merge the gate has nothing left to compare, so the base was red for 12 days with no job saying so.
Blocking: not on the warn-only style list (STYLE_CHECKS), where the "Pushed commits add no violations" step is.
The fast gates' "checks job" gate runs it on every pull request that touches its inputs
(scripts/ci/cmux-next-pr-checks.txt), and every push to the base runs it, so a hit that still lands turns the base's
checks red on that push. About 5 s on a checkout.
