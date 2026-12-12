# Workspaces list speed: check it on your phone

How fast a Mac's Workspaces list reaches the phone, measured on the phone, and how to compare it with
and without compression, rows without empty fields, and slim rows (cmux#78036). DEBUG and Demo builds
(a tagged dev build, ios-next) only.

## Read one load

1. Relaunch the app (swipe it away, open it again). A relaunch is a cold load: the timing starts at launch.
2. Wait until the top "Updating…" goes away.
3. Settings → Developer → Performance → **Last Workspaces List Load**:

   ```
   2.4 s for 2,515 rows · most in pages 1.6 s
   cold, cellular via turn · 14 pages, 410 KB on the wire (1.4 MB text) · deflate-v1, omit-empty-v1, slim-v1
   ```

   - The first line: launch to "Updating…" gone, the rows, and the phase that took longest.
   - The second: cold or reconnect, the network and the link's path (`direct`, `lan`, `turn`, `relay`),
     how many requests the list took, the bytes on the wire against the text they inflate to, and what
     the phone and the Mac agreed on. `no compression or slim rows`: the Mac app predates them.

4. For every phase of the last loads of each Mac, turn on **Performance Monitor** on the same page and open
   the address it shows in a browser on the Mac: the **Workspaces list loads** table draws each load as bars.

| Phase | From → to | What makes it long |
| --- | --- | --- |
| connect | launch → link up | the dial: a cold token, a WireGuard handshake, a TURN allocation on cellular |
| channel | link up → daemon channel open | pairing, the channel's open round trip |
| setup | channel → the setup batch answered | identify, subscribe, agents and the list's first page, one write |
| pages | → the last list page | one round trip per page, read one after another, plus the bytes |
| apply | → the rows applied | the phone mapping and diffing the tree |
| reads | → the order and pins read | `list-personal`, `sidebar_layout.get`, `sidebar.get`, read one after another |
| updating | → "Updating…" gone | the list's own settle |

The row also says **page waits** (time pages spent waiting for their first byte: round trips) and
**transfer** (first byte to last). Waits much larger than transfer mean the list is round-trip bound.

## Compare with a part off

Settings → Developer → Switches (or from the Mac: `cmux-next-ios/scripts/switch.sh --tag ios-next set NAME off`):

| Switch | Off means |
| --- | --- |
| `workspaces.deflate` (Workspaces Compression) | the daemon channel opens without `compression: deflate` |
| `workspaces.omitEmpty` (Workspaces Omit Empty) | the phone does not ask for `list-workspaces-omit-empty-v1` |
| `workspaces.slim` (Workspaces Slim Rows) | the phone does not ask for `list-workspaces-slim-v1` |

Each applies from the next connection: relaunch after changing it. Compare loads on the same network,
with nothing changing on the Mac (a Mac adding workspaces during the read makes it longer). Set each back
to `auto` when done (`switch.sh ... reset workspaces.slim`).

## What to expect

Measured on the real daemon over a simulated link, 1,500 workspaces of 3,500 tabs, the Mac changing 20
times a second (`reports/ws-list-slim/index.html` in cmuxterm-hq). Whole list read, KB on the wire:

| Link | Today (all off) | Slim + compression |
| --- | --- | --- |
| LAN | 0.25 s / 4,566 KB | 0.11 s / 399 KB |
| Direct | 0.72 s / 4,511 KB | 0.23 s / 401 KB |
| Cellular | 8.9 s / 4,455 KB | 1.8 s / 390 KB |
| Relay | 43.9 s / 4,351 KB | 8.4 s / 376 KB |
| 256 kbit | 145.9 s / 4,052 KB | 16.9 s / 344 KB |

These are the list's bytes alone: the panel's total adds the connect, the setup, applying and the order
reads. When the total is far above the list's time, the panel's biggest phase says where the rest went.

## Nothing else changed

With slim rows on, check the same things as before:

- Every tab of a workspace is in its row: open a workspace and swipe across all its tabs with no wait.
- Opening a workspace shows its focused tab's content.
- Long-press a row: Duplicate, Merge and Mark as Read are there and work.
- A row's status line (the agent's state, the branch and folder) reads as before.
