# Trackpad tick as items shift in a drag-to-reorder (sidebar, tabs, pinned rows, model picker)

- Section: Sidebar
- Mac sends: nothing (app-local feel); `DragReorderHaptics` plays `NSHapticFeedbackManager` `.alignment` or `.levelChange` per new drop slot when `ui.haptics.dragReorder` (default on) is enabled; webviews call the built-in page op `cmux.app.haptic.drag_reorder`
- Phone: workspace and tab reorder (the system list drag)
- State: missing
- Notes: the phone's reorders use the system drag, which gives its own lift and drop feedback but no tick per slot passed; a `UISelectionFeedbackGenerator` per slot is the phone's version. Not verified on a simulator (no haptics there).
