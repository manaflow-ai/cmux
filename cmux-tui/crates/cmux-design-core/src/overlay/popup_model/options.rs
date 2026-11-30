//! `OverlayOptions` (Overlay/OverlayOptions.swift): what a window overlay is and the defaults
//! its kind brings: which layer it sits in and whether clicks pass through it.

use super::super::popup::Rect;
use serde::{Deserialize, Serialize};

/// `OverlayOptions.Kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Tooltip,
    Popover,
    Toast,
    Menu,
    DragGhost,
    Dialog,
    Attached,
}

/// `OverlayLayer`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "type")]
pub enum Layer {
    /// Clipped to a pane.
    Pane {
        clip: Rect,
    },
    Window,
    Modal,
}

/// `OverlayOptions.init(kind:anchor:isModal:dismissOnEscape:dimsContent:passesThroughClicks:modalRegion:layer:)`'s
/// arguments; absent ones take Swift's defaults.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub kind: Kind,
    #[serde(default)]
    pub anchor: Option<Rect>,
    #[serde(default)]
    pub is_modal: bool,
    #[serde(default)]
    pub dismiss_on_escape: bool,
    #[serde(default)]
    pub dims_content: bool,
    #[serde(default)]
    pub passes_through_clicks: Option<bool>,
    #[serde(default)]
    pub modal_region: Option<Rect>,
    #[serde(default)]
    pub layer: Option<Layer>,
}

/// The options with every default filled in.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Options {
    pub kind: Kind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub anchor: Option<Rect>,
    pub is_modal: bool,
    pub dismiss_on_escape: bool,
    pub dims_content: bool,
    pub passes_through_clicks: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modal_region: Option<Rect>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub layer: Option<Layer>,
    pub holds_entrance: bool,
    pub keeps_content_alpha: bool,
    /// `effectiveLayer`: the layer, else modal for a dialog and the window for the rest.
    pub effective_layer: Layer,
}

/// `OverlayOptions.init(...)` and `effectiveLayer` (OverlayOptions.swift).
pub fn resolve(request: &Request) -> Options {
    let kind = request.kind;
    Options {
        kind,
        anchor: request.anchor,
        is_modal: request.is_modal,
        dismiss_on_escape: request.dismiss_on_escape,
        dims_content: request.dims_content,
        // Tooltips and drag ghosts never take the mouse unless asked to.
        passes_through_clicks: request
            .passes_through_clicks
            .unwrap_or(matches!(kind, Kind::Tooltip | Kind::DragGhost)),
        modal_region: request.modal_region,
        layer: request.layer,
        holds_entrance: false,
        keeps_content_alpha: false,
        effective_layer: request.layer.unwrap_or(if kind == Kind::Dialog {
            Layer::Modal
        } else {
            Layer::Window
        }),
    }
}

/// `OverlayOptions.dialog(dimsContent:)`: modal, Escape dismisses, dims by default.
pub fn dialog(dims_content: bool) -> Options {
    resolve(&Request {
        kind: Kind::Dialog,
        anchor: None,
        is_modal: true,
        dismiss_on_escape: true,
        dims_content,
        passes_through_clicks: None,
        modal_region: None,
        layer: None,
    })
}

/// `OverlayOptions.tooltip(at:)`.
pub fn tooltip(anchor: Rect) -> Options {
    resolve(&Request {
        kind: Kind::Tooltip,
        anchor: Some(anchor),
        is_modal: false,
        dismiss_on_escape: false,
        dims_content: false,
        passes_through_clicks: None,
        modal_region: None,
        layer: None,
    })
}
