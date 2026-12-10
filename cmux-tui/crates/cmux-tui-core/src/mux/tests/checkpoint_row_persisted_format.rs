//! A boundary row of `journal_checkpoints` crosses an update
//! (cmux-tui/persisted-formats/formats.toml, `journal-checkpoint-boundary-row`). The registry
//! file outlives the daemon that wrote it: the next build starts on the same file, so every
//! row an older build wrote must still be listed, loaded and previewed, and a change to the
//! row this build writes ships with a fixture of it.
//!
//! A fixture is one stored row, column by column, with `sha256` in hex.

use std::collections::BTreeSet;
use std::path::PathBuf;

use serde_json::Value;

use super::*;
use crate::journal_checkpoint::JOURNAL_BOUNDARY_VERSION;

static FIXTURES: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
    format!(
        "{}/../../persisted-formats/journal-checkpoint-boundary-row",
        std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR")
    )
});

/// `(version, revision, path)` of each fixture, oldest first: `v2.json` is `(2, 1)`,
/// `v2-2.json` is `(2, 2)`.
fn fixtures() -> Vec<(u32, u32, PathBuf)> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(FIXTURES.as_str()).expect("read the boundary row fixtures") {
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

/// One row of `journal_checkpoints`, as stored.
#[derive(Debug, PartialEq)]
struct Row {
    checkpoint_id: String,
    source_sequence: i64,
    reducer_version: i64,
    state_json: String,
    content_refs_json: String,
    sha256: Vec<u8>,
    created_at_ms: i64,
}

fn hex_bytes(text: &str) -> Vec<u8> {
    text.as_bytes()
        .chunks(2)
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
        .collect()
}

fn hex_text(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn fixture(path: &Path) -> (Value, Row) {
    let value: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let text = |column: &str| {
        value[column]
            .as_str()
            .unwrap_or_else(|| panic!("{}: {column} is not text", path.display()))
            .to_owned()
    };
    let number = |column: &str| {
        value[column]
            .as_i64()
            .unwrap_or_else(|| panic!("{}: {column} is not a number", path.display()))
    };
    let row = Row {
        checkpoint_id: text("checkpoint_id"),
        source_sequence: number("source_sequence"),
        reducer_version: number("reducer_version"),
        state_json: text("state_json"),
        content_refs_json: text("content_refs_json"),
        sha256: hex_bytes(&text("sha256")),
        created_at_ms: number("created_at_ms"),
    };
    (value, row)
}

fn temp_root(label: &str) -> PathBuf {
    std::env::temp_dir().join(format!(
        "cmux-checkpoint-row-format-{label}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ))
}

/// The row goes into the table as an older build left it: no writer of this build runs.
fn insert(mux: &Mux, row: &Row) {
    mux.registry_connection
        .get()
        .execute(
            "INSERT INTO journal_checkpoints(
               checkpoint_id, source_sequence, reducer_version, state_json,
               content_refs_json, sha256, created_at_ms
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            rusqlite::params![
                row.checkpoint_id,
                row.source_sequence,
                row.reducer_version,
                row.state_json,
                row.content_refs_json,
                row.sha256,
                row.created_at_ms,
            ],
        )
        .unwrap();
}

fn stored(mux: &Mux, checkpoint_id: &str) -> Row {
    mux.registry_connection
        .get()
        .query_row(
            "SELECT checkpoint_id, source_sequence, reducer_version, state_json,
                    content_refs_json, sha256, created_at_ms
             FROM journal_checkpoints WHERE checkpoint_id = ?1",
            [checkpoint_id],
            |row| {
                Ok(Row {
                    checkpoint_id: row.get(0)?,
                    source_sequence: row.get(1)?,
                    reducer_version: row.get(2)?,
                    state_json: row.get(3)?,
                    content_refs_json: row.get(4)?,
                    sha256: row.get(5)?,
                    created_at_ms: row.get(6)?,
                })
            },
        )
        .unwrap()
}

/// The columns of the table in this build's registry.
fn columns(mux: &Mux) -> BTreeSet<String> {
    let db = mux.registry_connection.get();
    let statement = db.prepare("SELECT * FROM journal_checkpoints LIMIT 0").unwrap();
    statement.column_names().into_iter().map(str::to_owned).collect()
}

fn keys(value: &Value) -> BTreeSet<String> {
    value.as_object().expect("a fixture is a JSON object").keys().cloned().collect()
}

#[test]
fn cmux_next_persisted_journal_checkpoint_boundary_row_every_older_shape_loads() {
    let all = fixtures();
    assert!(
        all.iter().any(|(version, _, _)| *version == JOURNAL_BOUNDARY_VERSION),
        "no fixture of boundary row version {JOURNAL_BOUNDARY_VERSION} in {FIXTURES}: a version \
         raise ships with a fixture of the new row (and keeps the old ones)",
        FIXTURES = FIXTURES.as_str()
    );
    for (version, revision, path) in all {
        let (_, row) = fixture(&path);
        assert_eq!(
            row.reducer_version,
            i64::from(version),
            "{}: the file name gives the row's version",
            path.display()
        );
        let sequence = u64::try_from(row.source_sequence).unwrap();
        let root = temp_root(&format!("v{version}-{revision}"));
        let session_name = "checkpoint-row-format";

        // A registry file an older build left: its journal reached the row's sequence, the row
        // was stored, the session went on, the daemon stopped.
        let mux = open_persistent_test_mux(session_name, &root);
        mux.stop_journal_maintenance();
        while mux.session_journal_head().unwrap() < sequence {
            mux.create_empty_workspace(None, None, None).unwrap();
        }
        insert(&mux, &row);
        mux.create_empty_workspace(Some("after the row".into()), None, None).unwrap();
        stop_test_daemon(mux);

        // This build starts on it.
        let mux = open_persistent_test_mux(session_name, &root);
        mux.stop_journal_maintenance();
        assert_eq!(stored(&mux, &row.checkpoint_id), row, "{}: the row as stored", path.display());

        // The list.
        let listed = mux.journal_checkpoints().unwrap();
        let summary = listed
            .iter()
            .find(|summary| summary.checkpoint_id == row.checkpoint_id)
            .unwrap_or_else(|| panic!("{}: the row is not listed", path.display()));
        assert_eq!(summary.source_sequence, sequence);
        assert_eq!(summary.reducer_version, version);
        assert_eq!(summary.sha256, hex_text(&row.sha256));

        // The reader of one row, which checks the digest against the state and the id against
        // the digest.
        let loaded = mux
            .workspace_registry
            .lock()
            .unwrap()
            .journal_checkpoint(&row.checkpoint_id)
            .unwrap_or_else(|error| panic!("{}: {error:#}", path.display()))
            .unwrap_or_else(|| panic!("{}: the row is not found by its id", path.display()));
        assert_eq!(loaded.source_sequence, sequence);
        assert_eq!(loaded.reducer_version, version);
        assert_eq!(
            crate::workspace_registry::canonical_json(&loaded.state).unwrap(),
            row.state_json
        );
        assert_eq!(
            crate::workspace_registry::canonical_json(
                &serde_json::to_value(&loaded.content_refs).unwrap()
            )
            .unwrap(),
            row.content_refs_json
        );

        // The restore preview from it, to the head of the session as it is.
        let preview = mux
            .journal_restore_preview(&row.checkpoint_id)
            .unwrap_or_else(|error| panic!("{}: {error:#}", path.display()));
        assert_eq!(preview["checkpoint_id"], row.checkpoint_id.as_str());
        assert_eq!(preview["reducer_version"], version);
        assert_eq!(preview["checkpoint_source_sequence"], sequence.to_string());
        assert_eq!(preview["head_sequence"], mux.session_journal_head().unwrap().to_string());

        stop_test_daemon(mux);
        std::fs::remove_dir_all(root).unwrap();
    }
}

#[test]
fn cmux_next_persisted_journal_checkpoint_boundary_row_writer_shape_has_a_fixture() {
    let (version, _, path) = fixtures()
        .into_iter()
        .next_back()
        .unwrap_or_else(|| panic!("no fixture in {FIXTURES}", FIXTURES = FIXTURES.as_str()));
    assert_eq!(
        version,
        JOURNAL_BOUNDARY_VERSION,
        "the newest fixture in {FIXTURES} is not of the version this build writes",
        FIXTURES = FIXTURES.as_str()
    );
    let (value, newest) = fixture(&path);

    let root = temp_root("writer");
    let mux = open_persistent_test_mux("checkpoint-row-writer", &root);
    mux.stop_journal_maintenance();
    mux.create_empty_workspace(None, None, None).unwrap();
    let written =
        mux.create_journal_boundary("journal-maintenance", "persisted_format").unwrap().checkpoint;
    let row = stored(&mux, &written.checkpoint_id);

    assert_eq!(
        columns(&mux),
        keys(&value),
        "the columns of journal_checkpoints are not the newest fixture's ({}): a changed table \
         ships with a fixture of its new row",
        path.display()
    );
    assert_eq!(row.reducer_version, newest.reducer_version);
    assert_eq!(
        row.state_json,
        newest.state_json,
        "the state a boundary row stores is not the newest fixture's ({}): a changed state \
         ships with a fixture of it",
        path.display()
    );
    assert_eq!(
        row.content_refs_json,
        newest.content_refs_json,
        "the content refs a boundary row stores are not the newest fixture's ({})",
        path.display()
    );
    assert_eq!(row.checkpoint_id, format!("checkpoint_{}", hex_text(&row.sha256)));
    assert_eq!(newest.checkpoint_id, format!("checkpoint_{}", hex_text(&newest.sha256)));

    stop_test_daemon(mux);
    std::fs::remove_dir_all(root).unwrap();
}
