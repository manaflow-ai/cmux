//! `DeclarativePopupHost`'s decisions (Overlay/DeclarativePopupHost.swift), without the panel:
//! which models it shows, the tombstones it keeps, which page events it lets through and what
//! they carry, the model a submenu opens with, and the anchor in the web view's coordinates.

use super::super::popup::{Rect, RowKind};
use super::protocol::{Align, Event, EventType, Model, Row};
use super::validate::is_valid;
use serde::{Deserialize, Serialize};

/// The most tombstones a host keeps (DeclarativePopupHost.swift:206).
pub const RETIRED_BOUND: usize = 256;

/// One tombstone: a popup id and the newest revision that may no longer show.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Retired {
    pub id: String,
    pub revision: i64,
}

/// `retire(_:revision:)` (DeclarativePopupHost.swift:203): raises `id`'s tombstone; past the
/// bound drops the oldest one that is neither `id` nor the shown model's. The list keeps
/// insertion order (Swift's dictionary picks an unspecified "first").
pub fn retire(retired: &mut Vec<Retired>, id: &str, revision: i64, shown_id: Option<&str>) {
    match retired.iter_mut().find(|r| r.id == id) {
        Some(entry) => entry.revision = entry.revision.max(revision),
        None => retired.push(Retired { id: id.to_string(), revision: revision.max(-1) }),
    }
    if retired.len() > RETIRED_BOUND
        && let Some(oldest) =
            retired.iter().position(|r| r.id != id && Some(r.id.as_str()) != shown_id)
    {
        retired.remove(oldest);
    }
}

/// What the host currently shows.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Shown {
    pub id: String,
    pub revision: i64,
    /// `popup.isShown`: false once the panel hid but the model is still held.
    #[serde(default = "yes")]
    pub visible: bool,
}

fn yes() -> bool {
    true
}

/// The answer to `show(_:)`'s gates.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ShowDecision {
    pub shown: bool,
    /// A new presentation (not an update of the shown one): edits and focus start over.
    pub opening: bool,
    /// The `dismiss` event (reason `replaced`) the replaced popup gets.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub replaced: Option<Event>,
}

/// `show(_:...)`'s gates (DeclarativePopupHost.swift:92-110): `incoming` shows when it is valid,
/// newer than its tombstone and not older than the same popup on screen. Replacing another popup
/// retires it into `retired`. The window checks (a visible parent window) are the caller's.
pub fn show(incoming: &Model, shown: Option<&Shown>, retired: &mut Vec<Retired>) -> ShowDecision {
    let refused = ShowDecision { shown: false, opening: false, replaced: None };
    if !is_valid(incoming) {
        return refused;
    }
    let tombstone = retired.iter().find(|r| r.id == incoming.id).map_or(-1, |r| r.revision);
    if incoming.revision <= tombstone {
        return refused;
    }
    if let Some(current) = shown
        && current.id == incoming.id
        && incoming.revision < current.revision
    {
        return refused;
    }
    let opening = shown.is_none_or(|s| !s.visible || s.id != incoming.id);
    let mut replaced = None;
    if let Some(current) = shown
        && current.id != incoming.id
    {
        retire(retired, &current.id, current.revision, Some(&current.id));
        replaced = Some(Event {
            kind: EventType::Dismiss,
            popup_id: current.id.clone(),
            revision: current.revision,
            id: None,
            value: None,
            reason: Some("replaced".to_string()),
            edit_sequence: None,
        });
    }
    ShowDecision { shown: true, opening, replaced }
}

/// `enabledRows(_:)` (DeclarativePopupHost.swift:315): enabled rows, each followed by the
/// enabled rows it opens.
pub fn enabled_rows<'a>(rows: impl IntoIterator<Item = &'a Row>) -> Vec<&'a Row> {
    let mut out = Vec::new();
    for row in rows.into_iter().filter(|r| !r.is_disabled()) {
        out.push(row);
        if row.opens_children() {
            out.extend(enabled_rows(row.children.iter().flatten()));
        }
    }
    out
}

/// A page event the content view emits, before the host's gate.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Emitted {
    #[serde(rename = "type")]
    pub kind: EventType,
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub value: Option<String>,
    /// `content.selectionReason`.
    #[serde(default)]
    pub reason: Option<String>,
    /// `content.lastEditSequence`.
    #[serde(default)]
    pub last_edit_sequence: Option<i64>,
    /// `content.emittingRevision ?? content.model?.revision`.
    #[serde(default)]
    pub emitting_revision: Option<i64>,
}

/// What the host does with an emitted event.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EventOutcome {
    /// The event the page gets; `None` when the gate drops it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub event: Option<Event>,
    /// The edit goes into the root's input state (`record`, then `preservingLocalEdits`).
    pub records_edit: bool,
    /// A pick closes the popup (reason `pick`).
    pub dismisses: bool,
}

/// `event(_:id:value:reason:)` (DeclarativePopupHost.swift:219-261). `model` is this host's
/// (a submenu's for a child), `root` the root host's (`None`: the same).
pub fn event(model: &Model, root: Option<&Model>, emitted: &Emitted) -> EventOutcome {
    let dropped = EventOutcome { event: None, records_edit: false, dismisses: false };
    let current = root.unwrap_or(model);
    if current.id != model.id || current.revision != model.revision {
        return dropped;
    }
    let rows = enabled_rows(current.all_rows());
    let id = emitted.id.as_deref();
    let row = rows.iter().copied().find(|r| Some(r.id.as_str()) == id);
    let action_parent = rows
        .iter()
        .copied()
        .find(|r| r.actions.iter().flatten().any(|a| Some(a.id.as_str()) == id));
    let action =
        action_parent.and_then(|p| p.actions.iter().flatten().find(|a| Some(a.id.as_str()) == id));
    let search = model.search.as_ref();
    let search_enabled = search.is_some_and(|s| s.disabled != Some(true));
    let passes = match emitted.kind {
        EventType::Search => {
            id.is_some() && search.is_some_and(|s| Some(s.id.as_str()) == id) && search_enabled
        }
        EventType::Submit => {
            search.is_some_and(|s| s.submit_on_return == Some(true))
                && search_enabled
                && emitted.value.is_some()
                && (id.is_none() || row.is_some())
        }
        EventType::Complete => {
            search.is_some_and(|s| s.complete_on_tab == Some(true))
                && search_enabled
                && id.is_some()
                && emitted.value.is_some()
                && row.is_some_and(|r| {
                    r.kind == RowKind::Action && !r.is_disabled() && r.completion == emitted.value
                })
        }
        EventType::Pick => {
            row.is_some_and(|r| r.kind == RowKind::Action && !r.is_disabled())
                || (action.is_some_and(|a| a.disabled != Some(true))
                    && action_parent.is_some_and(|p| !p.is_disabled()))
        }
        EventType::Change => row.is_some_and(|r| {
            !r.is_disabled()
                && matches!(
                    r.kind,
                    RowKind::Toggle | RowKind::Choice | RowKind::Slider | RowKind::TextField
                )
                && (r.kind != RowKind::Choice
                    || r.options.iter().flatten().any(|o| {
                        Some(o.id.as_str()) == emitted.value.as_deref() && o.disabled != Some(true)
                    }))
        }),
        EventType::Highlight => row.is_some_and(|r| !r.is_disabled()),
        EventType::Navigate => {
            current.rail.as_ref().is_some_and(|r| !r.is_empty())
                && id.is_none()
                && matches!(emitted.value.as_deref(), Some("next" | "previous"))
        }
        EventType::Dismiss => false,
    };
    if !passes {
        return dropped;
    }
    let edits = emitted.kind == EventType::Search
        || (emitted.kind == EventType::Change && row.is_some_and(|r| r.kind == RowKind::TextField));
    let edit_sequence = if edits { emitted.last_edit_sequence } else { None };
    let carries_reason = matches!(emitted.kind, EventType::Submit | EventType::Highlight);
    let keep_open = action.and_then(|a| a.keep_open).or_else(|| row.and_then(|r| r.keep_open));
    EventOutcome {
        records_edit: edit_sequence.is_some() && id.is_some() && emitted.value.is_some(),
        dismisses: emitted.kind == EventType::Pick && keep_open != Some(true),
        event: Some(Event {
            kind: emitted.kind,
            popup_id: model.id.clone(),
            revision: emitted.emitting_revision.unwrap_or(model.revision),
            id: emitted.id.clone(),
            value: emitted.value.clone(),
            reason: if carries_reason { emitted.reason.clone() } else { None },
            edit_sequence,
        }),
    }
}

/// The model a submenu opens with (`open(_:from:)`, DeclarativePopupHost.swift:269-298, and the
/// same derivation in `update`): `row_id`'s children under the parent's identity, with no rail,
/// footer, columns, search or highlight, titled with the row's label and aligned to start.
/// `None` when the row is not an enabled row of `root` that opens children.
pub fn submenu(model: &Model, root: Option<&Model>, row_id: &str) -> Option<Model> {
    let current = root.unwrap_or(model);
    let row = enabled_rows(current.all_rows())
        .into_iter()
        .find(|r| r.id == row_id && r.opens_children())?;
    let rows = row.children.as_ref().filter(|c| !c.is_empty())?;
    let mut next = model.clone();
    next.rows = rows.clone();
    next.rail = None;
    next.rail_placement = None;
    next.footer = None;
    next.columns = None;
    next.columns_height = None;
    next.search_accessory = None;
    next.title = Some(row.label.clone());
    next.search = None;
    next.highlighted = None;
    next.parent_id = Some(model.id.clone());
    next.align = Align::Start;
    Some(next)
}

/// The anchor in the web view's coordinates (DeclarativePopupHost.swift:121-126): page points
/// times `zoom`, flipped against `bounds_height` when the view's y axis points up.
pub fn local_anchor(model: &Model, zoom: f64, flipped: bool, bounds_height: f64) -> Rect {
    let a = model.anchor;
    let local = Rect::new(
        a.left * zoom,
        a.top * zoom,
        (a.right - a.left) * zoom,
        (a.bottom - a.top) * zoom,
    );
    if flipped {
        local
    } else {
        Rect::new(local.x, bounds_height - (local.y + local.height), local.width, local.height)
    }
}
