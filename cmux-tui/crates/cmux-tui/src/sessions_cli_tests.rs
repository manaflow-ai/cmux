use super::*;

#[test]
fn backfill_opencode_db_reads_active_root_sessions_and_skips_archived_or_child() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("opencode.db");
    let conn = rusqlite::Connection::open(&db_path).unwrap();
    conn.execute_batch(
        "CREATE TABLE session (
            id TEXT PRIMARY KEY,
            parent_id TEXT,
            directory TEXT NOT NULL,
            time_created INTEGER NOT NULL,
            time_updated INTEGER NOT NULL,
            time_archived INTEGER
        );
        INSERT INTO session VALUES
            ('ses_root_active', NULL, '/tmp/morph-local', 1796884388371, 1797057267956, NULL),
            ('ses_child_subagent', 'ses_root_active', '/tmp/morph-local', 1796884390000, 1796884395000, NULL),
            ('ses_archived', NULL, '/tmp/old', 1796000000000, 1796000001000, 1796000002000),
            ('ses_empty_dir', NULL, '  ', 1796979243712, 1797057011404, NULL);",
    )
    .unwrap();
    drop(conn);

    let mut found = Vec::new();
    backfill_opencode_db(&db_path, &mut found);
    found.sort_by(|a, b| a.1.cmp(&b.1));

    assert_eq!(
        found,
        vec![
            (
                "opencode",
                "ses_empty_dir".to_string(),
                None,
                Some(1796979243712),
                Some(1797057011404),
            ),
            (
                "opencode",
                "ses_root_active".to_string(),
                Some("/tmp/morph-local".to_string()),
                Some(1796884388371),
                Some(1797057267956),
            ),
        ]
    );
}

#[test]
fn backfill_opencode_db_missing_or_corrupt_file_is_ignored() {
    let dir = tempfile::tempdir().unwrap();
    let mut found = Vec::new();

    backfill_opencode_db(&dir.path().join("missing.db"), &mut found);
    assert!(found.is_empty());

    let corrupt = dir.path().join("corrupt.db");
    std::fs::write(&corrupt, b"not a sqlite database").unwrap();
    backfill_opencode_db(&corrupt, &mut found);
    assert!(found.is_empty());
}
