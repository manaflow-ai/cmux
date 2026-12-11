//! The stored form of a window record in parts crosses an update
//! (`cmux-tui/persisted-formats/formats.toml`, `window-record-parts`).
//!
//! A fixture is what a build left in a registry: the head row's
//! `record_json`, its rows of `window_record_parts`, and the record a
//! reader gets from them (`reads_as`). Every fixture loads through the real
//! reader, and the newest has the shape this build writes.

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::Arc;

use serde_json::{Value, json};

use super::tests::{Session, read, send};
use super::window_record_parts::PARTS_FORMAT_VERSION;
use crate::mux::*;

const FIXTURES: &str = "persisted-formats/window-record-parts";

/// Every fixture, oldest first: `(version, revision, path)` of `v<N>.json`
/// and `v<N>-<revision>.json`.
fn fixtures() -> Vec<(u32, u32, PathBuf)> {
    let folder =
        PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"))
            .join("../..")
            .join(FIXTURES);
    let mut all = std::fs::read_dir(&folder)
        .unwrap_or_else(|error| panic!("{folder:?}: {error}"))
        .filter_map(|entry| {
            let path = entry.ok()?.path();
            let name = path.file_stem()?.to_str()?.strip_prefix('v')?.to_string();
            let (version, revision) = name.split_once('-').unwrap_or((&name, "1"));
            Some((version.parse().ok()?, revision.parse().ok()?, path))
        })
        .collect::<Vec<_>>();
    all.sort();
    all
}

fn fixture(path: &PathBuf) -> Value {
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

/// Put a fixture's rows in the registry, as the build that wrote them left them.
fn store(mux: &Arc<Mux>, fixture: &Value) {
    let fixture = fixture.clone();
    mux.read_registry_state(move |connection| {
        connection.execute(
            "INSERT INTO window_records(
               install_id, window_id, owner, revision, record_json, updated_at_ms
             ) VALUES(?1, ?2, ?1, ?3, ?4, 0)",
            (
                fixture["install_id"].as_str(),
                fixture["window_id"].as_str(),
                fixture["revision"].as_i64(),
                serde_json::to_string(&fixture["record_json"])?,
            ),
        )?;
        for row in fixture["parts"].as_array().into_iter().flatten() {
            connection.execute(
                "INSERT INTO window_record_parts(install_id, window_id, part, key, value, rank)
                 VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
                (
                    fixture["install_id"].as_str(),
                    fixture["window_id"].as_str(),
                    row["part"].as_str(),
                    row["key"].as_str(),
                    row["value"].as_str(),
                    row["rank"].as_i64(),
                ),
            )?;
        }
        Ok(())
    })
    .unwrap();
}

/// What a build leaves for one record: its head and its rows.
fn stored(mux: &Arc<Mux>) -> Value {
    mux.read_registry_state(|connection| {
        let record_json: String =
            connection.query_row("SELECT record_json FROM window_records", [], |row| row.get(0))?;
        let mut statement = connection.prepare(
            "SELECT part, key, value, rank FROM window_record_parts ORDER BY part, rank, key",
        )?;
        let parts = statement
            .query_map([], |row| {
                Ok(json!({
                    "part": row.get::<_, String>(0)?,
                    "key": row.get::<_, String>(1)?,
                    "value": row.get::<_, String>(2)?,
                    "rank": row.get::<_, i64>(3)?,
                }))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(json!({"record_json": serde_json::from_str::<Value>(&record_json)?, "parts": parts}))
    })
    .unwrap()
}

/// The shape of a stored record: its head's fields with their JSON types,
/// its parts, and the columns of a row with theirs.
fn shape(stored: &Value) -> BTreeSet<String> {
    let kind = |value: &Value| match value {
        Value::Null => "null",
        Value::Bool(_) => "bool",
        Value::Number(_) => "number",
        Value::String(_) => "string",
        Value::Array(_) => "array",
        Value::Object(_) => "object",
    };
    let mut shape = BTreeSet::new();
    for (field, value) in stored["record_json"].as_object().into_iter().flatten() {
        shape.insert(format!("head.{field}: {}", kind(value)));
    }
    for row in stored["parts"].as_array().into_iter().flatten() {
        let part = row["part"].as_str().unwrap_or_default();
        let has_value = row["value"].as_str().is_some_and(|value| !value.is_empty());
        shape.insert(format!("part.{part}: value {has_value}"));
        for (column, value) in row.as_object().into_iter().flatten() {
            shape.insert(format!("row.{column}: {}", kind(value)));
        }
    }
    shape
}

#[test]
fn cmux_next_persisted_window_record_parts_every_older_shape_loads() {
    let all = fixtures();
    assert!(!all.is_empty(), "no fixtures in {FIXTURES}");
    for (version, revision, path) in all {
        assert!(version <= PARTS_FORMAT_VERSION, "{path:?} is newer than this build");
        let fixture = fixture(&path);
        let session = Session::new("window-record-parts-format");
        let mux = session.open();
        store(&mux, &fixture);
        let listed = read(&mux, "window_record.list", json!({}));
        assert_eq!(
            listed[0]["record"], fixture["reads_as"],
            "v{version}-{revision} does not read as it did"
        );
        assert_eq!(listed[0]["revision"], fixture["revision"].to_string());
        // A patch of it changes what it names and keeps the rest.
        send(
            &mux,
            "window_record.put",
            json!({"install_id": fixture["install_id"], "window_id": fixture["window_id"],
                   "patch": {"set": {"order": 9}}}),
            Some("patch"),
        )
        .unwrap();
        let mut expected = fixture["reads_as"].clone();
        expected["order"] = json!(9);
        assert_eq!(read(&mux, "window_record.list", json!({}))[0]["record"], expected);
    }
}

#[test]
fn cmux_next_persisted_window_record_parts_writer_shape_has_a_fixture() {
    let (version, _, newest) = fixtures().pop().expect("a fixture");
    assert_eq!(version, PARTS_FORMAT_VERSION, "add v{PARTS_FORMAT_VERSION}.json");
    let fixture = fixture(&newest);
    let session = Session::new("window-record-parts-writer");
    let mux = session.open();
    // The same record, written by this build.
    let head = fixture["reads_as"]
        .as_object()
        .unwrap()
        .iter()
        .filter(|(field, _)| {
            !["parts", "workspace_keys", "selected_tabs"].contains(&field.as_str())
        })
        .map(|(field, value)| (field.clone(), value.clone()))
        .collect::<serde_json::Map<_, _>>();
    let inserts = fixture["reads_as"]["workspace_keys"]
        .as_array()
        .unwrap()
        .iter()
        .map(|key| json!({"key": key, "before": null}))
        .collect::<Vec<_>>();
    send(
        &mux,
        "window_record.put",
        json!({"install_id": fixture["install_id"], "window_id": fixture["window_id"],
               "patch": {"set": head, "workspace_keys": {"insert": inserts},
                         "selected_tabs": {"set": fixture["reads_as"]["selected_tabs"]}}}),
        Some("write"),
    )
    .unwrap();
    assert_eq!(read(&mux, "window_record.list", json!({}))[0]["record"], fixture["reads_as"]);
    assert_eq!(
        shape(&stored(&mux)),
        shape(&fixture),
        "the record this build stores changed shape: add it as a new fixture in {FIXTURES}"
    );
}

/// What an older daemon does with a record in parts after a rollback: it
/// reads the head row as a whole record. A field it does not know (`parts`)
/// is kept, and the lists are there when this daemon stopped in order and
/// the record fits 1 MiB (`write_whole_copies`).
#[test]
fn cmux_next_persisted_window_record_parts_rollback_reads_the_head() {
    let (_, _, newest) = fixtures().pop().expect("a fixture");
    let fixture = fixture(&newest);
    let session = Session::new("window-record-parts-rollback");
    let mux = session.open();
    store(&mux, &fixture);
    mux.shutdown();
    drop(mux);
    let mux = session.open();
    // The head row alone is the whole record, as a build before parts
    // stored it, with the marker that build keeps and does not read.
    let mut expected = fixture["reads_as"].clone();
    expected["parts"] = json!(PARTS_FORMAT_VERSION);
    assert_eq!(stored(&mux)["record_json"], expected);
}
