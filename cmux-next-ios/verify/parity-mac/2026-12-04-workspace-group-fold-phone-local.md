# Collapse / Expand Workspace Group is each device's own view (the phone's fold and the Mac sidebar's fold are independent)

- Section: Workspaces
- Mac sends: none for a fold: the phone no longer sends `workspace_group.update {collapsed}` when a group header is tapped or folded from its menu (Collapse Others, Collapse All Groups, Expand All Groups); the Mac's `collapsed` in `list-personal` only seeds a group the phone has never seen
- Phone: a group header's tap, and its menu's Collapse / Expand Workspace Group and Options; the fold is kept per Mac and group on the phone and survives relaunches
- State: works
- Notes: Aziz, 2026-12-04: "ensure that workspace group collapsing / expanding doesn't do the same to the Mac, they're independent and are just modes of viewing the same data". A fold needs no Mac and cannot fail, so the "Couldn't expand …" / "Couldn't collapse …" toasts are gone. The Mac folding its sidebar never changes the phone's list, and the phone's taps never change the Mac's sidebar. The classic app kept the same rule (`MobileWorkspaceGroupCollapseStore`). Close Workspaces in Group on a pinned group still folds it on the Mac, as the Mac's own `closeGroup` does. Tests: `WorkspaceGroupFoldsTests`, `WorkspaceInboxPatchTests.aMacFoldLeavesThePhonesSectionAlone`.
