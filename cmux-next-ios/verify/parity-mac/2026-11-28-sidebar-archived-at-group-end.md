# Archived workspaces draw dimmed at the end of their group in the Mac sidebar (`SidebarLayoutOptions.sinksArchived`)

- Section: Sidebar
- Mac sends: none: the Mac's sidebar layout orders and dims its own rows; the archived flag is the document's, as before
- Phone: —
- State: not from a phone
- Notes: Mac-only chrome: it changes where the Mac's sidebar draws an archived row (in its group, last, dimmed) instead of leaving it out (cmux#51734). The phone's Workspaces list draws its own rows; archiving and unarchiving are unchanged. Settings > Sidebar > Archived Workspaces still lists them.
