//! The native popup wire (Overlay/PopupProtocol/*.swift, its web twin
//! webviews/src/ui/popupProtocol.ts). Swift's synthesized `Codable` drops absent and `null`
//! optionals on decode, ignores unknown keys, and leaves nil optionals out on encode; the serde
//! attributes here do the same, so a payload decodes and re-encodes to the same JSON.

use super::super::popup::RowKind;
use serde::{Deserialize, Serialize};

/// `NativePopupAlign`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Align {
    Start,
    End,
}

/// `NativePopupSide`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Side {
    Top,
    Bottom,
}

/// `NativePopupAutoHighlight`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AutoHighlight {
    None,
    First,
    Always,
}

/// `NativePopupRailPlacement`: where the rail's tabs sit.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RailPlacement {
    Symbols,
    Left,
    Top,
    Compact,
}

/// `NativePopupSliderStyle`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SliderStyle {
    Accent,
    Minimal,
}

/// `NativePopupEventType`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EventType {
    Pick,
    Change,
    Search,
    Highlight,
    Complete,
    Submit,
    Dismiss,
    /// Left or Right asked for the previous or next rail tab (`value` is `previous` or `next`).
    Navigate,
}

/// `NativePopupAnchor`: the anchor in the web view's CSS pixels.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Anchor {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
}

/// `NativePopupOption`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PopupOption {
    pub id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disabled: Option<bool>,
}

/// `NativePopupAction`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Action {
    pub id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keep_open: Option<bool>,
}

/// `NativePopupField`: the search row or a text field.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Field {
    pub id: String,
    pub value: String,
    pub placeholder: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub submit_on_return: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_highlight: Option<AutoHighlight>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub complete_on_tab: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edit_sequence: Option<i64>,
}

/// `NativePopupSliderStop`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SliderStop {
    pub value: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accessibility_label: Option<String>,
}

/// `NativePopupSlider`: a stepped slider over named stops.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Slider {
    pub stops: Vec<SliderStop>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected_value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recommended_value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recommended_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub maximum_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accessibility_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub style: Option<SliderStyle>,
}

/// `NativePopupRow`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Row {
    pub id: String,
    pub kind: RowKind,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shortcut: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disabled_reason: Option<String>,
    /// The row's work is running: a spinner in its trailing slot, no pick.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loading: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checked: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keep_open: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub options: Option<Vec<PopupOption>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub actions: Option<Vec<Action>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub children: Option<Vec<Row>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub maximum: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub step: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub slider: Option<Slider>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completion: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edit_sequence: Option<i64>,
    /// The trailing item of a row whose `children` open beside it, or a submenu's value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub side_label: Option<String>,
    /// A rail tab's agent mark.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark: Option<String>,
    /// A rail tab's text mark when it has no `mark`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub monogram: Option<String>,
}

impl Row {
    /// A row of `kind` with only its id and label set (the Swift memberwise init's defaults).
    pub fn new(id: &str, kind: RowKind, label: &str) -> Self {
        Row {
            id: id.into(),
            kind,
            label: label.into(),
            description: None,
            icon: None,
            shortcut: None,
            disabled: None,
            disabled_reason: None,
            loading: None,
            checked: None,
            value: None,
            keep_open: None,
            placeholder: None,
            options: None,
            actions: None,
            children: None,
            minimum: None,
            maximum: None,
            step: None,
            slider: None,
            completion: None,
            edit_sequence: None,
            side_label: None,
            mark: None,
            monogram: None,
        }
    }

    /// `NativePopupRow.isNoninteractive` (NativePopupRow+Presentation.swift:4).
    pub fn is_noninteractive(&self) -> bool {
        self.kind.is_noninteractive()
    }

    /// `NativePopupRow.opensChildren` (NativePopupRow+Presentation.swift:7): a submenu, or an
    /// action with children.
    pub fn opens_children(&self) -> bool {
        self.kind == RowKind::Submenu
            || (self.kind == RowKind::Action
                && self.children.as_ref().is_some_and(|c| !c.is_empty()))
    }

    /// `disabled == true`.
    pub fn is_disabled(&self) -> bool {
        self.disabled == Some(true)
    }
}

/// `NativePopupColumn`: one column of a popup laid out as columns.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Column {
    pub id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rail: Option<bool>,
    pub rows: Vec<Row>,
}

/// `NativePopupEvent`: what the host sends the page.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Event {
    #[serde(rename = "type")]
    pub kind: EventType,
    pub popup_id: String,
    pub revision: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edit_sequence: Option<i64>,
}

/// `NativePopupModel`: one popup the page asks for.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Model {
    pub schema_version: i64,
    pub id: String,
    pub revision: i64,
    pub anchor: Anchor,
    pub side: Side,
    pub align: Align,
    pub width: f64,
    pub rows: Vec<Row>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub search: Option<Field>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub highlighted: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rail: Option<Vec<Row>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rail_width: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rail_placement: Option<RailPlacement>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub footer: Option<Vec<Row>>,
    /// Columns side by side under the search row.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub columns: Option<Vec<Column>>,
    /// The columns' band is at most this tall.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub columns_height: Option<f64>,
    /// A control at the search row's leading edge.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub search_accessory: Option<Row>,
}

impl Model {
    /// `allRows` (NativePopupModel+Rows.swift:6): the rail, the search accessory, the rows, each
    /// column's rows, then the footer.
    pub fn all_rows(&self) -> Vec<&Row> {
        let mut all: Vec<&Row> = Vec::new();
        all.extend(self.rail.iter().flatten());
        all.extend(self.search_accessory.iter());
        all.extend(self.rows.iter());
        all.extend(self.columns.iter().flatten().flat_map(|c| c.rows.iter()));
        all.extend(self.footer.iter().flatten());
        all
    }

    /// `mappingRows(_:)` (NativePopupModel+Rows.swift:11): `transform` on each top-level list.
    pub fn mapping_rows(&self, mut transform: impl FnMut(&[Row]) -> Vec<Row>) -> Model {
        let mut next = self.clone();
        next.rows = transform(&self.rows);
        next.rail = self.rail.as_deref().map(&mut transform);
        next.footer = self.footer.as_deref().map(&mut transform);
        next.search_accessory = self
            .search_accessory
            .as_ref()
            .and_then(|a| transform(std::slice::from_ref(a)).into_iter().next());
        if let Some(columns) = next.columns.as_mut() {
            for column in columns {
                column.rows = transform(&column.rows);
            }
        }
        next
    }

    /// `hasColumns`.
    pub fn has_columns(&self) -> bool {
        self.columns.as_ref().is_some_and(|c| !c.is_empty())
    }
}
