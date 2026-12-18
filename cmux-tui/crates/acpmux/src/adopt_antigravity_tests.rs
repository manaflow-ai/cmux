use super::*;
use rusqlite::Connection;
use std::collections::BTreeSet;

const CONV_ID: &str = "019a5b7e-1c2d-7e3f-8a9b-0c1d2e3f4a5b";

fn create_conversation_db(path: &Path, wal: bool, extra_wal_row: bool) -> Connection {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let conn = Connection::open(path).unwrap();
    if wal {
        conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;").unwrap();
    }
    conn.execute_batch(
        "CREATE TABLE trajectory_meta (key TEXT PRIMARY KEY, value TEXT);
         CREATE TABLE steps (step_index INTEGER PRIMARY KEY, payload TEXT NOT NULL);",
    )
    .unwrap();
    conn.execute("INSERT INTO trajectory_meta VALUES ('title', 'Desktop chat')", []).unwrap();
    conn.execute("INSERT INTO steps VALUES (1, 'step-one')", []).unwrap();
    if wal {
        // Flush initial schema + step 1 into main DB so subsequent writes live only in `-wal`.
        conn.execute_batch("PRAGMA wal_checkpoint(FULL);").unwrap();
    }
    if extra_wal_row {
        conn.execute("INSERT INTO steps VALUES (2, 'step-two-in-wal')", []).unwrap();
    }
    conn
}

fn dir_entries(dir: &Path) -> BTreeSet<String> {
    if !dir.exists() {
        return BTreeSet::new();
    }
    fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect()
}

fn read_steps(db: &Path) -> Vec<(i64, String)> {
    let conn = Connection::open(db).unwrap();
    let mut stmt = conn.prepare("SELECT step_index, payload FROM steps ORDER BY step_index").unwrap();
    stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .unwrap()
        .map(|r| r.unwrap())
        .collect()
}

#[test]
fn clones_wal_mode_desktop_db_and_brain_with_complete_isolation() {
    let tmp = tempfile::tempdir().unwrap();
    let desktop = tmp.path().join("antigravity");
    let cli = tmp.path().join("antigravity-cli");
    let desktop_db = desktop.join("conversations").join(format!("{CONV_ID}.db"));

    // Keep the writer connection open so `-wal` and `-shm` stay live with uncheckpointed data.
    let desktop_conn = create_conversation_db(&desktop_db, true, true);
    assert!(sidecar_path(&desktop_db, "-wal").is_file());
    assert!(sidecar_path(&desktop_db, "-shm").is_file());

    let desktop_brain = desktop.join("brain").join(CONV_ID);
    fs::create_dir_all(desktop_brain.join("nested")).unwrap();
    fs::write(desktop_brain.join("plan.md"), "desktop plan v1").unwrap();
    fs::write(desktop_brain.join("nested/notes.txt"), "nested notes").unwrap();

    let before_conv_files = dir_entries(&desktop.join("conversations"));
    let before_brain_files = dir_entries(&desktop_brain);

    let outcome = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap();
    let cli_db = cli.join("conversations").join(format!("{CONV_ID}.db"));
    assert_eq!(outcome, CloneOutcome::Cloned { db: cli_db.clone(), brain_cloned: true });

    // Cloned DB has 0600 permissions on Unix and no leftover staging files.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(&cli_db).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "cloned db must be 0600, got {mode:o}");
    }
    assert_eq!(dir_entries(&cli.join("conversations")), BTreeSet::from([format!("{CONV_ID}.db")]));
    assert_eq!(dir_entries(&cli.join("brain")), BTreeSet::from([CONV_ID.to_owned()]));

    // Both main-DB and WAL-only rows made it into the CLI copy.
    assert_eq!(
        read_steps(&cli_db),
        vec![(1, "step-one".to_owned()), (2, "step-two-in-wal".to_owned())]
    );
    let cli_brain = cli.join("brain").join(CONV_ID);
    assert_eq!(fs::read_to_string(cli_brain.join("plan.md")).unwrap(), "desktop plan v1");
    assert_eq!(fs::read_to_string(cli_brain.join("nested/notes.txt")).unwrap(), "nested notes");

    // Mutate the CLI copy (DB + brain) and prove Desktop stays 100% isolated and untouched.
    {
        let cli_conn = Connection::open(&cli_db).unwrap();
        cli_conn.execute("INSERT INTO steps VALUES (3, 'step-three-cli-only')", []).unwrap();
    }
    fs::write(cli_brain.join("plan.md"), "cli plan v2").unwrap();

    assert_eq!(
        read_steps(&cli_db),
        vec![
            (1, "step-one".to_owned()),
            (2, "step-two-in-wal".to_owned()),
            (3, "step-three-cli-only".to_owned()),
        ]
    );
    // Desktop still sees only its original two steps and original brain content.
    let mut stmt =
        desktop_conn.prepare("SELECT step_index, payload FROM steps ORDER BY step_index").unwrap();
    let desktop_steps: Vec<(i64, String)> = stmt
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    assert_eq!(
        desktop_steps,
        vec![(1, "step-one".to_owned()), (2, "step-two-in-wal".to_owned())]
    );
    assert_eq!(fs::read_to_string(desktop_brain.join("plan.md")).unwrap(), "desktop plan v1");
    assert_eq!(dir_entries(&desktop.join("conversations")), before_conv_files);
    assert_eq!(dir_entries(&desktop_brain), before_brain_files);
}

#[test]
fn clones_orphan_wal_without_shm_without_touching_desktop_store() {
    let tmp = tempfile::tempdir().unwrap();
    let scratch = tmp.path().join("scratch");
    let scratch_db = scratch.join(format!("{CONV_ID}.db"));
    let conn = create_conversation_db(&scratch_db, true, true);

    // Copy only `.db` and `.db-wal` (no `-shm`) into the Desktop store.
    let desktop = tmp.path().join("antigravity");
    let desktop_conv = desktop.join("conversations");
    fs::create_dir_all(&desktop_conv).unwrap();
    let desktop_db = desktop_conv.join(format!("{CONV_ID}.db"));
    fs::copy(&scratch_db, &desktop_db).unwrap();
    fs::copy(sidecar_path(&scratch_db, "-wal"), sidecar_path(&desktop_db, "-wal")).unwrap();
    drop(conn);

    assert!(sidecar_path(&desktop_db, "-wal").is_file());
    assert!(!sidecar_path(&desktop_db, "-shm").exists());
    let before = dir_entries(&desktop_conv);

    let cli = tmp.path().join("antigravity-cli");
    let outcome = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap();
    let cli_db = cli.join("conversations").join(format!("{CONV_ID}.db"));
    assert_eq!(outcome, CloneOutcome::Cloned { db: cli_db.clone(), brain_cloned: false });

    // Desktop directory must still have NO `-shm` created!
    assert_eq!(dir_entries(&desktop_conv), before);
    assert!(!sidecar_path(&desktop_db, "-shm").exists());
    // And the WAL-only row must have been recovered into the CLI copy.
    assert_eq!(
        read_steps(&cli_db),
        vec![(1, "step-one".to_owned()), (2, "step-two-in-wal".to_owned())]
    );
}

#[test]
fn clones_cleanly_closed_db_without_brain_directory() {
    let tmp = tempfile::tempdir().unwrap();
    let desktop = tmp.path().join("antigravity");
    let cli = tmp.path().join("antigravity-cli");
    let desktop_db = desktop.join("conversations").join(format!("{CONV_ID}.db"));
    let conn = create_conversation_db(&desktop_db, false, false);
    drop(conn);

    let before = dir_entries(&desktop.join("conversations"));
    let outcome = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap();
    let cli_db = cli.join("conversations").join(format!("{CONV_ID}.db"));
    assert_eq!(outcome, CloneOutcome::Cloned { db: cli_db.clone(), brain_cloned: false });
    assert_eq!(dir_entries(&desktop.join("conversations")), before);
    assert_eq!(read_steps(&cli_db), vec![(1, "step-one".to_owned())]);
}

#[test]
fn preserves_existing_cli_conversation_without_overwriting() {
    let tmp = tempfile::tempdir().unwrap();
    let desktop = tmp.path().join("antigravity");
    let cli = tmp.path().join("antigravity-cli");

    let desktop_db = desktop.join("conversations").join(format!("{CONV_ID}.db"));
    drop(create_conversation_db(&desktop_db, false, false));
    fs::create_dir_all(desktop.join("brain").join(CONV_ID)).unwrap();
    fs::write(desktop.join("brain").join(CONV_ID).join("plan.md"), "desktop").unwrap();

    let cli_db = cli.join("conversations").join(format!("{CONV_ID}.db"));
    let cli_conn = create_conversation_db(&cli_db, false, false);
    cli_conn.execute("INSERT INTO steps VALUES (99, 'cli-continued-turn')", []).unwrap();
    drop(cli_conn);
    fs::create_dir_all(cli.join("brain").join(CONV_ID)).unwrap();
    fs::write(cli.join("brain").join(CONV_ID).join("plan.md"), "cli-continued").unwrap();

    let outcome = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap();
    assert_eq!(outcome, CloneOutcome::AlreadyPresent { db: cli_db.clone() });
    assert_eq!(
        read_steps(&cli_db),
        vec![(1, "step-one".to_owned()), (99, "cli-continued-turn".to_owned())]
    );
    assert_eq!(
        fs::read_to_string(cli.join("brain").join(CONV_ID).join("plan.md")).unwrap(),
        "cli-continued"
    );
}

#[test]
fn rejects_missing_db_invalid_id_and_corrupt_db() {
    let tmp = tempfile::tempdir().unwrap();
    let desktop = tmp.path().join("antigravity");
    let cli = tmp.path().join("antigravity-cli");
    fs::create_dir_all(desktop.join("conversations")).unwrap();

    // Missing DB.
    let err = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap_err();
    assert!(err.contains("not found"), "{err}");

    // Path traversal / invalid IDs.
    for bad in ["", "../escape", "a/b", "id with spaces"] {
        let err = clone_desktop_conversation(&desktop, &cli, bad).unwrap_err();
        assert!(err.contains("not a session id"), "{bad:?}: {err}");
    }

    // Corrupt / non-SQLite file (e.g. legacy protobuf bytes).
    let bad_db = desktop.join("conversations").join(format!("{CONV_ID}.db"));
    fs::write(&bad_db, b"not a sqlite file").unwrap();
    let err = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap_err();
    assert!(err.contains("not a valid SQLite database"), "{err}");
    assert!(!cli.join("conversations").join(format!("{CONV_ID}.db")).exists());
}

#[cfg(unix)]
#[test]
fn refuses_symlink_traversal_in_db_sidecar_and_brain() {
    use std::os::unix::fs::symlink;

    let tmp = tempfile::tempdir().unwrap();
    let outside = tmp.path().join("outside");
    fs::create_dir_all(&outside).unwrap();
    let secret = outside.join("secret.txt");
    fs::write(&secret, "do-not-read").unwrap();

    // 1. Symlinked conversation DB.
    {
        let desktop = tmp.path().join("d1");
        let cli = tmp.path().join("c1");
        let real_db = outside.join("real.db");
        drop(create_conversation_db(&real_db, false, false));
        fs::create_dir_all(desktop.join("conversations")).unwrap();
        symlink(&real_db, desktop.join("conversations").join(format!("{CONV_ID}.db"))).unwrap();

        let err = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap_err();
        assert!(err.contains("symlink"), "{err}");
        assert!(!cli.join("conversations").join(format!("{CONV_ID}.db")).exists());
    }

    // 2. Symlinked `-wal` sidecar.
    {
        let desktop = tmp.path().join("d2");
        let cli = tmp.path().join("c2");
        let db = desktop.join("conversations").join(format!("{CONV_ID}.db"));
        drop(create_conversation_db(&db, false, false));
        symlink(&secret, sidecar_path(&db, "-wal")).unwrap();

        let err = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap_err();
        assert!(err.contains("symlink"), "{err}");
        assert!(!cli.join("conversations").join(format!("{CONV_ID}.db")).exists());
    }

    // 3. Symlinked `brain/<id>` directory -> neither DB nor brain is published.
    {
        let desktop = tmp.path().join("d3");
        let cli = tmp.path().join("c3");
        let db = desktop.join("conversations").join(format!("{CONV_ID}.db"));
        drop(create_conversation_db(&db, false, false));
        fs::create_dir_all(desktop.join("brain")).unwrap();
        symlink(&outside, desktop.join("brain").join(CONV_ID)).unwrap();

        let err = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap_err();
        assert!(err.contains("symlink"), "{err}");
        assert!(!cli.join("conversations").join(format!("{CONV_ID}.db")).exists());
        assert!(!cli.join("brain").join(CONV_ID).exists());
    }

    // 4. Symlink inside `brain/<id>` -> refuses and cleans up staging files (no half-clone!).
    {
        let desktop = tmp.path().join("d4");
        let cli = tmp.path().join("c4");
        let db = desktop.join("conversations").join(format!("{CONV_ID}.db"));
        drop(create_conversation_db(&db, false, false));
        let brain_dir = desktop.join("brain").join(CONV_ID);
        fs::create_dir_all(&brain_dir).unwrap();
        symlink(&secret, brain_dir.join("leak.txt")).unwrap();

        let err = clone_desktop_conversation(&desktop, &cli, CONV_ID).unwrap_err();
        assert!(err.contains("symlink"), "{err}");
        assert!(!cli.join("conversations").join(format!("{CONV_ID}.db")).exists());
        assert!(!cli.join("brain").join(CONV_ID).exists());
        assert!(dir_entries(&cli.join("conversations")).is_empty());
        assert!(dir_entries(&cli.join("brain")).is_empty());
    }
}
