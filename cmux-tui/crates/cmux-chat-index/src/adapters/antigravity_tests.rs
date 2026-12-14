use super::*;

const SCHEMA: &str = "CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, \
    title text NOT NULL DEFAULT '', preview text NOT NULL DEFAULT '', \
    step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, \
    workspace_uris text NOT NULL, nesting_depth integer NOT NULL DEFAULT 0, raw_summary blob)";

fn store(rows: &[(&str, &str, &str, i64, &str, &str, i64)]) -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    let conn = Connection::open(root.path().join(DB)).unwrap();
    conn.execute(SCHEMA, []).unwrap();
    for row in rows {
        conn.execute(
            "INSERT INTO conversation_summaries (conversation_id, title, preview, step_count, \
             last_modified_time, workspace_uris, nesting_depth) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            *row,
        )
        .unwrap();
    }
    root
}

fn entries(root: &Path) -> Vec<ChatEntry> {
    let mut before: Vec<_> = std::fs::read_dir(root).unwrap().map(|e| e.unwrap().path()).collect();
    before.sort();
    let entries = read_store(root).unwrap();
    let mut after: Vec<_> = std::fs::read_dir(root).unwrap().map(|e| e.unwrap().path()).collect();
    after.sort();
    assert_eq!(before, after, "the read made or removed a file in the app's folder");
    entries
}

#[test]
fn a_conversation_is_listed_with_its_title_folder_and_time() {
    let root = store(&[
        (
            "c-old",
            "",
            "Why is the cache cold?\nmore",
            3,
            "2026-10-01 10:00:00.500000+00:00",
            r#"["vscode-remote://x/y","file:///Users/sam/My%20Project"]"#,
            0,
        ),
        ("c-new", "Fix the build", "p", 7, "2026-10-02 10:00:00.000000+00:00", "[]", 0),
        ("c-sub", "A sub-agent", "p", 1, "2026-10-03 10:00:00.000000+00:00", "[]", 1),
    ]);
    let entries = entries(root.path());
    let ids: Vec<&str> = entries.iter().map(|e| e.session_id.as_str()).collect();
    assert_eq!(ids, ["c-new", "c-old"], "newest first, the sub-agent's left to its parent");
    let new = &entries[0];
    assert_eq!(new.harness, AdapterKind::Antigravity);
    assert_eq!(new.title.as_deref(), Some("Fix the build"));
    assert_eq!(new.title_source, Some(TitleSource::Ai));
    assert_eq!(new.message_count, Some(7));
    assert_eq!(new.cwd, None);
    assert_eq!(new.resume, Resume::ReadOnly);
    let old = &entries[1];
    assert_eq!(old.title.as_deref(), Some("Why is the cache cold?"));
    assert_eq!(old.title_source, Some(TitleSource::Prompt));
    assert_eq!(old.cwd.as_deref(), Some("/Users/sam/My Project"));
    assert_eq!(old.updated_ms, parse_rfc3339_ms("2026-10-01T10:00:00.500Z").unwrap());
}

#[test]
fn only_the_newest_conversations_are_listed() {
    let root = tempfile::tempdir().unwrap();
    let conn = Connection::open(root.path().join(DB)).unwrap();
    conn.execute(SCHEMA, []).unwrap();
    for n in 0..RECENT + 20 {
        conn.execute(
            "INSERT INTO conversation_summaries (conversation_id, last_modified_time, \
             workspace_uris) VALUES (?1, ?2, '[]')",
            (format!("c{n:04}"), format!("2026-10-01 10:{:02}:{:02}+00:00", n / 60, n % 60)),
        )
        .unwrap();
    }
    drop(conn);
    let entries = entries(root.path());
    assert_eq!(entries.len(), RECENT);
    assert_eq!(entries[0].session_id, format!("c{:04}", RECENT + 19));
}

#[test]
fn no_database_or_another_schema_lists_nothing() {
    let root = tempfile::tempdir().unwrap();
    assert!(read_store(root.path()).unwrap().is_empty());
    let conn = Connection::open(root.path().join(DB)).unwrap();
    conn.execute("CREATE TABLE conversation_summaries (something text)", []).unwrap();
    drop(conn);
    assert!(read_store(root.path()).unwrap().is_empty());
}

#[test]
fn only_the_summary_database_is_a_store_file() {
    assert_eq!(classify(&[DB]), PathRole::Store);
    assert_eq!(classify(&["conversation_summaries.db-wal"]), PathRole::Store);
    assert_eq!(classify(&["conversations", "c1.db"]), PathRole::Ignore);
    assert_eq!(classify(&["antigravity_state.pbtxt"]), PathRole::Ignore);
}

#[test]
fn recent_cutoff_uses_instants_and_stable_ids() {
    let root = store(&[
        ("newest", "", "", 0, "2026-10-01 09:00:00-02:00", "[]", 0),
        ("older", "", "", 0, "2026-10-01 12:00:00+02:00", "[]", 0),
        ("fraction", "", "", 0, "2026-10-01 10:00:00.5Z", "[]", 0),
    ]);
    let conn = Connection::open(root.path().join(DB)).unwrap();
    for n in (0..RECENT).rev() {
        conn.execute(
            "INSERT INTO conversation_summaries (conversation_id, last_modified_time, workspace_uris)
             VALUES (?1, ?2, '[]')",
            (format!("tie-{n:04}"), "2026-10-01 10:00:00.500000+00:00"),
        )
        .unwrap();
    }
    drop(conn);
    let result = entries(root.path());
    assert_eq!(result.len(), RECENT);
    assert_eq!(result[0].session_id, "newest");
    assert_eq!(result[1].session_id, "fraction");
    assert_eq!(result.last().unwrap().session_id, format!("tie-{:04}", RECENT - 3));
    assert!(!result.iter().any(|entry| entry.session_id == "older"));
    assert_eq!(result, entries(root.path()));
}

#[test]
fn index_follows_wal_updates_and_keeps_rows_on_read_failure() {
    use crate::{ChatIndex, ChatRoot, RootSource};
    let root = store(&[("c1", "first", "", 1, "2026-10-01 10:00:00Z", "[]", 0)]);
    let db = root.path().join(DB);
    let conn = Connection::open(&db).unwrap();
    conn.execute_batch("PRAGMA journal_mode=WAL;").unwrap();
    let chat_root = ChatRoot {
        harness: AdapterKind::Antigravity,
        path: root.path().to_path_buf(),
        real_path: root.path().canonicalize().unwrap(),
        source: RootSource::Default,
        aliases: Vec::new(),
        accounts: Vec::new(),
    };
    let mut index = ChatIndex::new(vec![chat_root]);
    index.rescan_all();
    assert_eq!(index.chats().len(), 1);
    assert_eq!(index.chats()[0].entry.resume, Resume::ReadOnly);
    let wal = root.path().join("conversation_summaries.db-wal");
    // Repeated updates exercise the path used while the desktop app keeps its DB open.
    for round in 0..32 {
        let title = format!("update {round}");
        conn.execute("UPDATE conversation_summaries SET title = ?1", [&title]).unwrap();
        index.paths_changed(std::slice::from_ref(&wal));
        assert_eq!(index.chats()[0].entry.title.as_deref(), Some(title.as_str()));
    }
    conn.execute("UPDATE conversation_summaries SET step_count = 'invalid'", []).unwrap();
    index.paths_changed(std::slice::from_ref(&wal));
    assert_eq!(index.chats()[0].entry.title.as_deref(), Some("update 31"));
    conn.execute("DELETE FROM conversation_summaries", []).unwrap();
    index.paths_changed(std::slice::from_ref(&wal));
    assert!(index.chats().is_empty());
    conn.execute(
        "INSERT INTO conversation_summaries (conversation_id, title, step_count, last_modified_time, workspace_uris)
         VALUES ('replacement', 'Replacement chat', 1, '2026-10-01 11:00:00Z', '[]')",
        [],
    )
    .unwrap();
    let replacement = read_store(root.path()).unwrap();
    assert_eq!(replacement.len(), 1);
    assert_eq!(replacement[0].session_id, "replacement");
    assert!(crate::scan::is_person_chat(&replacement[0]));
    index.paths_changed(std::slice::from_ref(&wal));
    assert_eq!(index.chats().len(), 1);
    drop(conn);
    std::fs::remove_file(&db).unwrap();
    index.paths_changed(&[db]);
    assert!(index.chats().is_empty());
}

#[test]
fn file_uri_decoder_handles_escape_boundaries_and_rejects_nonlocal_paths() {
    for (uri, expected) in [
        ("", None),
        ("file://", None),
        ("https:///tmp", None),
        ("file://host/tmp", None),
        ("file:///", Some("/")),
        ("file:///My%20Project", Some("/My Project")),
        ("file:///tmp/%", Some("/tmp/%")),
        ("file:///tmp/%A", Some("/tmp/%A")),
        ("file:///tmp/%GG", Some("/tmp/%GG")),
        ("file:///tmp/%F0%9F%92%A1", Some("/tmp/💡")),
        ("file:///tmp/%FF", None),
    ] {
        assert_eq!(file_uri_path(uri).as_deref(), expected, "{uri}");
    }
}

#[test]
fn recent_cutoff_uses_parsed_millisecond_ties() {
    let first = "2026-10-01 10:00:00.123100Z";
    let second = "2026-10-01 10:00:00.123900Z";
    assert_eq!(parse_rfc3339_ms(first), parse_rfc3339_ms(second));
    let root = store(&[
        ("a-first", "First", "", 1, first, "[]", 0),
        ("z-second", "Second", "", 1, second, "[]", 0),
    ]);
    let result = entries(root.path());
    let ids: Vec<_> = result.iter().map(|entry| entry.session_id.as_str()).collect();
    assert_eq!(ids, ["a-first", "z-second"]);
}

#[test]
fn malformed_old_summary_does_not_block_listing_or_wal_refresh() {
    use crate::{ChatIndex, ChatRoot, RootSource};

    let root = store(&[("old", "Old", "", 1, "2026-09-01 10:00:00Z", "[]", 0)]);
    let conn = Connection::open(root.path().join(DB)).unwrap();
    conn.execute_batch("PRAGMA journal_mode=WAL;").unwrap();
    conn.execute(
        "UPDATE conversation_summaries SET step_count = 'invalid' WHERE conversation_id = 'old'",
        [],
    )
    .unwrap();
    for n in 0..RECENT {
        conn.execute(
            "INSERT INTO conversation_summaries (conversation_id, title, step_count, last_modified_time, workspace_uris)
             VALUES (?1, 'Recent chat', 1, '2026-10-01 10:00:00Z', '[]')",
            [format!("recent-{n:04}")],
        ).unwrap();
    }
    let initial = read_store(root.path()).unwrap();
    assert_eq!(initial.len(), RECENT);
    assert!(initial.iter().all(|entry| entry.session_id != "old"));
    let mut index = ChatIndex::new(vec![ChatRoot {
        harness: AdapterKind::Antigravity,
        path: root.path().to_path_buf(),
        real_path: root.path().canonicalize().unwrap(),
        source: RootSource::Default,
        aliases: Vec::new(),
        accounts: Vec::new(),
    }]);
    index.rescan_all();
    assert_eq!(index.chats().len(), RECENT);
    let wal = root.path().join("conversation_summaries.db-wal");
    conn.execute("UPDATE conversation_summaries SET title = 'Updated recent chat' WHERE conversation_id = 'recent-0000'", []).unwrap();
    index.paths_changed(std::slice::from_ref(&wal));
    let refreshed_title = index
        .chats()
        .iter()
        .find(|chat| chat.entry.session_id == "recent-0000")
        .and_then(|chat| chat.entry.title.as_deref());
    assert_eq!(refreshed_title, Some("Updated recent chat"));
    let before: Vec<_> = index.chats().into_iter().cloned().collect();
    conn.execute("UPDATE conversation_summaries SET last_modified_time = '2026-11-01 10:00:00Z' WHERE conversation_id = 'old'", []).unwrap();
    assert!(read_store(root.path()).is_err(), "a selected malformed row must still fail the scan");
    index.paths_changed(&[wal]);
    let after: Vec<_> = index.chats().into_iter().cloned().collect();
    assert_eq!(after, before);
}
