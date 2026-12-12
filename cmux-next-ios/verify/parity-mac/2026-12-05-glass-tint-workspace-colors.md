# Workspace and tab colors in a glass tint (`workspaceColors.indicatorStyle` `glass`, the new default)

- Section: Sidebar
- Mac sends: nothing new; the color is the workspace's `color` (`set-workspace-metadata {color}`) and the tab's tint, as before. The look is the Mac's own drawing of it.
- Phone: the workspace row shows the same color as a bar in its gutter (parity-mac.md, "Set Workspace Color…")
- State: partial
- Notes: cmux#75022 (Lawrence 2026-12-05 picked the glass tint from ten color styles). The phone reads and sets the same nine colors; it keeps its gutter bar instead of the glass tint until the phone's sidebar gets the same look, which is a design change of its own.
