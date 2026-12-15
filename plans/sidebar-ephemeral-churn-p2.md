# Sidebar ephemeral churn, part 2 (on top of #69632)

Leo, 2026-11-30: "the sidebar keeps redrawing adjusting things keep moving and getting added";
"if it was going to go get sent down anyways why bother flickering the top".

1. Churn harness `scripts/cmux-next/sidebar-ephemeral-churn.py`: 50 sessions created/closed per minute against a
   tagged app; reads `debug.sidebar_perf` (rebuilds, list_reloads, row_patches, main_ns) and `debug.frames`
   (p50/p95/p99, missed vsyncs); redraws/s and frame time, main vs this PR, on a fleet Mac (cmux-ci).
2. One collapsed "N running in background" row for the ephemeral/requiresOpen sessions #69632 hides.
3. A new row lands at its final sorted slot (no top-then-move); bursts coalesce to one structural update per frame.
