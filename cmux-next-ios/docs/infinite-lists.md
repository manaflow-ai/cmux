# Infinite lists

These rules apply to every list in the iPhone app that can grow without bound, or that can hold thousands of rows. The lists they cover are in the inventory at the end.

Each list keeps its own view code and its own look. These rules describe what the list does, not how it is drawn. A list may share a few small pieces: window math, the anchor ledger, read-ahead sizing and the disk cache. None of them draws anything.

Every rule has a check. A list follows the rules when all of its checks pass in CI.

## 1. Memory is bounded however long the list is

A list keeps a window of rows in memory and drops the rest. The window size is fixed by the list, not by how much data exists.

Check: scroll 10,000 rows end to end. The app's footprint stays within 15% of its footprint at 500 rows (`testWindowedHugeListKeepsMemoryBounded` and its per-list copy).

## 2. Data loads in pages, ahead of the reader

Pages are read before the reader reaches them. The lead is sized from measured scroll speed and read latency: at 2,400 pt/s, a read is issued at least 1 s before the reader would reach the end of what is loaded.

Check: a fling at 2,400 pt/s through the list shows no edge spinner, and no wait at a window edge (the listperf `top-wait` count is 0).

## 3. The reader's place holds still

The row being read stays at the same screen position when rows are inserted above it, when a row's height changes, when a page lands, and when the window moves. Exceptions are a scroll the reader started, and the newest end of a list that follows new rows.

Check: the shift ledger reports no frame where the reader's row moved more than 0.5 pt without a scroll (stress cases up/down × slow/medium/fast, with live edits).

## 4. Updates are diffed and animated, never reloaded

A change applies as a diff of what changed. Bursts, such as a streamed reply or a page of live updates, are coalesced into one update per frame. `reloadData` is not used for data changes.

Check: no `reloadData` call outside first load and sign-out (grep check). A burst of 100 changes in 1 s applies in at most 60 updates.

## 5. Nothing heavy runs on the main thread

Decoding, diffing large inputs, disk reads and writes, and text measurement of rows not yet on screen all run off the main thread. The main thread only applies results.

Check: hitch time during a fling stays at or under 10 ms/s on the listperf rig, measured with base and head in the same run on an otherwise idle machine.

## 6. Rows are measured once

A row's height is computed once for its content and width, then cached. Rows with the same shape share a measurement. A row is measured again only when its content, the width or the text size changes.

Check: across a full pass, size computations per row stay at or under 1.2 (the probe's `cellFit` count divided by rows shown).

## 7. Disk follows one policy

Lists that benefit from it keep rows on disk in the shared list cache:
- The cache lives in `Library/Caches`, so iOS may purge it. Its hard total cap is 200 MB, split into a quota for each list (table below).
- The least recently used data goes first. The cache is trimmed when the device is low on disk or after a memory warning, and it is cleared on sign-out.
- The cache never grows without bound.

| Quota | Size |
|---|---|
| Chief transcripts (rows read ahead) | 64 MB |
| Agent chat, subagent and Replay transcripts | 48 MB |
| Feed | 24 MB |
| Workspaces and session histories | 16 MB |
| Window spill (rows dropped from memory, per run) | 32 MB |
| Other lists | 16 MB |

Saved chats are not a cache: iOS must not purge them. They stay in `Library/Application Support`, each store under its own hard cap, outside the 200 MB:

| Store | Cap |
|---|---|
| Chief history database (`ConversationTranscriptCache`) | 256 MB |
| Agent transcript cache (`AgentTranscriptCache`) | 48 MB |

Every store above shows its size against its cap in Settings › Developer, and sign-out empties all of them. The app's list data never takes more than 504 MB of disk.

Only lists where it pays use the shared cache: transcripts, the Feed, and long workspace and session histories.

Check: a test fills each quota and confirms that the oldest data is evicted and no store passes its cap. Sign-out leaves every store empty.

## 8. The look does not change

Making a list faster or lighter must not change how it looks or behaves. The UX parity check captures the shipped list and the new head in the same states and compares them. The states are top, middle, after a fling, insert above, live update, section change, reorder, empty, loading and error, each in light and dark. Any change that wasn't intended fails the check.

Check: the parity check passes for every list in the inventory.

## Inventory

| List | Where | Grows without bound | Disk cache |
|---|---|---|---|
| Workspaces | `CmuxMobileWorkspaces/WorkspacesCollection.swift` | yes, with many workspaces and sessions | yes |
| Feed | `CmuxMobileFeed/FeedCollection.swift`, `FeedStore` | yes | yes |
| Home's Chief list | `CmuxMobileChief/ConversationsHome.swift`, `HomeChiefs.swift` | yes | no |
| Agent chat transcript | `CmuxMobileAgentChat/ChatTranscriptList.swift`, `AgentChatStore` | yes | yes |
| Subagent transcript | `CmuxMobileAgentChat/SubagentTranscriptHost.swift` | yes | yes |
| Replay | `CmuxMobileLive/AcpmuxReplay.swift` | yes | yes |
| Chief transcript | `Packages/iOS/CmuxConversation` (`ConversationTranscriptLayout`, history database) | yes | yes |
| Chats list and search | `CmuxMobileWorkspaces/AgentChatsScreen.swift`, `CmuxMobileShell/CloudChatsScreen.swift`, `CmuxMobileLive/CloudChatList.swift` | yes | no |
| Subagents list | `CmuxMobileAgentChat/ParityViews.swift` (`SubagentsScreen`, a native `List`) | yes | no |
| New session list and folder browser | `CmuxMobileWorkspaces/TaskComposerSheets.swift`, `AgentChooser.swift` | long folders | no |
| Artifacts | `CmuxMobileArtifacts/ArtifactsBrowser.swift` | yes | no |
| Tab grid and overview | `Packages/iOS/CmuxTabsKit` (`TabOverview`, `GridScroll`) | with many tabs | no |
| Diff viewer | `CmuxMobileDiff/DiffCodeList.swift` | long files | no |
| Live call transcript | `CmuxMobileVoice/LiveCallScreen.swift` | yes, during a call | no |
| Terminal scrollback | `CmuxMobileTerminal` (a window of the Mac's scrollback) | yes | no |

Lists that stay short (Settings pages, the command palette, sheets of a few rows) follow none of these rules: a plain native list is right for them.
