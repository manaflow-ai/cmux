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
