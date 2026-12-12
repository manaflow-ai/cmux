The owner's hand-off (notify-unpublished-tree) re-runs only the runs
whose deferred marker exists when it looks. A run that saw its owner
live, then left its marker after that look, ended green with the key
unpublished and nobody to build it (2026-10-14: owners cancelled while
newer feat-cmux-next tips of the key deferred to them). So, with the
marker in place, look once more. An owner that ended unpublished is
taken over through the claim, as in the wait step. An owner whose
hand-off already started may have missed the marker: wait (bounded)
for it to end, then decide. Any other live owner sees the marker.

The CDN is read first (no API call) and before each owner read; the
owner run is read at most 5 times. Until 2026-11-21 a hand-off held
this step in a 15 s loop of up to 13 owner reads on the routing App
installation's budget (164690637), which runner placement needs.
