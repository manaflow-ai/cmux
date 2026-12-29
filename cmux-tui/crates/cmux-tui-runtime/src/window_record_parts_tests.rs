use std::path::PathBuf;

use rusqlite::{Connection, params};
use serde_json::{Value, json};

use super::{
    PARTS_FIELD, PARTS_FORMAT_VERSION, create_window_record_parts_schema, readable_record,
    write_whole_copies,
};

const FIXTURES: &str = "persisted-formats/window-record-parts";

fn fixtures() -> Vec<(u32, u32, PathBuf)> {
    let folder = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..").join(FIXTURES);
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

fn open_db() -> Connection {
    let mut connection = Connection::open_in_memory().expect("open in-memory sqlite");
    let transaction = connection.transaction().expect("begin schema transaction");
    transaction
        .execute_batch(
            "CREATE TABLE window_records (
               install_id TEXT NOT NULL,
               window_id TEXT NOT NULL,
               owner TEXT NOT NULL,
               revision INTEGER NOT NULL CHECK(revision >= 1),
               record_json TEXT NOT NULL,
               updated_at_ms INTEGER NOT NULL CHECK(updated_at_ms >= 0),
               PRIMARY KEY(install_id, window_id)
             );",
        )
        .expect("create window_records");
    create_window_record_parts_schema(&transaction).expect("create window_record_parts");
    transaction.commit().expect("commit schema");
    connection
}

fn load_fixture(connection: &Connection, fixture: &Value) {
    let install_id = fixture["install_id"].as_str().expect("install_id");
    let window_id = fixture["window_id"].as_str().expect("window_id");
    connection
        .execute(
            "INSERT INTO window_records(
               install_id, window_id, owner, revision, record_json, updated_at_ms
             ) VALUES(?1, ?2, ?1, ?3, ?4, 0)",
            params![
                install_id,
                window_id,
                fixture["revision"].as_i64().expect("revision"),
                serde_json::to_string(&fixture["record_json"]).expect("serialize head"),
            ],
        )
        .expect("insert window_records");
    for row in fixture["parts"].as_array().into_iter().flatten() {
        connection
            .execute(
                "INSERT INTO window_record_parts(install_id, window_id, part, key, value, rank)
                 VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
                params![
                    install_id,
                    window_id,
                    row["part"].as_str().expect("part"),
                    row["key"].as_str().expect("key"),
                    row["value"].as_str().expect("value"),
                    row["rank"].as_i64().expect("rank"),
                ],
            )
            .expect("insert window_record_parts");
    }
}

#[test]
fn cmux_next_persisted_window_record_parts_fixtures_load_and_rollback() {
    let all = fixtures();
    assert!(!all.is_empty(), "no fixtures in {FIXTURES}");
    for (version, revision, path) in all {
        assert!(version <= PARTS_FORMAT_VERSION, "{path:?} is newer than this build");
        let fixture: Value =
            serde_json::from_str(&std::fs::read_to_string(&path).expect("read fixture"))
                .expect("parse fixture");
        let connection = open_db();
        load_fixture(&connection, &fixture);
        let install_id = fixture["install_id"].as_str().expect("install_id");
        let window_id = fixture["window_id"].as_str().expect("window_id");
        let read = readable_record(&connection, install_id, window_id, &fixture["record_json"])
            .expect("readable_record");
        assert_eq!(read, fixture["reads_as"], "v{version}-{revision} does not read as expected");

        write_whole_copies(&connection).expect("write_whole_copies");
        let stored_head: String = connection
            .query_row("SELECT record_json FROM window_records", [], |row| row.get(0))
            .expect("select head");
        let stored_value: Value = serde_json::from_str(&stored_head).expect("parse stored head");
        let mut expected_head = fixture["reads_as"].clone();
        expected_head[PARTS_FIELD] = json!(PARTS_FORMAT_VERSION);
        assert_eq!(stored_value, expected_head);
    }
}
