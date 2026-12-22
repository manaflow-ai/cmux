# Drag a workspace row to reorder (into, out of and between groups; Pinned among its band)

- Section: Sidebar
- Mac sends: `sidebar.apply {ops}`, the ops the Mac's own sidebar drag plans (`cmux_layout_reducer::sidebar_doc` `plan` `Drop`), planned on the phone over the Mac's `sidebar.get` document; a Mac without the document gets `set-personal-workspace` / `sidebar.move` next to the neighbour row
- Phone: Workspaces list, long press then drag a row (Mac order, no search, no Group by Folder)
- State: works
- Notes: The row lands at once; the Mac's answer settles it, a refusal slides it back with a toast. The phone's order equals the Mac's because both run one reducer. A drag never pins, unpins or crosses Macs, as on the Mac. Edge cases and their tests: [docs/workspace-drag-reorder.md](../../docs/workspace-drag-reorder.md). This row is the drag the frozen table's "Move Workspace Above… / Below…" row lists as missing.
