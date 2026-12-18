# Workspaces paging matrix

The phone reads a long Workspaces list as pages. Before `list-workspaces-snapshot-v1`, each page was cut by
position from the Mac's list as it was when that page was asked for, so a workspace added, closed or moved
between two pages skipped or repeated a row. The snapshot path reads every page from one copy of the list,
then catches up with a `since` delta. This matrix checks both paths on screen, with the Mac changing at
exactly the worst moments.

| Piece | Where |
| --- | --- |
| Fake Mac: the list, live pages, snapshot pages, the `since` ring, the daemon's tree events | `CmuxMobileKit/Sources/CmuxMobileLive/PagingMatrixMac.swift` (`PagingMatrixMac`, `PagingMatrixRun`) |
| Rig: each cell through the real `WorkspaceSync`, store and list; checks the list on screen | `CmuxMobileKit/Sources/CmuxMobileShell/WorkspacesPagingMatrixRig.swift` |
| UI test: the 24 cells of each path at 3,500 workspaces | `UITests/WorkspacesPagingMatrixUITests.swift` |
| The daemon's own matrix (real `Mux`, real pages and catch-up) | `cmux-tui/crates/cmux-tui-core/src/server/list_workspaces_snapshot_matrix_tests.rs` |

## Cells

A batch of changes lands between page k and page k+1 of the read: after page 1, in the middle, or before the
last page. The batches:

| Change | What the Mac does |
| --- | --- |
| `far-reorder` | the last 100 rows go to the top, then the first 100 to the bottom |
| `close-delivered` | 500 rows the phone already read close |
| `close-undelivered` | 500 rows the phone has not read yet close |
| `bulk-create` | 200 new workspaces at the top |
| `resizing-renames` | 500 renames across the list, long and short in turn (rows change height) |
| `needs-you` | 60 agents start or stop asking the person (rows enter and leave Needs You) |
| `group-moves` | 300 rows change group, and the groups swap places |
| `mixed` | every one of the above, in turn |

Each cell runs on the live-page path (the control) and on the snapshot path. The fake Mac sends the tree
events the daemon sends for each change, so the phone's event replay is part of what is checked.

## What is checked, on screen

After the read and the catch-up, and once the phone has drained every event:

- **gaps**: rows the Mac has that the list does not;
- **duplicates**: a store write that held a row twice;
- **order errors**: rows of the Mac-order section off its longest run in the Mac's order;
- **stale**: rows the list holds that the Mac closed, and rows drawn with a title or a Needs You state the
  Mac no longer has (the list is swept top to bottom, so every row is drawn and checked);
- **mismatch**: any of those, or a row that never drew;
- **viewport jumps**: display frames in which the reader, parked mid-list while the pages came, moved on
  screen (`ListReaderWatch`, over 0.5 pt);
- **flashes**: rows the Mac kept throughout that the list showed, then left out, then showed again.

The snapshot path must be zero in every cell. The control is reported, not gated.

## Run it

```bash
scripts/ios-live/ios-live test --ref SHA test ui=WorkspacesPagingMatrixUITests device=iPhone,17,Pro
```

By hand, on a booted simulator: launch a DEBUG build with `CMUX_MOBILE_MOCK_AUTH=1
CMUX_MOBILE_PAGING_MATRIX=all CMUX_MOBILE_LIST_COUNT=3500 CMUX_MOBILE_LIST_EXIT_WHEN_DONE=1`. One cell:
`CMUX_MOBILE_PAGING_MATRIX=mixed:middle:snapshot`. The result is in the app's
`Library/Caches/paging-matrix.json`, with one `PAGING-MATRIX |` log line per cell.

The daemon's matrix: `cargo test -p cmux-tui-core --lib -- the_volatility_matrix --nocapture`, with
`CMUX_LIST_MATRIX_WORKSPACES=3500` for Aziz's Mac's size (`LIST-MATRIX` lines).
