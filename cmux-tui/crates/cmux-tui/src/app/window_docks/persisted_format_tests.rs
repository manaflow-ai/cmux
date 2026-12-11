//! The dock record crosses an update and a rollback (cmux-tui/persisted-formats/formats.toml,
//! `cmux-tui/window_docks#PROJECTION_SCHEMA_VERSION`, `downgrade = "reads"`). Every shape an
//! older build wrote must still load, and a record a newer build wrote must read with what this
//! build knows and save back with what it does not.
//!
//! Leo, 2026-11-29: "ok well we need to add better gracefulness for all our various version
//! changes like how rex laid out their designs and stuff"

use super::*;
use crate::app::window_frame::{DockEdge, DockMode, DockOrientation};
use serde_json::json;
use std::collections::BTreeSet;
use std::path::PathBuf;

static FIXTURES: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
    format!(
        "{}/../../persisted-formats/window-docks",
        std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR")
    )
});

/// `(version, revision, path)` of each fixture, oldest first.
fn fixtures() -> Vec<(u32, u32, PathBuf)> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(FIXTURES.as_str()).expect("read the window-docks fixtures") {
        let path = entry.unwrap().path();
        let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or_default().to_owned();
        let Some(rest) = stem.strip_prefix('v') else { continue };
        let (version, revision) = match rest.split_once('-') {
            Some((v, r)) => (v.parse().unwrap(), r.parse().unwrap()),
            None => (rest.parse().unwrap(), 1),
        };
        out.push((version, revision, path));
    }
    out.sort();
    out
}

fn read(path: &PathBuf) -> Value {
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

/// The key paths of a record: top-level keys, and `docks[].key` for each dock key.
fn shape(value: &Value) -> BTreeSet<String> {
    let mut out: BTreeSet<String> = value.as_object().unwrap().keys().cloned().collect();
    for dock in value["docks"].as_array().into_iter().flatten() {
        out.extend(dock.as_object().unwrap().keys().map(|key| format!("docks[].{key}")));
    }
    out
}

/// Every field set: the whole shape this build writes.
fn whole_record() -> WindowFrameRecord {
    WindowFrameRecord {
        docks: vec![WindowDock {
            mode: DockMode::Floating,
            hidden: true,
            ..WindowDock::new(DockEdge::Left, "a")
        }],
        dock_orientation: DockOrientation::RowMajor,
        stage_key: Some("s".into()),
        ..WindowFrameRecord::default()
    }
}

#[test]
fn cmux_next_persisted_window_docks_every_older_shape_loads() {
    let all = fixtures();
    assert!(!all.is_empty(), "no fixtures in {FIXTURES}", FIXTURES = FIXTURES.as_str());
    for (version, revision, path) in all {
        assert!(version <= PROJECTION_SCHEMA_VERSION, "{path:?} is newer than this build");
        let value = read(&path);
        let record: WindowFrameRecord = serde_json::from_value(value.clone())
            .unwrap_or_else(|err| panic!("v{version}-{revision} does not load: {err}"));
        assert_eq!(
            record.docks.len(),
            value["docks"].as_array().unwrap().len(),
            "v{version}-{revision} lost a dock"
        );
        assert_eq!(
            record.unread,
            UnreadFrame::default(),
            "v{version}-{revision} has a value this build cannot read"
        );
        // Saving a shape this build wrote writes it back unchanged.
        assert_eq!(
            serde_json::to_value(&record).unwrap(),
            value,
            "v{version}-{revision} does not round-trip"
        );
    }
}

#[test]
fn cmux_next_persisted_window_docks_writer_shape_has_a_fixture() {
    let (version, _, newest) = fixtures().pop().expect("a fixture");
    assert_eq!(version, PROJECTION_SCHEMA_VERSION, "add v{PROJECTION_SCHEMA_VERSION}.json");
    let written = serde_json::to_value(whole_record()).unwrap();
    assert_eq!(
        shape(&written),
        shape(&read(&newest)),
        "the record this build writes changed shape: add it as a new fixture in {FIXTURES}",
        FIXTURES = FIXTURES.as_str()
    );
}

/// What a newer build might write: an edge, a mode and an orientation this build lacks, a field
/// on a dock and a field on the record.
fn newer_record() -> Value {
    json!({
        "docks": [
            {"edge": "bottom", "workspace_key": "a", "mode": "docked", "extent_permille": 300,
             "hidden": false, "pinned_width": 12},
            {"edge": "center", "workspace_key": "b"},
            {"edge": "left", "workspace_key": "c", "mode": "pinned"}
        ],
        "dock_orientation": "grid",
        "stage_key": "s",
        "dock_theme": {"tint": "blue"}
    })
}

#[test]
fn cmux_next_persisted_window_docks_rollback_reads_a_newer_record() {
    let record: WindowFrameRecord =
        serde_json::from_value(newer_record()).expect("a newer record reads");
    assert_eq!(record.docks.len(), 1);
    assert_eq!(record.docks[0].workspace_key, "a");
    assert_eq!(record.docks[0].unread.get("pinned_width"), Some(&json!(12)));
    assert_eq!(record.dock_orientation, DockOrientation::default());
    assert_eq!(record.stage_key.as_deref(), Some("s"));
    assert_eq!(record.unread.docks.len(), 2);
    // Saving it untouched writes back every value this build does not know.
    let saved = serde_json::to_value(&record).unwrap();
    assert_eq!(saved["dock_orientation"], "grid");
    assert_eq!(saved["dock_theme"], json!({"tint": "blue"}));
    assert_eq!(saved["docks"][0]["pinned_width"], 12);
    let keys: Vec<_> =
        saved["docks"].as_array().unwrap().iter().map(|d| d["workspace_key"].clone()).collect();
    assert_eq!(keys, [json!("a"), json!("b"), json!("c")]);
}

#[test]
fn cmux_next_persisted_window_docks_an_edit_here_keeps_the_newer_values() {
    let mut record: WindowFrameRecord = serde_json::from_value(newer_record()).unwrap();
    record.toggle_floating("a");
    let saved = serde_json::to_value(&record).unwrap();
    assert_eq!(saved["docks"].as_array().unwrap().len(), 3);
    assert_eq!(saved["dock_theme"], json!({"tint": "blue"}));
    assert_eq!(saved["dock_orientation"], "grid");
    // Choosing an orientation here replaces the one this build could not read.
    record.toggle_orientation();
    let saved = serde_json::to_value(&record).unwrap();
    assert_ne!(saved["dock_orientation"], "grid");
}

#[test]
fn cmux_next_persisted_window_docks_docking_here_replaces_the_unread_dock_of_that_workspace() {
    let mut record: WindowFrameRecord = serde_json::from_value(newer_record()).unwrap();
    record.dock("b", DockEdge::Right);
    let saved = serde_json::to_value(&record).unwrap();
    let b: Vec<_> =
        saved["docks"].as_array().unwrap().iter().filter(|d| d["workspace_key"] == "b").collect();
    assert_eq!(b.len(), 1);
    assert_eq!(b[0]["edge"], "right");
}

#[test]
fn cmux_next_persisted_window_docks_a_closed_workspace_drops_its_unread_dock() {
    let mut record: WindowFrameRecord = serde_json::from_value(newer_record()).unwrap();
    record.retain_live(|key| key != "c");
    let saved = serde_json::to_value(&record).unwrap();
    let keys: Vec<_> =
        saved["docks"].as_array().unwrap().iter().map(|d| d["workspace_key"].clone()).collect();
    assert_eq!(keys, [json!("a"), json!("b")]);
}
