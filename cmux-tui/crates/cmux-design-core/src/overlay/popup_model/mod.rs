//! The native popup's wire model and the decisions around it: decode and validate
//! (Overlay/PopupProtocol/*.swift, NativePopupModel+Validation.swift), the text-edit
//! acknowledgments (NativePopupInputState.swift), the declarative host's gates
//! (DeclarativePopupHost.swift), the screen placement (PopupPlacement.swift), the control
//! anchors (PopupAnchor.swift, PopoverAnchor.swift), the overlay options
//! (OverlayOptions.swift) and the tab-row tool wire (PaneTabRowTool.swift).
//!
//! Ops: `popup.NAME` (see [`call`]). Every op takes and answers camelCase JSON.

pub mod protocol;
