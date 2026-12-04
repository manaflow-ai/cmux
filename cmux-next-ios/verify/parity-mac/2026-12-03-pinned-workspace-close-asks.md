# Closing a pinned workspace asks first (Close Workspace, the row's close button, multi-row and bulk closes)

- Section: Workspaces
- Mac sends: nothing new; the question is the Mac app's own (cmux-window-rules `workspaces::close_prompt`, fact `pinned`), before it sends `close-workspace`
- Phone: closing a workspace from the Workspaces list
- State: missing
- Notes: The phone's close does not ask yet for a pinned workspace. It can read the same rule through the FFI when it adds a close question.
