//! Parity with the Swift popup protocol and anchors (slice 5): NativePopupProtocolTests,
//! NativePopupSearchTests' input-state case, NativePopupRailPlacementTests' wire cases,
//! PopupAnchorTests, PopupPlacementCenteredTests and PointerMenuPlacementTests value for value;
//! the web side's sample payloads (webviews/src/ui/nativePopup.test.ts) round-trip; the
//! declarative host's gates (Overlay/DeclarativePopupHost.swift, whose tests need a window) get
//! golden cases citing its lines. Through `ops::call("popup.*")` where the op is the surface.

use cmux_design_core::ops::{OpError, call};
use cmux_design_core::overlay::popup::{Point, Rect, RowKind};
use cmux_design_core::overlay::popup_model::anchor::{self, Edge, PopupAnchor, RectEdge};
use cmux_design_core::overlay::popup_model::host::{self, Emitted, Retired, Shown};
use cmux_design_core::overlay::popup_model::input::InputState;
use cmux_design_core::overlay::popup_model::options::{self, Kind, Layer, Request};
use cmux_design_core::overlay::popup_model::placement::{self, HorizontalSide, Side, Size};
use cmux_design_core::overlay::popup_model::protocol::{
    Action, Align, Anchor, EventType, Field, Model, PopupOption, RailPlacement, Row, Slider,
    SliderStop,
};
use cmux_design_core::overlay::popup_model::validate::{self, is_valid, swift_double};
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("popup.{name}"), &request).unwrap_or_else(|e| panic!("popup.{name}: {e:?}"))
}

/// Numbers as f64, so `320` and `320.0` compare equal (JSONSerialization does the same).
fn norm(value: &Value) -> Value {
    match value {
        Value::Number(n) => json!(n.as_f64()),
        Value::Array(a) => Value::Array(a.iter().map(norm).collect()),
        Value::Object(o) => Value::Object(o.iter().map(|(k, v)| (k.clone(), norm(v))).collect()),
        other => other.clone(),
    }
}

fn row(id: &str, kind: RowKind, label: &str) -> Row {
    Row::new(id, kind, label)
}

fn field(id: &str, placeholder: &str) -> Field {
    Field {
        id: id.into(),
        value: String::new(),
        placeholder: placeholder.into(),
        disabled: None,
        submit_on_return: None,
        auto_highlight: None,
        complete_on_tab: None,
        edit_sequence: None,
    }
}

fn action(id: &str, label: &str, keep_open: Option<bool>) -> Action {
    Action { id: id.into(), label: label.into(), icon: None, disabled: None, keep_open }
}

fn bare(id: &str, width: f64, rows: Vec<Row>) -> Model {
    Model {
        schema_version: 1,
        id: id.into(),
        revision: 1,
        anchor: Anchor { left: 0.0, top: 0.0, right: 20.0, bottom: 20.0 },
        side: protocol_side_bottom(),
        align: Align::Start,
        width,
        rows,
        parent_id: None,
        title: None,
        search: None,
        highlighted: None,
        rail: None,
        rail_width: None,
        rail_placement: None,
        footer: None,
        columns: None,
        columns_height: None,
        search_accessory: None,
    }
}

fn protocol_side_bottom() -> cmux_design_core::overlay::popup_model::protocol::Side {
    cmux_design_core::overlay::popup_model::protocol::Side::Bottom
}

// MARK: NativePopupProtocolTests

/// NativePopupProtocolTests.model().
fn protocol_model() -> Model {
    let mut a = row("model:a", RowKind::Action, "Model A");
    a.description = Some("Current account".into());
    a.actions = Some(vec![action("favorite:a", "Favorite", Some(true))]);
    let mut harness = row("harness:a", RowKind::Action, "Harness A");
    harness.keep_open = Some(true);
    let mut effort = row("effort", RowKind::Choice, "Effort");
    effort.value = Some("high".into());
    effort.options =
        Some(vec![PopupOption { id: "high".into(), label: "High".into(), disabled: None }]);
    let mut model = bare("model-picker", 320.0, vec![a]);
    model.revision = 2;
    model.anchor = Anchor { left: 20.0, top: 30.0, right: 120.0, bottom: 60.0 };
    model.side = cmux_design_core::overlay::popup_model::protocol::Side::Top;
    model.search = Some(field("query", "Search models"));
    model.rail = Some(vec![harness]);
    model.rail_width = Some(44.0);
    model.footer = Some(vec![effort]);
    model
}

fn encoded(model: &Model) -> Value {
    serde_json::to_value(model).expect("encode")
}

#[test]
fn rich_rows_round_trip_without_flattening() {
    let model = protocol_model();
    let params = encoded(&model);
    assert_eq!(validate::decode(&params), Some(model));
    let out = op("decode", params.clone());
    assert_eq!(out["valid"], json!(true));
    assert_eq!(norm(&out["model"]), norm(&params));
}

#[test]
fn malformed_identity_and_geometry_are_rejected() {
    let mut model = protocol_model();
    model.width = f64::INFINITY;
    assert!(!is_valid(&model));
    model = protocol_model();
    let first = model.rows[0].clone();
    model.rows.push(first);
    assert!(!is_valid(&model));
    model = protocol_model();
    model.revision = -1;
    assert!(!is_valid(&model));
    model = protocol_model();
    let id = model.rows[0].id.clone();
    model.rows[0].actions = Some(vec![action(&id, "Duplicate", None)]);
    assert!(!is_valid(&model));
}

#[test]
fn invalid_slider_and_choice_are_rejected() {
    let mut model = protocol_model();
    let mut slider = row("effort", RowKind::Slider, "Effort");
    slider.minimum = Some(1.0);
    slider.maximum = Some(1.0);
    model.rows = vec![slider];
    assert!(!is_valid(&model));
    let mut choice = row("effort", RowKind::Choice, "Effort");
    choice.options = Some(vec![]);
    model.rows = vec![choice];
    assert!(!is_valid(&model));
    // Each also fails alone (the fixture's footer reuses "effort"; Swift's test does not tell).
    model.footer = None;
    assert_eq!(validate::validate(&model), Err("choice.options"));
    let mut slider = row("effort", RowKind::Slider, "Effort");
    slider.minimum = Some(1.0);
    slider.maximum = Some(1.0);
    model.rows = vec![slider];
    assert_eq!(validate::validate(&model), Err("slider.range"));
}

#[test]
fn named_slider_rejects_duplicate_stops_and_mismatched_range() {
    let mut model = protocol_model();
    model.footer = None;
    let stop = SliderStop {
        value: "only".into(),
        label: "Only".into(),
        description: None,
        accessibility_label: None,
    };
    let mut effort = row("effort", RowKind::Slider, "Effort");
    effort.value = Some("0".into());
    effort.minimum = Some(0.0);
    effort.maximum = Some(0.0);
    effort.step = Some(1.0);
    effort.slider = Some(Slider {
        stops: vec![stop.clone()],
        selected_value: None,
        default_value: None,
        recommended_value: None,
        recommended_label: None,
        minimum_label: None,
        maximum_label: None,
        accessibility_label: None,
        style: None,
    });
    model.rows = vec![effort];
    assert!(is_valid(&model));
    for value in ["-1", "1", "0.5", "nan", "not a number"] {
        model.rows[0].value = Some(value.into());
        assert!(!is_valid(&model), "{value}");
    }
    model.rows[0].value = Some("0".into());
    model.rows[0].slider.as_mut().expect("slider").stops.push(stop.clone());
    assert!(!is_valid(&model));
    model.rows[0].slider.as_mut().expect("slider").stops = vec![stop];
    model.rows[0].maximum = Some(2.0);
    assert!(!is_valid(&model));
}

#[test]
fn completion_metadata_is_bounded_and_only_valid_on_action_rows() {
    let mut model = protocol_model();
    let mut suggestion = row("suggestion", RowKind::Action, "Suggestion");
    suggestion.value = Some("opaque".into());
    suggestion.completion = Some("Named suggestion".into());
    model.rows = vec![suggestion];
    assert!(is_valid(&model));
    model.rows[0].kind = RowKind::Text;
    assert!(!is_valid(&model));
    model.rows[0].kind = RowKind::Action;
    model.rows[0].completion = Some("x".repeat(100_001));
    assert!(!is_valid(&model));
    model.rows[0].completion = Some("x".repeat(100_000));
    assert!(is_valid(&model));
}

#[test]
fn loading_round_trips_and_is_only_valid_on_interactive_rows() {
    let mut model = protocol_model();
    let mut run = row("run", RowKind::Action, "Run");
    run.disabled = Some(true);
    run.disabled_reason = Some("Sign in first".into());
    run.loading = Some(true);
    model.rows = vec![run];
    assert!(is_valid(&model));
    assert_eq!(validate::decode(&encoded(&model)), Some(model.clone()));
    model.rows[0].kind = RowKind::Section;
    assert!(!is_valid(&model));
}

#[test]
fn huge_anchors_and_non_numeric_plain_slider_values_are_rejected() {
    let mut model = protocol_model();
    model.anchor = Anchor { left: -f64::MAX, top: 0.0, right: f64::MAX, bottom: 10.0 };
    assert!(!is_valid(&model), "right - left overflows to infinity in the host");
    model = protocol_model();
    let mut volume = row("volume", RowKind::Slider, "Volume");
    volume.value = Some("0.5".into());
    volume.minimum = Some(0.0);
    volume.maximum = Some(1.0);
    model.rows = vec![volume];
    assert!(is_valid(&model));
    for bad in ["nan", "inf", "-infinity", "loud"] {
        model.rows[0].value = Some(bad.into());
        assert!(!is_valid(&model), "{bad} would reach NSSlider");
    }
}

// MARK: Validation.swift golden cases (no Swift test names them)

#[test]
fn swift_counts_graphemes_and_parses_doubles_like_foundation() {
    // Validation.swift:16 id.count <= 128: a family emoji is one character to Swift.
    let mut model = protocol_model();
    model.id = "👨‍👩‍👧".repeat(128);
    assert!(is_valid(&model));
    model.id = "👨‍👩‍👧".repeat(129);
    assert!(!is_valid(&model));
    // Validation.swift:76 `Double(value)`: hex floats parse, whitespace does not.
    assert_eq!(swift_double("0x1p3"), Some(8.0));
    assert_eq!(swift_double("-0x1.8p1"), Some(-3.0));
    assert_eq!(swift_double(" 1"), None);
    assert_eq!(swift_double("1 "), None);
    assert_eq!(swift_double(""), None);
    assert_eq!(swift_double("1e3"), Some(1000.0));
    assert!(swift_double("nan").is_some_and(f64::is_nan));
}

#[test]
fn geometry_bounds_match_validation_swift() {
    // Validation.swift:17 width in 120...1200; :24 railWidth in 40...width/2.
    for (width, ok) in
        [(119.0, false), (120.0, true), (1200.0, true), (1200.5, false), (f64::NAN, false)]
    {
        let mut model = bare("w", width, vec![row("a", RowKind::Action, "A")]);
        model.rail_width = None;
        assert_eq!(is_valid(&model), ok, "width {width}");
    }
    let mut model = bare("r", 320.0, vec![row("a", RowKind::Action, "A")]);
    for (rail, ok) in [(39.0, false), (40.0, true), (160.0, true), (160.5, false)] {
        model.rail_width = Some(rail);
        assert_eq!(is_valid(&model), ok, "railWidth {rail}");
    }
    // :20 the anchor's right/bottom may not precede left/top; |value| <= 1e6.
    model.rail_width = None;
    model.anchor = Anchor { left: 10.0, top: 0.0, right: 9.0, bottom: 0.0 };
    assert!(!is_valid(&model));
    model.anchor = Anchor { left: 0.0, top: 0.0, right: 1_000_000.0, bottom: 0.0 };
    assert!(is_valid(&model));
    model.anchor = Anchor { left: 0.0, top: 0.0, right: 1_000_000.5, bottom: 0.0 };
    assert!(!is_valid(&model));
    model.anchor = Anchor { left: 0.0, top: 0.0, right: 1.0, bottom: 1.0 };
    model.schema_version = 2;
    assert_eq!(validate::validate(&model), Err("schemaVersion"));
}

#[test]
fn columns_rules_match_validation_swift() {
    // Validation.swift:26-38.
    let column =
        |id: &str, width: Option<f64>| cmux_design_core::overlay::popup_model::protocol::Column {
            id: id.into(),
            label: "L".into(),
            width,
            rail: None,
            rows: vec![row(&format!("{id}-row"), RowKind::Action, "R")],
        };
    let mut model = bare("c", 320.0, vec![]);
    model.columns = Some(vec![column("a", Some(160.0)), column("b", Some(160.0))]);
    assert!(is_valid(&model));
    model.columns = Some(vec![column("a", Some(200.0)), column("b", Some(200.0))]);
    assert_eq!(validate::validate(&model), Err("columns.width"));
    model.columns = Some(vec![column("a", None), column("a", None)]);
    assert_eq!(validate::validate(&model), Err("column"));
    model.columns = Some(vec![]);
    assert_eq!(validate::validate(&model), Err("columns"));
    model.columns = Some((0..9).map(|i| column(&format!("c{i}"), None)).collect());
    assert_eq!(validate::validate(&model), Err("columns"));
    model.columns = Some(vec![column("a", None)]);
    model.rail_placement = Some(RailPlacement::Left);
    assert_eq!(validate::validate(&model), Err("columns"));
    model.rail_placement = None;
    model.columns_height = Some(39.0);
    assert_eq!(validate::validate(&model), Err("columnsHeight"));
    model.columns_height = Some(2000.0);
    assert!(is_valid(&model));
    model.columns = None;
    assert_eq!(validate::validate(&model), Err("columnsHeight"), "a height with no columns");
    // :39 an accessory needs a search and columns, and is a submenu or action.
    model.columns_height = None;
    model.columns = Some(vec![column("a", None)]);
    model.search_accessory = Some(row("acc", RowKind::Submenu, "Acc"));
    assert_eq!(validate::validate(&model), Err("searchAccessory"));
    model.search = Some(field("q", "Search"));
    assert!(is_valid(&model));
    model.search_accessory = Some(row("acc", RowKind::Toggle, "Acc"));
    assert_eq!(validate::validate(&model), Err("searchAccessory"));
}

#[test]
fn row_rules_match_validation_swift() {
    // Validation.swift:47 depth <= 16: seventeen nested levels pass, eighteen do not.
    let nest = |levels: usize| {
        let mut leaf = row("leaf", RowKind::Action, "Leaf");
        for level in 0..levels {
            let mut parent = row(&format!("level-{level}"), RowKind::Submenu, "Level");
            parent.children = Some(vec![leaf]);
            leaf = parent;
        }
        bare("deep", 320.0, vec![leaf])
    };
    assert!(is_valid(&nest(16)));
    assert_eq!(validate::validate(&nest(17)), Err("depth"));
    // :62 editSequence only on a text field, below 2^53 - 1.
    let mut text = row("t", RowKind::TextField, "T");
    text.edit_sequence = Some(validate::EDIT_SEQUENCE_END - 1);
    assert!(is_valid(&bare("e", 320.0, vec![text.clone()])));
    text.edit_sequence = Some(validate::EDIT_SEQUENCE_END);
    assert_eq!(validate::validate(&bare("e", 320.0, vec![text.clone()])), Err("row.editSequence"));
    text.kind = RowKind::Action;
    text.edit_sequence = Some(0);
    assert_eq!(validate::validate(&bare("e", 320.0, vec![text])), Err("row.editSequence"));
    // :55 mark is 1...128 characters.
    let mut marked = row("m", RowKind::Action, "M");
    marked.mark = Some(String::new());
    assert_eq!(validate::validate(&bare("m", 320.0, vec![marked])), Err("row.mark"));
    // :47 at most 1000 rows in one list.
    let many: Vec<Row> = (0..1000).map(|i| row(&format!("r{i}"), RowKind::Action, "R")).collect();
    let mut model = bare("many", 320.0, many);
    assert_eq!(validate::validate(&model), Ok(()));
    model.rows.push(row("one-more", RowKind::Action, "R"));
    assert_eq!(validate::validate(&model), Err("rows.count"));
    // The op names the rule; a payload that does not decode names "decode".
    let undecodable = op("validate", json!({"schemaVersion": 1}));
    assert_eq!((&undecodable["valid"], &undecodable["rule"]), (&json!(false), &json!("decode")));
    assert!(undecodable["error"].is_string());
    let mut fine = protocol_model();
    fine.footer = None;
    assert_eq!(op("validate", encoded(&fine)), json!({"valid": true}));
    assert_eq!(op("decode", json!([1])), json!({"valid": false}));
}

// MARK: NativePopupRailPlacementTests

/// NativePopupRailPlacementTests.model(_:tabs:).
fn rail_model(placement: RailPlacement, count: usize) -> Model {
    let mut rail: Vec<Row> = (0..count)
        .map(|index| {
            let mut tab = row(&format!("tab-{index}"), RowKind::Action, &format!("Tab {index}"));
            tab.checked = Some(index == 1);
            if index == 0 {
                tab.mark = Some("claude".into());
            } else {
                tab.monogram = Some("T".into());
            }
            tab
        })
        .collect();
    let mut add = row("add", RowKind::Action, "Add harness");
    add.icon = Some("action.add".into());
    rail.push(add);
    let mut first = row("model", RowKind::Action, "Model");
    first.shortcut = Some("⌘1".into());
    let mut model = bare("picker", 320.0, vec![first]);
    model.rail = Some(rail);
    model.rail_placement = Some(placement);
    model
}

#[test]
fn placement_marks_and_navigate_round_trip() {
    let mut model = rail_model(RailPlacement::Compact, 3);
    model.rail_width = Some(76.0);
    let params = encoded(&model);
    assert_eq!(params["railPlacement"], json!("compact"));
    assert_eq!(validate::decode(&params), Some(model.clone()));
    let event: cmux_design_core::overlay::popup_model::protocol::Event =
        serde_json::from_str(r#"{"type":"navigate","popupId":"p","revision":1,"value":"next"}"#)
            .expect("event");
    assert!(event.kind == EventType::Navigate && event.value.as_deref() == Some("next"));
    model.rail.as_mut().expect("rail")[0].monogram = Some(String::new());
    assert!(!is_valid(&model));
    model.rail.as_mut().expect("rail")[0].monogram = Some("123456789".into());
    assert!(!is_valid(&model));
}

#[test]
fn a_side_label_belongs_to_a_row_that_opens_children() {
    // NativePopupRailPlacementTests.actionRowWithLevelsOpensThemBesideIt, the validity half.
    let mut model = rail_model(RailPlacement::Symbols, 3);
    model.rows[0].side_label = Some("Medium".into());
    model.rows[0].actions = Some(vec![action("star", "☆", Some(true))]);
    let mut medium = row("medium", RowKind::Action, "Medium");
    medium.checked = Some(true);
    model.rows[0].children = Some(vec![row("low", RowKind::Action, "Low"), medium]);
    assert!(is_valid(&model));
    model.rows[0].children = None;
    assert!(!is_valid(&model), "a side label belongs to a row that opens children");
}

// MARK: Web payloads (webviews/src/ui/nativePopup.test.ts)

#[test]
fn web_sample_payloads_decode_and_re_encode_equal() {
    let samples = [
        json!({
            "schemaVersion": 1, "id": "model-picker", "revision": 3,
            "anchor": {"left": 20, "top": 30, "right": 120, "bottom": 60},
            "side": "top", "align": "start", "width": 320,
            "search": {"id": "query", "value": "", "placeholder": "Search models"},
            "rows": [{"id": "model:a", "kind": "action", "label": "Model A", "description": "Current account"}],
            "rail": [{"id": "harness:a", "kind": "action", "label": "Harness A", "keepOpen": true}],
            "railWidth": 44,
            "footer": [{"id": "effort", "kind": "choice", "label": "Effort", "value": "high",
                        "options": [{"id": "high", "label": "High"}]}]
        }),
        json!({
            "schemaVersion": 1, "id": "native", "revision": 1,
            "anchor": {"left": 0, "top": 0, "right": 10, "bottom": 10},
            "side": "bottom", "align": "start", "width": 240,
            "rows": [{"id": "0", "kind": "action", "label": "Native"}]
        }),
    ];
    for sample in samples {
        let out = op("decode", sample.clone());
        assert_eq!(out["valid"], json!(true), "{sample}");
        assert_eq!(norm(&out["model"]), norm(&sample));
    }
    // An unknown key is ignored and a null optional reads as absent, as Codable does.
    let mut extra = json!({
        "schemaVersion": 1, "id": "native", "revision": 1,
        "anchor": {"left": 0, "top": 0, "right": 10, "bottom": 10},
        "side": "bottom", "align": "start", "width": 240, "title": null, "future": 1,
        "rows": [{"id": "0", "kind": "action", "label": "Native"}]
    });
    assert_eq!(op("decode", extra.clone())["valid"], json!(true));
    extra["side"] = json!("left");
    assert_eq!(op("decode", extra), json!({"valid": false}));
}

// MARK: NativePopupSearchTests.pendingEditsCannotCrossAncestorIdentity

#[test]
fn pending_edits_cannot_cross_ancestor_identity() {
    let mut next = bare("search", 320.0, vec![]);
    let mut text = row("text", RowKind::TextField, "Text");
    text.value = Some("fresh".into());
    text.edit_sequence = Some(0);
    next.rows = vec![text.clone()];
    let mut state = InputState::default();
    state.record("text", "pending root", Some(&next), None);
    let mut parent = row("parent", RowKind::Submenu, "Parent");
    parent.children = Some(vec![text.clone()]);
    next.rows = vec![parent];
    let preserved = state.preserving_local_edits(&next);
    assert_eq!(
        preserved.rows[0].children.as_ref().expect("children")[0].value.as_deref(),
        Some("fresh")
    );
    state.record("text", "pending child", Some(&next), None);
    let mut replacement = row("replacement-parent", RowKind::Submenu, "Parent");
    replacement.children = Some(vec![text.clone()]);
    next.rows = vec![replacement];
    let preserved = state.preserving_local_edits(&next);
    assert_eq!(
        preserved.rows[0].children.as_ref().expect("children")[0].value.as_deref(),
        Some("fresh")
    );
    state.record("text", "pending replacement", Some(&next), None);
    next.rows = vec![text];
    assert_eq!(state.preserving_local_edits(&next).rows[0].value.as_deref(), Some("fresh"));
}

#[test]
fn unacknowledged_edits_survive_and_acknowledged_ones_retire() {
    // NativePopupInputState.swift:9-20: floor = max(sequence, ack), next = floor + 1; an edit
    // stays while the page's acknowledgment is below it.
    let mut model = bare("s", 320.0, vec![]);
    let mut search = field("query", "Search");
    search.edit_sequence = Some(5);
    model.search = Some(search);
    let state = op("inputRecord", json!({"id": "query", "value": "ab", "model": encoded(&model)}));
    assert_eq!(state["sequence"], json!(6));
    assert_eq!(state["lastSequence"], json!(6));
    assert_eq!(state["pending"]["query"]["identity"], json!(["search"]));
    let out = op("inputPreserve", json!({"state": state, "model": encoded(&model)}));
    assert_eq!(out["model"]["search"]["value"], json!("ab"));
    model.search.as_mut().expect("search").edit_sequence = Some(6);
    model.search.as_mut().expect("search").value = "abc".into();
    let out = op("inputPreserve", json!({"state": out["state"], "model": encoded(&model)}));
    assert_eq!(out["model"]["search"]["value"], json!("abc"));
    assert_eq!(out["state"]["pending"], json!({}));
    // The host's shared counter (DeclarativePopupHost.swift:251) hands out the sequence.
    let state = op(
        "inputRecord",
        json!({"id": "query", "value": "x", "model": encoded(&model), "allocated": 42}),
    );
    assert_eq!(state["sequence"], json!(42));
    // An unknown field records nothing and clears lastSequence.
    let state = op(
        "inputRecord",
        json!({"state": state, "id": "nope", "value": "x", "model": encoded(&model)}),
    );
    assert_eq!(state["lastSequence"], Value::Null);
    assert_eq!(state["sequence"], json!(42));
    // A disabled field is not live.
    model.search.as_mut().expect("search").disabled = Some(true);
    assert_eq!(op("inputFields", json!({"model": encoded(&model)})), json!({}));
}

// MARK: DeclarativePopupHost.swift golden cases

#[test]
fn show_gates_tombstones_and_replacement() {
    let model = protocol_model();
    let mut retired: Vec<Retired> = Vec::new();
    // :94 a revision at or below its tombstone never shows again.
    host::retire(&mut retired, &model.id, 2, None);
    assert!(!host::show(&model, None, &mut retired).shown);
    let mut newer = model;
    newer.revision = 3;
    let decision = host::show(&newer, None, &mut retired);
    assert!(decision.shown && decision.opening && decision.replaced.is_none());
    // :95 the same popup on screen refuses an older revision; an equal one is an update.
    let shown = Shown { id: newer.id.clone(), revision: 3, visible: true };
    let mut stale = newer.clone();
    stale.revision = 2;
    retired.clear();
    assert!(!host::show(&stale, Some(&shown), &mut retired).shown);
    let update = host::show(&newer, Some(&shown), &mut retired);
    assert!(update.shown && !update.opening);
    // :99-105 another popup retires the shown one and sends it dismiss "replaced".
    let other = bare("other", 240.0, vec![row("x", RowKind::Action, "X")]);
    let replaced = host::show(&other, Some(&shown), &mut retired);
    assert!(replaced.shown && replaced.opening);
    let event = replaced.replaced.expect("replaced");
    assert_eq!(
        serde_json::to_value(&event).expect("event"),
        json!({"type": "dismiss", "popupId": "model-picker", "revision": 3, "reason": "replaced"})
    );
    assert_eq!(retired, vec![Retired { id: "model-picker".into(), revision: 3 }]);
    // :92 an invalid model never shows.
    let mut invalid = other.clone();
    invalid.width = 10.0;
    assert!(!host::show(&invalid, None, &mut retired).shown);
    // Through the op, with the tombstones back.
    let out = op(
        "show",
        json!({"model": encoded(&other), "shown": {"id": "model-picker", "revision": 3}, "retired": []}),
    );
    assert_eq!(out["shown"], json!(true));
    assert_eq!(out["retired"], json!([{"id": "model-picker", "revision": 3}]));
}

#[test]
fn tombstones_are_bounded_and_keep_the_shown_ones() {
    // :203-206 max(old, revision); past 256 the oldest that is neither id nor the shown model goes.
    let mut retired = Vec::new();
    host::retire(&mut retired, "a", 5, None);
    host::retire(&mut retired, "a", 3, None);
    assert_eq!(retired[0].revision, 5);
    for i in 0..256 {
        host::retire(&mut retired, &format!("p{i}"), 1, Some("a"));
    }
    assert_eq!(retired.len(), 256);
    assert!(retired.iter().any(|r| r.id == "a"), "the shown model's tombstone stays");
    assert!(!retired.iter().any(|r| r.id == "p0"), "the oldest other one goes");
    let out =
        op("retire", json!({"retired": [{"id": "a", "revision": 1}], "id": "a", "revision": 4}));
    assert_eq!(out, json!({"retired": [{"id": "a", "revision": 4}]}));
}

fn emitted(kind: EventType, id: Option<&str>, value: Option<&str>) -> Emitted {
    Emitted {
        kind,
        id: id.map(Into::into),
        value: value.map(Into::into),
        reason: Some("keyboard".into()),
        last_edit_sequence: Some(9),
        emitting_revision: None,
    }
}

#[test]
fn event_gates_match_the_host() {
    let mut model = protocol_model();
    let ok = |model: &Model, e: Emitted| host::event(model, None, &e);
    // :236 pick: an enabled action row, or an enabled row action of an enabled row.
    let pick = ok(&model, emitted(EventType::Pick, Some("model:a"), None));
    assert!(pick.event.is_some() && pick.dismisses && !pick.records_edit);
    let favorite = ok(&model, emitted(EventType::Pick, Some("favorite:a"), None));
    assert!(favorite.event.is_some() && !favorite.dismisses, "keepOpen on the action");
    let harness = ok(&model, emitted(EventType::Pick, Some("harness:a"), None));
    assert!(harness.event.is_some() && !harness.dismisses, "keepOpen on the row");
    assert!(
        ok(&model, emitted(EventType::Pick, Some("effort"), None)).event.is_none(),
        "a choice is not picked"
    );
    assert!(ok(&model, emitted(EventType::Pick, Some("0"), None)).event.is_none());
    model.rows[0].disabled = Some(true);
    assert!(
        ok(&model, emitted(EventType::Pick, Some("favorite:a"), None)).event.is_none(),
        "its parent is disabled"
    );
    model.rows[0].disabled = None;
    // :239 change: an enabled option of a choice.
    assert!(ok(&model, emitted(EventType::Change, Some("effort"), Some("high"))).event.is_some());
    assert!(ok(&model, emitted(EventType::Change, Some("effort"), Some("low"))).event.is_none());
    assert!(ok(&model, emitted(EventType::Change, Some("model:a"), Some("x"))).event.is_none());
    // :227 search: the search's id; it carries the edit sequence; no reason.
    let search = ok(&model, emitted(EventType::Search, Some("query"), Some("mo")));
    let event = search.event.expect("search");
    assert_eq!((event.edit_sequence, event.reason.as_deref()), (Some(9), None));
    assert!(search.records_edit);
    assert!(ok(&model, emitted(EventType::Search, Some("other"), Some("mo"))).event.is_none());
    // :229 submit needs submitOnReturn; it carries the reason and no edit sequence.
    assert!(ok(&model, emitted(EventType::Submit, None, Some("mo"))).event.is_none());
    model.search.as_mut().expect("search").submit_on_return = Some(true);
    let submit = ok(&model, emitted(EventType::Submit, None, Some("mo"))).event.expect("submit");
    assert_eq!((submit.reason.as_deref(), submit.edit_sequence), (Some("keyboard"), None));
    assert!(ok(&model, emitted(EventType::Submit, Some("gone"), Some("mo"))).event.is_none());
    assert!(ok(&model, emitted(EventType::Submit, None, None)).event.is_none());
    // :232 complete: completeOnTab and the row's completion equal to the value.
    model.search.as_mut().expect("search").complete_on_tab = Some(true);
    model.rows[0].completion = Some("Model A".into());
    assert!(
        ok(&model, emitted(EventType::Complete, Some("model:a"), Some("Model A"))).event.is_some()
    );
    assert!(
        ok(&model, emitted(EventType::Complete, Some("model:a"), Some("Model"))).event.is_none()
    );
    // :244 navigate: a rail, no id, next or previous.
    assert!(ok(&model, emitted(EventType::Navigate, None, Some("next"))).event.is_some());
    assert!(ok(&model, emitted(EventType::Navigate, None, Some("up"))).event.is_none());
    assert!(
        ok(&model, emitted(EventType::Navigate, Some("harness:a"), Some("next"))).event.is_none()
    );
    // :246 the page's own dismiss never echoes back.
    assert!(ok(&model, emitted(EventType::Dismiss, None, None)).event.is_none());
    // :242 highlight: an enabled row; the reason rides along.
    let highlight =
        ok(&model, emitted(EventType::Highlight, Some("model:a"), None)).event.expect("highlight");
    assert_eq!(highlight.reason.as_deref(), Some("keyboard"));
    // :220 a child's event against a root that moved on is dropped.
    let mut root = model.clone();
    root.revision = 9;
    assert!(
        host::event(&model, Some(&root), &emitted(EventType::Pick, Some("model:a"), None))
            .event
            .is_none()
    );
    // Through the op: the emitting revision wins (:254).
    let out = op(
        "event",
        json!({"model": encoded(&model), "type": "pick", "id": "model:a", "emittingRevision": 1}),
    );
    assert_eq!(
        out["event"],
        json!({"type": "pick", "popupId": "model-picker", "revision": 1, "id": "model:a"})
    );
    assert_eq!(out["dismisses"], json!(true));
}

#[test]
fn submenus_open_with_the_rows_children_under_the_parent() {
    // :269-298.
    let mut model = protocol_model();
    model.align = Align::End;
    let mut more = row("more", RowKind::Submenu, "More");
    more.children = Some(vec![row("child", RowKind::Action, "Child")]);
    model.rows.push(more);
    let sub = host::submenu(&model, None, "more").expect("submenu");
    assert_eq!(sub.rows, vec![row("child", RowKind::Action, "Child")]);
    assert_eq!(
        (sub.title.as_deref(), sub.parent_id.as_deref(), sub.align),
        (Some("More"), Some("model-picker"), Align::Start)
    );
    assert!(
        sub.rail.is_none()
            && sub.footer.is_none()
            && sub.search.is_none()
            && sub.rail_width == Some(44.0)
    );
    assert_eq!((sub.id.as_str(), sub.revision), ("model-picker", 2));
    assert!(
        host::submenu(&model, None, "model:a").is_none(),
        "an action with no children opens nothing"
    );
    model.rows[1].disabled = Some(true);
    assert!(host::submenu(&model, None, "more").is_none());
    assert_eq!(
        op("submenu", json!({"model": encoded(&model), "rowId": "more"})),
        json!({"model": null})
    );
    // :315 enabledRows: children of rows that open them, after their row.
    model.rows[1].disabled = None;
    let ids = op("enabledRows", json!({"rows": serde_json::to_value(&model.rows).expect("rows")}));
    assert_eq!(ids, json!({"ids": ["model:a", "more", "child"]}));
}

#[test]
fn the_anchor_scales_with_zoom_and_flips_in_an_unflipped_view() {
    // :121-126.
    let model = protocol_model();
    assert_eq!(host::local_anchor(&model, 2.0, true, 500.0), Rect::new(40.0, 60.0, 200.0, 60.0));
    assert_eq!(host::local_anchor(&model, 2.0, false, 500.0), Rect::new(40.0, 380.0, 200.0, 60.0));
    let out = op(
        "localAnchor",
        json!({"model": encoded(&model), "zoom": 1, "flipped": false, "boundsHeight": 100}),
    );
    assert_eq!(norm(&out), norm(&json!({"x": 20, "y": 40, "width": 100, "height": 30})));
}

// MARK: PopupAnchorTests

const SCREEN: Rect = Rect::new(0.0, 0.0, 1000.0, 800.0);
const CARD: Size = Size { width: 240.0, height: 300.0 };

fn anchored(rect: Rect, edge: Edge) -> PopupAnchor {
    PopupAnchor::new(rect, edge, 2.0, 4.0)
}

fn max_x(r: Rect) -> f64 {
    r.x + r.width
}
fn max_y(r: Rect) -> f64 {
    r.y + r.height
}
fn contains(outer: Rect, inner: Rect) -> bool {
    inner.x >= outer.x
        && inner.y >= outer.y
        && max_x(inner) <= max_x(outer)
        && max_y(inner) <= max_y(outer)
}

#[test]
fn a_trailing_anchor_puts_the_cards_trailing_edge_on_the_controls() {
    let card = anchored(Rect::new(600.0, 500.0, 20.0, 20.0), Edge::Trailing).card_frame(
        CARD,
        Some(SCREEN),
        None,
    );
    assert_eq!(card, Rect::new(380.0, 198.0, 240.0, 300.0));
}

#[test]
fn a_leading_anchor_puts_the_cards_leading_edge_on_the_controls() {
    let card = anchored(Rect::new(40.0, 500.0, 100.0, 20.0), Edge::Leading).card_frame(
        CARD,
        Some(SCREEN),
        None,
    );
    assert!(card.x == 40.0 && max_y(card) == 498.0);
}

#[test]
fn with_no_room_below_the_card_opens_above() {
    let card = anchored(Rect::new(600.0, 100.0, 20.0, 20.0), Edge::Trailing).card_frame(
        CARD,
        Some(SCREEN),
        None,
    );
    assert_eq!(card.y, 122.0);
}

#[test]
fn a_card_that_would_leave_the_screen_flips_or_slides_back() {
    let card = anchored(Rect::new(10.0, 500.0, 20.0, 20.0), Edge::Trailing).card_frame(
        CARD,
        Some(SCREEN),
        None,
    );
    assert_eq!(card.x, 10.0);
    let near_right = anchored(Rect::new(980.0, 500.0, 20.0, 20.0), Edge::Leading).card_frame(
        CARD,
        Some(SCREEN),
        None,
    );
    assert_eq!(max_x(near_right), 996.0);
}

#[test]
fn a_card_in_a_window_flips_to_stay_inside_it() {
    let window = Rect::new(200.0, 100.0, 700.0, 600.0);
    let card = anchored(Rect::new(360.0, 500.0, 20.0, 20.0), Edge::Trailing).card_frame(
        CARD,
        Some(SCREEN),
        Some(window),
    );
    assert_eq!(card, Rect::new(360.0, 198.0, 240.0, 300.0));
    let near_right = anchored(Rect::new(860.0, 500.0, 20.0, 20.0), Edge::Leading).card_frame(
        CARD,
        Some(SCREEN),
        Some(window),
    );
    assert_eq!(max_x(near_right), 880.0);
}

#[test]
fn a_card_with_no_room_above_or_below_stays_inside_the_window() {
    let window = Rect::new(200.0, 100.0, 700.0, 400.0);
    let card = anchored(Rect::new(600.0, 380.0, 20.0, 20.0), Edge::Trailing).card_frame(
        CARD,
        Some(SCREEN),
        Some(window),
    );
    assert_eq!(card.y, 104.0, "card {card:?} in window {window:?}");
    assert!(contains(window, card), "card {card:?} in window {window:?}");
}

#[test]
fn a_card_with_no_screen_still_keeps_to_its_window() {
    let window = Rect::new(100.0, 200.0, 900.0, 600.0);
    let button = Rect::new(242.0, 700.0, 20.0, 20.0);
    let card = anchored(button, Edge::Trailing).card_frame(CARD, None, Some(window));
    assert!(contains(window, card), "card {card:?} leaves the window {window:?}");
    assert_eq!(card.x, 242.0, "card {card:?} is not on the button's leading edge");
    // A window narrower than the card bounds nothing on that axis (as the screen would).
    let narrow = Rect::new(100.0, 200.0, 200.0, 600.0);
    let wide = anchored(button, Edge::Trailing).card_frame(CARD, None, Some(narrow));
    assert!(
        max_x(wide) == 262.0 && max_y(wide) == 698.0,
        "card {wide:?} is not under the button's trailing edge"
    );
    // With neither, the card is placed as anchored.
    assert_eq!(anchored(button, Edge::Trailing).card_frame(CARD, None, None).x, 22.0);
}

#[test]
fn a_card_wider_than_its_window_keeps_to_the_screen() {
    let window = Rect::new(200.0, 100.0, 200.0, 600.0);
    let card = anchored(Rect::new(360.0, 500.0, 20.0, 20.0), Edge::Trailing).card_frame(
        CARD,
        Some(SCREEN),
        Some(window),
    );
    assert_eq!(max_x(card), 380.0);
}

#[test]
fn a_menu_origin_sits_under_the_control_in_flipped_and_unflipped_views() {
    let anchor = anchored(Rect::new(300.0, 10.0, 20.0, 20.0), Edge::Trailing);
    assert_eq!(anchor.menu_origin(CARD, true), Point { x: 80.0, y: 32.0 });
    assert_eq!(anchor.menu_origin(CARD, false), Point { x: 80.0, y: 8.0 });
}

#[test]
fn a_point_anchor_opens_at_the_point() {
    let card =
        PopupAnchor::at_point(Point { x: 500.0, y: 600.0 }).card_frame(CARD, Some(SCREEN), None);
    assert!(card.x == 500.0 && max_y(card) == 600.0);
    let out = op(
        "anchorCard",
        json!({"point": {"x": 500, "y": 600}, "size": {"width": 240, "height": 300}, "visible": {"x": 0, "y": 0, "width": 1000, "height": 800}}),
    );
    assert_eq!(norm(&out), norm(&json!({"x": 500, "y": 300, "width": 240, "height": 300})));
    let out = op(
        "anchorMenuOrigin",
        json!({"anchor": {"rect": {"x": 300, "y": 10, "width": 20, "height": 20}, "edge": "trailing", "gap": 2, "margin": 4}, "size": {"width": 240, "height": 300}, "flipped": true}),
    );
    assert_eq!(norm(&out), norm(&json!({"x": 80, "y": 32})));
    assert_eq!(anchor::DEFAULT_GAP, placement::GAP);
    assert_eq!(anchor::DEFAULT_GAP, 1.0);
    let out = op(
        "anchorCard",
        json!({"anchor": {"rect": {"x": 600, "y": 500, "width": 20, "height": 20}, "edge": "trailing"}, "size": {"width": 240, "height": 300}, "visible": {"x": 0, "y": 0, "width": 1000, "height": 800}}),
    );
    assert_eq!(norm(&out), norm(&json!({"x": 380, "y": 199, "width": 240, "height": 300})));
    assert!(matches!(
        call("popup.anchorCard", &json!({"size": {"width": 1, "height": 1}})),
        Err(OpError::Invalid(_))
    ));
}

// MARK: PopoverAnchor.swift golden cases

#[test]
fn the_popover_menu_point_is_under_the_trigger() {
    // PopoverAnchor.swift:20-31.
    let bounds = Rect::new(0.0, 0.0, 30.0, 20.0);
    let gap = anchor::POPOVER_GAP;
    assert_eq!(anchor::menu_point(bounds, true, gap, RectEdge::MaxY), Point { x: 0.0, y: 26.0 });
    assert_eq!(anchor::menu_point(bounds, false, gap, RectEdge::MaxY), Point { x: 0.0, y: -6.0 });
    assert_eq!(anchor::menu_point(bounds, true, gap, RectEdge::MinY), Point { x: 0.0, y: -6.0 });
    assert_eq!(anchor::menu_point(bounds, false, gap, RectEdge::MinY), Point { x: 0.0, y: 26.0 });
    assert_eq!(anchor::menu_point(bounds, false, gap, RectEdge::MinX), Point { x: 0.0, y: 20.0 });
    assert_eq!(anchor::menu_point(bounds, true, gap, RectEdge::MaxX), Point { x: 0.0, y: 20.0 });
    // :38-41 an omnibar row at the pane's bottom opens the menu upward by its height.
    assert_eq!(
        anchor::menu_point_for_menu(bounds, true, gap, true, 100.0),
        Point { x: 0.0, y: -106.0 }
    );
    assert_eq!(
        anchor::menu_point_for_menu(bounds, false, gap, true, 100.0),
        Point { x: 0.0, y: 126.0 }
    );
    assert_eq!(
        anchor::menu_point_for_menu(bounds, false, gap, false, 100.0),
        Point { x: 0.0, y: -6.0 }
    );
    let out = op(
        "popoverMenuPoint",
        json!({"bounds": {"x": 5, "y": 0, "width": 30, "height": 20}, "flipped": true}),
    );
    assert_eq!(norm(&out), norm(&json!({"x": 5, "y": 26})));
}

// MARK: PopupPlacementCenteredTests

const WIDE: Rect = Rect::new(0.0, 0.0, 1440.0, 900.0);
const MENU: Size = Size { width: 320.0, height: 400.0 };

fn mid_x(r: Rect) -> f64 {
    r.x + r.width / 2.0
}

fn place(anchor: Rect, size: Size, centered: bool, screen: Rect) -> placement::Placed<Side> {
    placement::frame(
        anchor,
        size,
        Side::Below,
        false,
        centered,
        screen,
        placement::GAP,
        placement::MARGIN,
    )
}

#[test]
fn a_centered_popup_sits_centered_under_its_anchor() {
    let pill = Rect::new(680.0, 800.0, 80.0, 24.0);
    let placed = place(pill, MENU, true, WIDE);
    assert_eq!(placed.side, Side::Below);
    assert_eq!(mid_x(placed.frame), mid_x(pill));
    assert_eq!(max_y(placed.frame), pill.y - placement::GAP);
}

#[test]
fn a_leading_popup_still_starts_at_its_anchors_leading_edge() {
    let pill = Rect::new(680.0, 800.0, 80.0, 24.0);
    assert_eq!(place(pill, MENU, false, WIDE).frame.x, pill.x);
}

#[test]
fn a_centered_popup_keeps_its_width_under_a_fractional_anchor() {
    let pill = Rect::new(680.25, 800.0, 61.3, 24.0);
    let frame = place(pill, MENU, true, WIDE).frame;
    assert_eq!(frame.width, 320.0);
    assert!((mid_x(frame) - mid_x(pill)).abs() <= 0.5);
}

#[test]
fn a_centered_popup_stays_on_the_screen() {
    let pill = Rect::new(10.0, 800.0, 80.0, 24.0);
    assert_eq!(place(pill, MENU, true, WIDE).frame.x, 6.0);
}

#[test]
fn a_submenu_opens_to_the_right_when_there_is_room() {
    let row = Rect::new(600.0, 500.0, 120.0, 28.0);
    let placed =
        placement::side_by_side_frame(row, CARD, WIDE, placement::SIDE_GAP, placement::MARGIN);
    assert_eq!(placed.side, HorizontalSide::Right);
    assert_eq!(placed.frame.x, max_x(row) + 4.0);
    assert_eq!(max_y(placed.frame), max_y(row));
}

#[test]
fn a_submenu_flips_to_the_left_at_the_screen_edge() {
    let row = Rect::new(1300.0, 500.0, 90.0, 28.0);
    let placed =
        placement::side_by_side_frame(row, CARD, WIDE, placement::SIDE_GAP, placement::MARGIN);
    assert_eq!(placed.side, HorizontalSide::Left);
    assert_eq!(max_x(placed.frame), row.x - 4.0);
    assert!(max_x(placed.frame) <= max_x(WIDE) - 6.0);
    let out = op(
        "sideBySide",
        json!({"anchor": {"x": 1300, "y": 500, "width": 90, "height": 28}, "size": {"width": 240, "height": 300}, "screen": {"x": 0, "y": 0, "width": 1440, "height": 900}}),
    );
    assert_eq!(
        norm(&out),
        norm(&json!({"frame": {"x": 1056, "y": 228, "width": 240, "height": 300}, "side": "left"}))
    );
}

#[test]
fn a_control_anchored_frame_is_integral() {
    // PopupPlacement.swift:41 `frame.integral` unless the anchor is a point.
    let placed = place(
        Rect::new(10.5, 500.25, 20.0, 20.0),
        Size { width: 100.4, height: 50.0 },
        false,
        WIDE,
    );
    assert_eq!(placed.frame, Rect::new(10.0, 449.0, 101.0, 51.0));
    let out = op(
        "placement",
        json!({"anchor": {"x": 10.5, "y": 500.25, "width": 20, "height": 20}, "size": {"width": 100.4, "height": 50}, "screen": {"x": 0, "y": 0, "width": 1440, "height": 900}, "preferred": "above"}),
    );
    assert_eq!(out["side"], json!("above"));
    assert_eq!(norm(&out["frame"]), norm(&json!({"x": 10, "y": 521, "width": 101, "height": 51})));
}

// MARK: PointerMenuPlacementTests

const VIEWPORT: Rect = Rect::new(100.0, 80.0, 800.0, 600.0);

fn pointer(x: f64, y: f64, height: f64) -> placement::Placed<Side> {
    placement::frame(
        Rect::new(x, y, 0.0, 0.0),
        Size { width: 180.0, height },
        Side::Below,
        false,
        false,
        VIEWPORT,
        0.0,
        0.0,
    )
}

#[test]
fn opens_down_when_the_whole_menu_fits_exactly() {
    let placed = pointer(240.0, 320.0, 240.0);
    assert_eq!(placed.side, Side::Below);
    assert_eq!(placed.frame, Rect::new(240.0, 80.0, 180.0, 240.0));
}

#[test]
fn opens_up_and_left_at_the_bottom_right_pointer() {
    let placed = pointer(870.0, 100.0, 240.0);
    assert_eq!(placed.side, Side::Above);
    assert_eq!(placed.frame, Rect::new(690.0, 100.0, 180.0, 240.0));
}

#[test]
fn slides_toward_the_roomier_side_when_neither_fits() {
    let down = pointer(240.0, 400.0, 440.0);
    assert_eq!(down.side, Side::Below);
    assert_eq!(down.frame, Rect::new(240.0, 80.0, 180.0, 440.0));
    let up = pointer(240.0, 360.0, 440.0);
    assert_eq!(up.side, Side::Above);
    assert_eq!(up.frame, Rect::new(240.0, 240.0, 180.0, 440.0));
}

#[test]
fn confines_native_tracking_to_the_fitting_side_or_the_whole_window() {
    let confinement = |y: f64, height: f64| {
        placement::pointer_confinement(240.0, y, Size { width: 180.0, height }, VIEWPORT)
    };
    assert_eq!(confinement(400.0, 240.0), Rect::new(100.0, 80.0, 800.0, 320.0));
    assert_eq!(confinement(100.0, 240.0), Rect::new(100.0, 100.0, 800.0, 580.0));
    assert_eq!(confinement(360.0, 440.0), VIEWPORT);
    let out = op(
        "pointerConfinement",
        json!({"point": {"x": 240, "y": 400}, "size": {"width": 180, "height": 240}, "viewport": {"x": 100, "y": 80, "width": 800, "height": 600}}),
    );
    assert_eq!(norm(&out), norm(&json!({"x": 100, "y": 80, "width": 800, "height": 320})));
}

#[test]
fn only_a_menu_taller_than_the_window_loses_height() {
    for height in [VIEWPORT.height, VIEWPORT.height + 100.0] {
        let placed = pointer(240.0, VIEWPORT.y + VIEWPORT.height / 2.0, height);
        assert_eq!(placed.frame.y, VIEWPORT.y);
        assert_eq!(placed.frame.height, VIEWPORT.height);
    }
}

// MARK: OverlayOptions.swift and PaneTabRowTool.swift golden cases

#[test]
fn overlay_options_take_their_kinds_defaults() {
    // OverlayOptions.swift: tooltips and drag ghosts pass clicks through; a dialog is modal.
    let tooltip = options::tooltip(Rect::new(1.0, 2.0, 3.0, 4.0));
    assert!(tooltip.passes_through_clicks && tooltip.effective_layer == Layer::Window);
    let dialog = options::dialog(true);
    assert!(
        dialog.is_modal
            && dialog.dismiss_on_escape
            && dialog.dims_content
            && !dialog.passes_through_clicks
    );
    assert_eq!(dialog.effective_layer, Layer::Modal);
    let ghost = options::resolve(&Request {
        kind: Kind::DragGhost,
        anchor: None,
        is_modal: false,
        dismiss_on_escape: false,
        dims_content: false,
        passes_through_clicks: Some(false),
        modal_region: None,
        layer: Some(Layer::Pane { clip: Rect::new(0.0, 0.0, 10.0, 10.0) }),
    });
    assert!(!ghost.passes_through_clicks);
    assert_eq!(ghost.effective_layer, Layer::Pane { clip: Rect::new(0.0, 0.0, 10.0, 10.0) });
    let out = op("overlayOptions", json!({"kind": "menu"}));
    assert_eq!(
        out,
        json!({"kind": "menu", "isModal": false, "dismissOnEscape": false, "dimsContent": false,
               "passesThroughClicks": false, "holdsEntrance": false, "keepsContentAlpha": false,
               "effectiveLayer": {"type": "window"}})
    );
}

#[test]
fn a_tab_row_tool_takes_swifts_init_defaults() {
    // PaneTabRowTool.swift: enabled true, toggled/glass false, menus empty.
    let out = op(
        "tabRowTool",
        json!({"id": "t", "symbol": "gear", "label": "Settings",
                                       "menu": [{"id": "m", "label": "M"}]}),
    );
    assert_eq!(
        out,
        json!({"id": "t", "symbol": "gear", "label": "Settings", "enabled": true, "toggled": false,
               "glass": false, "menu": [{"id": "m", "label": "M", "enabled": true, "separatorBefore": false,
               "children": []}], "contextMenu": []})
    );
    assert_eq!(call("popup.nope", &json!({})), Err(OpError::Unknown));
}
