# A tab or workspace you are using closes (on the Mac, by its program ending, or from another device)

- Section: Workspaces
- Mac sends: daemon tree deltas `tab-closed`, `pane-closed`, `screen-closed`, `workspace-closed` (and `surface-exited` first when the tab's program ended and close-on-exit closed it)
- Phone: the page lands on the tab the Mac's own close lands on (`cmux_focus_core::close_focus::tab`, through the iOS link FFI's `close_landing_tab`), or goes back to Workspaces when the workspace or its last tab closed; the top toast says what closed and on which Mac, and offers back unsent text (Copy Text); a Mac that only went away closes nothing
- State: works
- Notes: the Mac lands its own window by the same rule; the phone has no "who closed it" (the daemon's events do not say which client closed a tab), so the notice names the Mac. Verified on the simulator with the `closed-*` demos (ClosedUnderYouUITests) and with a fleet Mac dev build paired to a simulator.
