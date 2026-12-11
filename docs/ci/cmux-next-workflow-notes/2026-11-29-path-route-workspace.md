# 2026-11-29-path-route-workspace

In the script of the step `"Pool mirror: Checkout"` (job `path_route`) in `.github/workflows/cmux-next.yml`.

One reused workspace per sparse list (rnd rc-454d007c): jobs with different lists took turns with one .git on this
VM, so a job after a narrower one widened the tree first (median 6.4 s widening the guards' list to the fast gates',
1.8 s reusing the same list, 5.1 s fresh: bench run 46133992029, 4 runs each). Each list keeps its own workspace
beside $GITHUB_WORKSPACE, moved in and out by a rename on the same file system (no copy); 4 lists at most are kept.
