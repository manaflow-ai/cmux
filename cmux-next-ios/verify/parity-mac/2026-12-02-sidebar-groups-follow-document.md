# Workspace groups sit where the Mac's sidebar document puts them (the Workspaces order, row for row)

- Section: Sidebar
- Mac sends: none new: the phone reads the sidebar document (`sidebar.get`) it already fetched; each group's place, name, color, fold and space come from its group item there
- Phone: the Workspaces list
- State: works
- Notes: Before, the phone placed groups by `list-personal`'s `top_index`, which the daemon only approximates from the document (`sidebar_doc_sync` write-back). On a live Mac with 277 loose and grouped rows and four groups, the Mac drew the groups at rows 53, 84, 85 and 140 and the phone drew them at 232, 254, 270 and 276. Now each group's slot is its first member's document row, so the two orders match row for row (checked against that Mac's own `list-workspaces`, `list-personal` and `sidebar.get`). Kit tests: `SidebarArrangementTests` (`parsesTheDocumentsGroups`, `theDocumentPlacesItsGroups`, `groupedWorkspacesFollowTheDocumentsOrder`). Still different, not in this change: workspaces of the Mac's Cloud VMs and other attached machines (their own `sec_m_` sections) are not in the phone's list for that Mac; nested groups, workspaces in custom sections, a group's Name or Recent sort, archived rows and the Recents and Settled folds are drawn only by the Mac.
