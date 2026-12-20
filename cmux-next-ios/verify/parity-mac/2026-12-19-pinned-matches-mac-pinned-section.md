# Pinned on the iPhone is the Mac's Pinned section (the root pins, in the Mac's order)

- Section: Workspaces
- Mac sends: nothing new: the phone reads the sidebar document it already follows (`sidebar.get` and its live batches): Pinned is the workspaces at the top level of the Pinned band (`sec_pinned`, no parent), in their sibling order
- Phone: the Workspaces list's Pinned section; a workspace pinned inside its group (`extra.pinned`) stays in that group with its pin, as on the Mac; a pinned group's members list under their group's header above the Mac's section (pinning-DESIGN.md rule 6: they are not pinned)
- State: works
- Notes: Before, the phone took every workspace item in `sec_pinned` for a pin and sorted them by order key across sibling lists: a pinned group's members showed as pinned, ahead of the real pins (their keys rank only among their siblings). `workspace list --pinned` also answers members pinned inside a group; the Mac's Pinned section does not draw them, so neither does the phone. Updates are live through the same parser. Tests: `MacPinnedParityTests` (a captured Mac document against its daemon's `workspace list` answer), `WorkspaceInboxMacPinnedTests`, Rust `cmux-mobile-workspaces-list` `tests/pinned_parity.rs`.
