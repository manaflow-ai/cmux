# 2026-11-29-pool-ws-per-sparse-list

Above the step `Pool mirror: Checkout`, at its `.pool-ws` stash, in `.github/workflows/cmux-next.yml`.

One reused workspace per sparse list (rnd rc-454d007c): jobs with different lists took turns with one .git on this VM, so a job after a narrower one widened the tree first (median 6.4 s widening the guards' list to the fast gates', 1.8 s reusing the same list, 5.1 s fresh: bench run 46133992029, 4 runs each). Each list keeps its own workspace beside $GITHUB_WORKSPACE, moved in and out by a rename on the same file system (no copy); 4 lists at most are kept.
