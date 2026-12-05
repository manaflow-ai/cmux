# Each window keeps its own spaces: a space switch in one window never changes another, a new window starts in a space of its own, and New Space is only in the palette (2026-12-03)

- Section: Windows
- Mac sends: nothing new: the Mac app's window registry and sidebar (`WindowManager.spaces(of:)`, rule `RoomMembership.spaces`); New Space is the existing `space.new`
- Phone: —
- State: not from a phone
- Notes: Mac-only chrome: windows and the sidebar's space strip. A phone has no windows and shows no space strip or space menus, so it already matches "no space UI by default". Spaces themselves are unchanged: `cmux space create` and the Mac palette's New Space still make one. Replaces the 2026-11-15 row "Two windows on one space list the same workspaces" in [`../parity-mac.md`](../parity-mac.md).
