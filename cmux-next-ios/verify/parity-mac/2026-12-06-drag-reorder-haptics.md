# Trackpad tick as tabs shift while dragging to reorder (vertical left sidebar and horizontal tabs)

- Section: Sidebar
- Mac sends: nothing (app-local feel); `DragReorderHaptics` plays `NSHapticFeedbackManager` `.alignment` or `.levelChange` per new drop slot when `ui.haptics.dragReorder` (default on) is enabled, scoped strictly to rearranging tabs in the vertical left sidebar and horizontal tab bar (no vibrations on pane drags or other lists)
- Phone: workspace and tab reorder (the system list drag)
- State: missing
- Notes: the phone's reorders use the system drag, which gives its own lift and drop feedback but no tick per slot passed; a `UISelectionFeedbackGenerator` per slot is the phone's version. Not verified on a simulator (no haptics there).
