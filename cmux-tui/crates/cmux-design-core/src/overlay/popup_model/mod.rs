//! The native popup's wire model and the decisions around it: decode and validate
//! (Overlay/PopupProtocol/*.swift, NativePopupModel+Validation.swift), the text-edit
//! acknowledgments (NativePopupInputState.swift), the declarative host's gates
//! (DeclarativePopupHost.swift), the screen placement (PopupPlacement.swift), the control
//! anchors (PopupAnchor.swift, PopoverAnchor.swift), the overlay options
//! (OverlayOptions.swift) and the tab-row tool wire (PaneTabRowTool.swift).
//!
//! Ops: `popup.NAME` (see [`call`]). Every op takes and answers camelCase JSON.

pub mod anchor;
pub mod host;
pub mod input;
pub mod options;
pub mod placement;
pub mod protocol;
pub mod tab_row;
pub mod validate;

use crate::ops::{OpError, OpResult, parse, reply};
use protocol::Model;
use serde::Deserialize;
use serde_json::{Value, json};

use super::popup::{Point, Rect};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct InputRecord {
    #[serde(default)]
    state: input::InputState,
    id: String,
    value: String,
    #[serde(default)]
    model: Option<Model>,
    /// The sequence the host's shared counter hands out (`allocate`), else floor + 1.
    #[serde(default)]
    allocated: Option<i64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct InputPreserve {
    #[serde(default)]
    state: input::InputState,
    model: Model,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Show {
    model: Value,
    #[serde(default)]
    shown: Option<host::Shown>,
    #[serde(default)]
    retired: Vec<host::Retired>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Retire {
    #[serde(default)]
    retired: Vec<host::Retired>,
    id: String,
    revision: i64,
    #[serde(default)]
    shown_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EventRequest {
    model: Model,
    #[serde(default)]
    root: Option<Model>,
    #[serde(flatten)]
    emitted: host::Emitted,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Submenu {
    model: Model,
    #[serde(default)]
    root: Option<Model>,
    row_id: String,
}

#[derive(Deserialize)]
struct Rows {
    rows: Vec<protocol::Row>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LocalAnchor {
    model: Model,
    #[serde(default = "one")]
    zoom: f64,
    #[serde(default = "yes")]
    flipped: bool,
    #[serde(default)]
    bounds_height: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Placement {
    anchor: Rect,
    size: placement::Size,
    #[serde(default = "below")]
    preferred: placement::Side,
    #[serde(default)]
    trailing: bool,
    #[serde(default)]
    centered: bool,
    screen: Rect,
    #[serde(default)]
    gap: Option<f64>,
    #[serde(default)]
    margin: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SideBySide {
    anchor: Rect,
    size: placement::Size,
    screen: Rect,
    #[serde(default)]
    gap: Option<f64>,
    #[serde(default)]
    margin: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Confinement {
    point: Point,
    size: placement::Size,
    viewport: Rect,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AnchorRequest {
    /// The control's anchor; or `point` for a right-click.
    #[serde(default)]
    anchor: Option<anchor::PopupAnchor>,
    #[serde(default)]
    point: Option<Point>,
    size: placement::Size,
    #[serde(default)]
    visible: Option<Rect>,
    #[serde(default)]
    window: Option<Rect>,
    #[serde(default)]
    flipped: bool,
}

impl AnchorRequest {
    fn anchor(&self) -> Result<anchor::PopupAnchor, OpError> {
        match (self.anchor, self.point) {
            (Some(anchor), _) => Ok(anchor),
            (None, Some(point)) => Ok(anchor::PopupAnchor::at_point(point)),
            (None, None) => Err(OpError::Invalid("an anchor or a point".to_string())),
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MenuPoint {
    bounds: Rect,
    #[serde(default)]
    flipped: bool,
    #[serde(default = "popover_gap")]
    gap: f64,
    #[serde(default)]
    edge: anchor::RectEdge,
    /// `NSView.toolbarOpensUpward`; with it, `menuHeight` is the menu's `size.height`.
    #[serde(default)]
    opens_upward: bool,
    #[serde(default)]
    menu_height: f64,
}

fn one() -> f64 {
    1.0
}
fn yes() -> bool {
    true
}
fn below() -> placement::Side {
    placement::Side::Below
}
fn popover_gap() -> f64 {
    anchor::POPOVER_GAP
}

/// `popup.NAME`:
/// - `decode` (model JSON): `{valid, model?}`, the model re-encoded when valid.
/// - `validate` (model JSON): `{valid, rule?}`, the first rule it breaks.
/// - `inputFields` `{model}`, `inputRecord` `{state, id, value, model?, allocated?}`,
///   `inputPreserve` `{state, model}`: the text-edit acknowledgments.
/// - `show` `{model, shown?, retired}`, `retire` `{retired, id, revision, shownId?}`,
///   `event` `{model, root?, type, id?, value?, reason?, lastEditSequence?, emittingRevision?}`,
///   `submenu` `{model, root?, rowId}`, `enabledRows` `{rows}`,
///   `localAnchor` `{model, zoom, flipped, boundsHeight}`: the declarative host.
/// - `placement`, `sideBySide`, `pointerConfinement`: `PopupPlacement`.
/// - `anchorCard`, `anchorMenuOrigin`: `PopupAnchor`; `popoverMenuPoint`: `CmuxPopoverAnchor`.
/// - `overlayOptions`: `OverlayOptions` resolved; `tabRowTool`: a `PaneTabRowTool` with defaults.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "decode" => match validate::decode(request) {
            Some(model) => Ok(json!({"valid": true, "model": reply(&model)?})),
            None => Ok(json!({"valid": false})),
        },
        "validate" => match serde::Deserialize::deserialize(request) {
            Ok(model) => Ok(match validate::validate(&model) {
                Ok(()) => json!({"valid": true}),
                Err(rule) => json!({"valid": false, "rule": rule}),
            }),
            Err(error) => {
                let error: serde_json::Error = error;
                Ok(json!({"valid": false, "rule": "decode", "error": error.to_string()}))
            }
        },
        "inputFields" => {
            #[derive(Deserialize)]
            struct R {
                model: Model,
            }
            let r: R = parse(request)?;
            let fields: serde_json::Map<String, Value> = input::fields(&r.model)
                .into_iter()
                .map(|(id, f)| {
                    (id, json!({"acknowledgment": f.acknowledgment, "identity": f.identity}))
                })
                .collect();
            Ok(Value::Object(fields))
        }
        "inputRecord" => {
            let mut r: InputRecord = parse(request)?;
            match r.allocated {
                Some(sequence) => {
                    r.state.record(&r.id, &r.value, r.model.as_ref(), Some(&move |_| sequence))
                }
                None => r.state.record(&r.id, &r.value, r.model.as_ref(), None),
            }
            reply(&r.state)
        }
        "inputPreserve" => {
            let mut r: InputPreserve = parse(request)?;
            let model = r.state.preserving_local_edits(&r.model);
            Ok(json!({"state": reply(&r.state)?, "model": reply(&model)?}))
        }
        "show" => {
            let mut r: Show = parse(request)?;
            let Ok(model) = Model::deserialize(&r.model) else {
                return Ok(
                    json!({"shown": false, "opening": false, "retired": reply(&r.retired)?}),
                );
            };
            let decision = host::show(&model, r.shown.as_ref(), &mut r.retired);
            let mut out = reply(&decision)?;
            if let Value::Object(map) = &mut out {
                map.insert("retired".to_string(), reply(&r.retired)?);
            }
            Ok(out)
        }
        "retire" => {
            let mut r: Retire = parse(request)?;
            host::retire(&mut r.retired, &r.id, r.revision, r.shown_id.as_deref());
            Ok(json!({"retired": reply(&r.retired)?}))
        }
        "event" => {
            let r: EventRequest = parse(request)?;
            reply(&host::event(&r.model, r.root.as_ref(), &r.emitted))
        }
        "submenu" => {
            let r: Submenu = parse(request)?;
            Ok(json!({"model": reply(&host::submenu(&r.model, r.root.as_ref(), &r.row_id))?}))
        }
        "enabledRows" => {
            let r: Rows = parse(request)?;
            let ids: Vec<&str> =
                host::enabled_rows(r.rows.iter()).into_iter().map(|row| row.id.as_str()).collect();
            Ok(json!({"ids": ids}))
        }
        "localAnchor" => {
            let r: LocalAnchor = parse(request)?;
            reply(&host::local_anchor(&r.model, r.zoom, r.flipped, r.bounds_height))
        }
        "placement" => {
            let r: Placement = parse(request)?;
            reply(&placement::frame(
                r.anchor,
                r.size,
                r.preferred,
                r.trailing,
                r.centered,
                r.screen,
                r.gap.unwrap_or(placement::GAP),
                r.margin.unwrap_or(placement::MARGIN),
            ))
        }
        "sideBySide" => {
            let r: SideBySide = parse(request)?;
            reply(&placement::side_by_side_frame(
                r.anchor,
                r.size,
                r.screen,
                r.gap.unwrap_or(placement::SIDE_GAP),
                r.margin.unwrap_or(placement::MARGIN),
            ))
        }
        "pointerConfinement" => {
            let r: Confinement = parse(request)?;
            reply(&placement::pointer_confinement(r.point.x, r.point.y, r.size, r.viewport))
        }
        "anchorCard" => {
            let r: AnchorRequest = parse(request)?;
            reply(&r.anchor()?.card_frame(r.size, r.visible, r.window))
        }
        "anchorMenuOrigin" => {
            let r: AnchorRequest = parse(request)?;
            reply(&r.anchor()?.menu_origin(r.size, r.flipped))
        }
        "popoverMenuPoint" => {
            let r: MenuPoint = parse(request)?;
            let point = if r.opens_upward {
                anchor::menu_point_for_menu(r.bounds, r.flipped, r.gap, true, r.menu_height)
            } else {
                anchor::menu_point(r.bounds, r.flipped, r.gap, r.edge)
            };
            reply(&point)
        }
        "overlayOptions" => reply(&options::resolve(&parse(request)?)),
        "tabRowTool" => reply(&parse::<tab_row::Tool>(request)?),
        _ => Err(OpError::Unknown),
    }
}
