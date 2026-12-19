# Pinned on the iPhone is the Mac's pinned list (band rows and members pinned in their groups, in the Mac's order)

- Section: Workspaces
- Mac sends: nothing new: the phone reads the sidebar document it already follows (`sidebar.get` and its live batches) with the daemon's own rule for `workspace list --pinned` (`state::workspace_sidebar::decorate`): a workspace at the top level of the Pinned band, or a member pinned inside its group (`extra.pinned`), in display order (`sidebar_doc_order::order_in`)
- Phone: the Workspaces list's Pinned section; a pinned group's members list under their group's header above the Mac's section (pinning-DESIGN.md rule 6: they are not pinned)
- State: works
- Notes: Before, the phone took every workspace item in `sec_pinned` for a pin and sorted them by order key across sibling lists: a pinned group's members showed as pinned, ahead of the real pins (their keys rank only among their siblings), and members pinned in their group were left out of Pinned. A member pinned in its group keeps its mark and its group (no band tile: band Move Up / Down never anchors on it) and now lists in Pinned at its Mac place. Updates are live through the same parser. Tests: `MacPinnedParityTests` (a captured Mac document against its daemon's `workspace list` answer), `WorkspaceInboxMacPinnedTests`, Rust `cmux-mobile-workspaces-list` `tests/pinned_parity.rs`.
