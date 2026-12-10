# Workspaces list: the Mac's display order, in pages from one snapshot

Status: draft (Aziz, 2026-12-08). This replaces the phone's own list ordering and its cold read. It
builds on #76945, which made the paged read reliable, and on #77177, whose held list and `since`
resume this reuses.

## Why

- **The order differs from the Mac.** Today the phone orders the list itself
  (`WorkspaceInbox.newestFirst`, the pinned sort by `pinIndex`, the Needs You / Pinned / Recent
  split). Before the sidebar document arrives it falls back to the daemon's order, and it orders
  Macs by their `macID` string. So it can differ from the Mac's sidebar.
- **Cold loads are slow.** One list row carries the workspace's whole tree (panes, splits, tabs,
  screens), about 4.6 KB. 1,489 rows are about 6.8 MB, which takes over 200 s at 256 kbit
  whatever the paging does.
- **Rows jump.** A row read before the arrangement draws flat, then moves under its header
  when the arrangement arrives.

## The rule

**The Mac decides the order. The phone draws the Mac's sequence as given and never sorts.**

The Mac computes the full display sequence for the presentation the phone shows:
- `sidebar`: Pinned, then the Mac's sidebar (groups, members and loose workspaces), in sidebar
  order;
- `needs_you`: the same, with the rows that need you first.

The sequence is section titles, group headers and workspace rows, in final order, with their
depth. The phone draws exactly that.

Ordering lives in one Rust function, `display_sequence` in `cmux-mobile-workspaces-list::display`.
It is built on `order::mac_order` (the Mac's own sidebar engine, `sidebar_doc::view`, `project`
and `sidebar_doc_listing::ordered`). The daemon calls it. The phone calls it only to apply a
delta the way the Mac would place it. A test checks the phone's result equals the Mac's next
snapshot. The Needs You rule ("an agent waits for a permission or an answer") is one Rust
predicate the daemon evaluates from its agent states.

## Protocol: `workspace-list-display-v1`

Capability `workspace-list-display-v1` on the daemon channel.

### Open

`list-display.open {presentation, viewport_rows, resume?: {snapshot, seq}}`

The daemon takes snapshot **S**: the display sequence plus slim rows, at change seq **N0**. It
replies with:
- `{snapshot: S, seq: N0, total, sequence_page: 0}`;
- the **first page**: the first `viewport_rows` entries of the sequence, plus their slim rows.

### Pages, pushed

The daemon then pushes the following pages without being asked, as events:

`list-display.page {snapshot, index, entries[], rows[]}`

- Pages are at most 32 KiB.
- Pages are cut in sequence order, so the phone always holds a complete prefix.

### Deltas, streamed

Every change after N0 is an event:

`list-display.delta {snapshot, seq, ops[]}`

The ops are:
- `row {id, fields}`: a slim row's new value;
- `insert {entry, after}`: a new entry, placed after `after` (an entry id, or `null` for the
  first);
- `move {id, after}`: an entry moves after another;
- `remove {id}`;
- `header {id, name, folded?}`.

Positions are always anchors ("X now after Y"), never indexes.

### Priority

The daemon writes deltas first, then the page the phone asked for next
(`list-display.want {snapshot, from}` when the user scrolls ahead), then the bulk pages. On a
slow link pipelining adds no bandwidth; it removes the round trip per page and keeps a change
from waiting behind megabytes of rows.

### On the phone

The phone keeps every delta since S, in seq order. When page k lands, it applies the deltas it
holds to that page's entries before drawing. So:
- a delta for a row the phone doesn't have yet waits and lands with its page;
- a move whose anchor isn't loaded yet takes the row out of the loaded prefix, and the row
  comes back in place when the anchor's page arrives;
- a move inside the loaded prefix animates.

The phone draws only the loaded prefix of the sequence, followed by the loading footer. A
partial list therefore always has its headers in place, and no row moves when the list
becomes whole.

### Presentation switch

`list-display.open` with the other presentation gives a new snapshot. The phone keeps the
rows it holds (slim rows are presentation-independent) and swaps in the new sequence.

### Resume

`resume: {snapshot, seq}` gets the deltas after `seq`, if the daemon still has that snapshot's
log. Otherwise it gets `too_old` and a fresh open. The phone holds its sequence, rows and seq
on disk (#77177's `held-lists`), so a relaunch draws at once and catches up.

### Retention

The daemon keeps one snapshot log per connected phone channel. It frees the log 10 minutes
after the channel closes, or when the log passes 4,096 ops; a later resume then gets
`too_old`.

## Slim rows

A list row carries only what the list draws:

```
{id, title, directory, branch?, last_activity,
 status: needs_you|working|done|idle, unread,
 agent?: {name, task?, waiting_phrase?},
 pinned, group?}
```

That's about 200–400 bytes instead of about 4.6 KB. The workspace's tree (panes, tabs,
screens) is read when the workspace opens, through the existing `list-workspaces` /
workspace reads.

## Multi-Mac

Within a Mac, the order is that Mac's sequence. The order of the Macs themselves comes from
the phone's Mac list order, the order the user sees and arranges in the Macs list. It does not
come from the `macID` string.

## "Group by Folder"

This is a phone-only setting today. It becomes a third presentation, `by_folder`, which the
Mac computes the same way. It stays out of slice 1; see "Left".

## Failure modes

- **The channel drops mid-pages:** resume with `{S, seq}`. The pages held stay; the missing
  pages are asked for with `want`.
- **The snapshot log is gone:** `too_old`, then a fresh open. The held rows by id stay drawn,
  with "Updating…" over them.
- **An older daemon without the capability:** today's path (#76945 paging).

## Slices

1. **This PR:**
   - the shared Rust display sequence (both presentations), the Needs You predicate and the
     slim row;
   - the daemon verb (open, pages, deltas, resume, retention);
   - the anchor-delta apply;
   - the parity, apply and no-move tests;
   - the bench.
2. **Next PR:** the phone.
   - It draws the Mac's sequence as given.
   - It removes `WorkspaceInbox`'s ordering (`newestFirst`, the `pinIndex` sort, the split
     order) and the daemon-order fallback.
   - It holds pages and deltas.
   - It adds the "no sort in the list path" source check and the displayed-equals-sent test.
