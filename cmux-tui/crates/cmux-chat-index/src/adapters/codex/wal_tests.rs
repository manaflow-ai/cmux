use super::*;
use rusqlite::Connection;

fn db(dir: &Path) -> (PathBuf, Connection) {
    let path = dir.join("state.sqlite");
    let conn = Connection::open(&path).unwrap();
    let _: String = conn.query_row("pragma journal_mode=wal", [], |row| row.get(0)).unwrap();
    conn.execute_batch(
        "pragma wal_autocheckpoint = 0; create table t (id text primary key, v text);",
    )
    .unwrap();
    let tx = conn.unchecked_transaction().unwrap();
    for i in 0..400 {
        conn.execute("insert into t values (?1, ?2)", (format!("id-{i:04}"), "x".repeat(i % 50)))
            .unwrap();
    }
    tx.commit().unwrap();
    (path, conn)
}

fn rowid(conn: &Connection, id: &str) -> i64 {
    conn.query_row("select rowid from t where id = ?1", [id], |row| row.get(0)).unwrap()
}

#[test]
fn varints_read_as_sqlite_writes_them() {
    assert_eq!(varint(&[0x05]), Some((5, 1)));
    assert_eq!(varint(&[0x81, 0x00]), Some((128, 2)));
    assert_eq!(varint(&[0xff; 9]), Some((u64::MAX, 9)));
    assert_eq!(varint(&[0x81]), None);
}

#[test]
fn an_update_a_insert_and_a_rename_show_as_their_rowids() {
    let dir = tempfile::tempdir().unwrap();
    let (path, conn) = db(dir.path());
    let (_, mark) = changed_since(&path, None);
    let mark = mark.expect("a WAL");
    // Nothing committed since the mark: nothing changed.
    assert_eq!(changed_since(&path, Some(mark.clone())).0, Some(HashSet::new()));
    conn.execute("update t set v = 'renamed' where id = 'id-0123'", []).unwrap();
    conn.execute("insert into t values ('id-new', 'y')", []).unwrap();
    let (changed, next) = changed_since(&path, Some(mark));
    let changed = changed.expect("the mark still reads");
    assert!(changed.contains(&rowid(&conn, "id-0123")), "{changed:?}");
    assert!(changed.contains(&rowid(&conn, "id-new")));
    // The rows sharing those pages come too, never the whole table.
    assert!(changed.len() < 200, "{}", changed.len());
    assert_eq!(changed_since(&path, next).0, Some(HashSet::new()));
}

#[test]
fn an_open_transaction_counts_only_once_it_commits() {
    let dir = tempfile::tempdir().unwrap();
    let (path, conn) = db(dir.path());
    let (_, mark) = changed_since(&path, None);
    conn.execute_batch("begin; update t set v = 'held' where id = 'id-0007';").unwrap();
    // Uncommitted frames may sit in the WAL (a spill); none counts before the commit frame.
    let (changed, still) = changed_since(&path, mark.clone());
    assert_eq!((changed, still), (Some(HashSet::new()), mark.clone()));
    conn.execute_batch("commit;").unwrap();
    assert!(changed_since(&path, mark).0.unwrap().contains(&rowid(&conn, "id-0007")));
}

#[test]
fn a_restarted_or_missing_wal_gives_no_answer() {
    let dir = tempfile::tempdir().unwrap();
    let (path, conn) = db(dir.path());
    let (_, mark) = changed_since(&path, None);
    conn.execute_batch("pragma wal_checkpoint(truncate);").unwrap();
    conn.execute("update t set v = 'after' where id = 'id-0001'", []).unwrap();
    // New salts: the old mark names frames that are gone.
    let (changed, fresh) = changed_since(&path, mark.clone());
    assert_eq!(changed, None);
    assert_ne!(fresh, mark);
    drop(conn);
    // The last connection checkpoints and deletes the WAL.
    assert_eq!(changed_since(&path, fresh), (None, None));
}

#[test]
fn a_same_size_change_on_an_overflow_page_is_traced_to_its_row() {
    for auto_vacuum in ["none", "incremental"] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.sqlite");
        let conn = Connection::open(&path).unwrap();
        conn.execute_batch(&format!("pragma auto_vacuum = {auto_vacuum};")).unwrap();
        let _: String = conn.query_row("pragma journal_mode=wal", [], |row| row.get(0)).unwrap();
        conn.execute_batch("pragma wal_autocheckpoint = 0; create table t (id text primary key, prompt text, name text);").unwrap();
        for i in 0..40 {
            conn.execute(
                "insert into t values (?1, ?2, 'aaaa')",
                (format!("id-{i:02}"), "p".repeat(20_000)),
            )
            .unwrap();
        }
        let (_, mark) = changed_since(&path, None);
        // Same size, a column after 20 kB of text: SQLite overwrites only the overflow page.
        conn.execute("update t set name = 'bbbb' where id = 'id-17'", []).unwrap();
        let changed = changed_since(&path, mark).0;
        if auto_vacuum == "none" {
            // No pointer map: no answer, never a wrong one.
            assert!(changed.is_none_or(|rows| rows.contains(&rowid(&conn, "id-17"))));
        } else {
            assert!(changed.expect("traced").contains(&rowid(&conn, "id-17")));
        }
    }
}
