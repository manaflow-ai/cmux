use super::*;
use crate::store::SessionMeta;

const SID: &str = "019a5b7e-1c2d-7e3f-8a9b-0c1d2e3f4a5c";

fn agy_meta(harness: &str, family: Option<&str>, sid: Option<&str>) -> SessionMeta {
    serde_json::from_value(serde_json::json!({
        "schema": crate::store::META_SCHEMA,
        "id": "chat-1",
        "name": "chat-1",
        "harness": harness,
        "family": family,
        "cwd": "/tmp/work",
        "agentSessionId": sid,
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap()
}

fn create_wal_db(db_path: &Path, rows: &[(i64, &str)]) -> rusqlite::Connection {
    std::fs::create_dir_all(db_path.parent().unwrap()).unwrap();
    let conn = rusqlite::Connection::open(db_path).unwrap();
    conn.execute_batch(
        "PRAGMA journal_mode=WAL;
         PRAGMA wal_autocheckpoint=0;
         CREATE TABLE IF NOT EXISTS steps (idx INTEGER PRIMARY KEY, payload TEXT NOT NULL);",
    )
    .unwrap();
    if let Some((first_idx, first_val)) = rows.first() {
        conn.execute("INSERT OR REPLACE INTO steps VALUES (?1, ?2)", (*first_idx, *first_val))
            .unwrap();
        conn.execute_batch("PRAGMA wal_checkpoint(FULL);").unwrap();
    }
    for (idx, val) in rows.iter().skip(1) {
        conn.execute("INSERT OR REPLACE INTO steps VALUES (?1, ?2)", (*idx, *val)).unwrap();
    }
    conn
}

fn read_steps(db_path: &Path) -> Vec<(i64, String)> {
    let conn = rusqlite::Connection::open(db_path).unwrap();
    let mut stmt = conn.prepare("SELECT idx, payload FROM steps ORDER BY idx").unwrap();
    stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?))).unwrap().map(|r| r.unwrap()).collect()
}

#[test]
fn wal_db_and_allowlisted_brain_export_and_restore_without_secrets() {
    let src_root = tempfile::tempdir().unwrap();
    let dst_root = tempfile::tempdir().unwrap();
    let bundle = tempfile::tempdir().unwrap();
    let src_store = src_root.path().join("antigravity-cli");
    let dst_store = dst_root.path().join("antigravity-cli");

    let db_path = src_store.join("conversations").join(format!("{SID}.db"));
    let _live_conn = create_wal_db(&db_path, &[(1, "checkpointed"), (2, "uncheckpointed-wal")]);

    // Plant OAuth token and secrets both at store root and inside brain/<sid>.
    std::fs::write(src_store.join("antigravity-oauth-token"), "ya29.NEVER_COPY").unwrap();
    std::fs::create_dir_all(src_store.join("brain").join(SID).join(".system_generated/logs"))
        .unwrap();
    let brain = src_store.join("brain").join(SID);
    std::fs::write(brain.join("plan.md"), "# Seamless handoff\n").unwrap();
    std::fs::write(
        brain.join(".system_generated/logs/transcript.jsonl"),
        "{\"type\":\"USER_INPUT\",\"content\":\"hello\"}\n",
    )
    .unwrap();
    for secret in [
        ".env",
        ".env.local",
        "credentials.json",
        "auth.json",
        "acp_token.json",
        "antigravity-oauth-token",
        "oauth_cache.json",
        "server.pem",
        "id_ed25519",
        "my_secret_note.txt",
    ] {
        std::fs::write(brain.join(secret), "SECRET_SENTINEL").unwrap();
    }

    // Numbered profile `antigravity-6` normalizes to `antigravity`.
    let meta = agy_meta("antigravity-6", Some("antigravity-6"), Some(SID));
    let native_dir = bundle.path().join("native");
    let exported = export(&meta, std::slice::from_ref(&src_store), &native_dir).unwrap();
    let paths: Vec<&str> = exported.iter().map(|(_, p)| p.as_str()).collect();
    assert!(paths.contains(&format!("{CONVERSATION_LABEL}/{SID}.db").as_str()), "{paths:?}");
    assert!(paths.contains(&format!("{BRAIN_LABEL}/{SID}/plan.md").as_str()), "{paths:?}");
    assert!(
        paths.contains(
            &format!("{BRAIN_LABEL}/{SID}/.system_generated/logs/transcript.jsonl").as_str()
        ),
        "{paths:?}"
    );
    for (_, rel) in &exported {
        let lower = rel.to_ascii_lowercase();
        assert!(
            !lower.contains("oauth") && !lower.contains("secret") && !lower.contains(".env"),
            "leaked {rel}"
        );
    }

    // Guarded plan & restore onto target store (mapped to `antigravity`).
    let dst_meta = agy_meta("antigravity", Some("antigravity"), Some(SID));
    let plan = guarded_plan(bundle.path(), &dst_meta, &dst_store).unwrap();
    assert_eq!(plan.len(), 3);
    assert_eq!(restore_into(bundle.path(), &dst_meta, &dst_store, false, true).unwrap(), 3);
    assert!(unacked(bundle.path(), &dst_meta, &dst_store).is_empty());

    // Verify both checkpointed and uncheckpointed WAL rows survived cleanly.
    let restored_db = dst_store.join("conversations").join(format!("{SID}.db"));
    assert_eq!(
        read_steps(&restored_db),
        vec![(1, "checkpointed".into()), (2, "uncheckpointed-wal".into())]
    );
    assert_eq!(
        std::fs::read_to_string(dst_store.join("brain").join(SID).join("plan.md")).unwrap(),
        "# Seamless handoff\n"
    );
    assert!(!dst_store.join("antigravity-oauth-token").exists());
    assert!(!dst_store.join("brain").join(SID).join(".env").exists());
}

#[test]
fn round_trip_replace_updates_db_and_removes_stale_wal_sidecars() {
    let src_root = tempfile::tempdir().unwrap();
    let dst_root = tempfile::tempdir().unwrap();
    let bundle = tempfile::tempdir().unwrap();
    let src_store = src_root.path().join("antigravity-cli");
    let dst_store = dst_root.path().join("antigravity-cli");

    // Pre-existing older DB + stale WAL/SHM sidecars on target.
    let dst_db = dst_store.join("conversations").join(format!("{SID}.db"));
    let _old = create_wal_db(&dst_db, &[(1, "old-step"), (99, "stale-wal-step")]);
    let dst_wal = dst_store.join("conversations").join(format!("{SID}.db-wal"));
    let dst_shm = dst_store.join("conversations").join(format!("{SID}.db-shm"));
    let wal_bytes = std::fs::read(&dst_wal).unwrap();
    drop(_old);
    std::fs::write(&dst_wal, &wal_bytes).unwrap();
    std::fs::write(&dst_shm, b"stale-shm").unwrap();
    assert!(dst_wal.exists() && dst_shm.exists());

    // Newer DB in bundle.
    let src_db = src_store.join("conversations").join(format!("{SID}.db"));
    let _src = create_wal_db(&src_db, &[(1, "old-step"), (2, "remote-turn-step")]);
    let meta = agy_meta("antigravity", Some("antigravity"), Some(SID));
    export(&meta, &[src_store], &bundle.path().join("native")).unwrap();

    assert_eq!(guarded_plan(bundle.path(), &meta, &dst_store).unwrap().len(), 1);
    assert!(
        restore_into(bundle.path(), &meta, &dst_store, false, true).is_err(),
        "!replace must never clobber"
    );
    assert_eq!(restore_into(bundle.path(), &meta, &dst_store, true, true).unwrap(), 1);
    assert!(!dst_store.join("conversations").join(format!("{SID}.db-wal")).exists());
    assert!(!dst_store.join("conversations").join(format!("{SID}.db-shm")).exists());
    assert_eq!(read_steps(&dst_db), vec![(1, "old-step".into()), (2, "remote-turn-step".into())]);
}

#[test]
fn guard_rejects_secrets_traversal_bad_sqlite_orphan_brain_and_wrong_harness() {
    assert!(is_bundle_path(CONVERSATION_LABEL, &[&format!("{SID}.db")]));
    assert!(is_bundle_path(BRAIN_LABEL, &[SID, "plan.md"]));
    assert!(is_bundle_path(BRAIN_LABEL, &[SID, ".system_generated", "logs", "transcript.jsonl"]));
    for bad in [
        (CONVERSATION_LABEL, vec!["../evil.db"]),
        (CONVERSATION_LABEL, vec!["antigravity-oauth-token"]),
        (CONVERSATION_LABEL, vec!["short.db"]),
        (BRAIN_LABEL, vec![SID]),
        (BRAIN_LABEL, vec![SID, "..", "antigravity-oauth-token"]),
        (BRAIN_LABEL, vec![SID, ".env"]),
        (BRAIN_LABEL, vec![SID, "scratch", "my_oauth_token.json"]),
        (BRAIN_LABEL, vec![SID, "keys", "server.pem"]),
    ] {
        assert!(!is_bundle_path(bad.0, &bad.1), "expected refusal for {bad:?}");
    }

    let tmp = tempfile::tempdir().unwrap();
    let dst_store = tmp.path().join("store");
    let meta = agy_meta("antigravity", Some("antigravity"), Some(SID));

    // Non-SQLite bytes in conversation db must be refused.
    let bad_db_bundle = tmp.path().join("bad-db");
    std::fs::create_dir_all(bad_db_bundle.join("native").join(CONVERSATION_LABEL)).unwrap();
    std::fs::write(
        bad_db_bundle.join("native").join(CONVERSATION_LABEL).join(format!("{SID}.db")),
        b"not a sqlite file",
    )
    .unwrap();
    assert!(guarded_plan(&bad_db_bundle, &meta, &dst_store).is_err());

    // Brain without matching conversation db must be refused.
    let orphan_brain = tmp.path().join("orphan-brain");
    std::fs::create_dir_all(orphan_brain.join("native").join(BRAIN_LABEL).join(SID)).unwrap();
    std::fs::write(
        orphan_brain.join("native").join(BRAIN_LABEL).join(SID).join("plan.md"),
        "orphan",
    )
    .unwrap();
    assert!(guarded_plan(&orphan_brain, &meta, &dst_store).is_err());

    // Non-antigravity harness carrying antigravity native dir must be refused.
    let claude = agy_meta("claude", Some("claude"), Some(SID));
    assert!(guarded_plan(&bad_db_bundle, &claude, &dst_store).is_err());
    assert!(crate::native::guarded_plan(&bad_db_bundle, &claude).is_err());
}

#[cfg(unix)]
#[test]
fn symlinks_in_source_brain_bundle_and_target_are_never_followed() {
    use std::os::unix::fs::symlink;
    let tmp = tempfile::tempdir().unwrap();
    let secret = tmp.path().join("outside-secret.txt");
    std::fs::write(&secret, "TOP_SECRET").unwrap();

    // Symlink inside source brain is skipped on export.
    let src_store = tmp.path().join("src-store");
    let _conn =
        create_wal_db(&src_store.join("conversations").join(format!("{SID}.db")), &[(1, "ok")]);
    let brain = src_store.join("brain").join(SID);
    std::fs::create_dir_all(&brain).unwrap();
    symlink(&secret, brain.join("plan.md")).unwrap();

    let bundle = tmp.path().join("bundle");
    let meta = agy_meta("antigravity", Some("antigravity"), Some(SID));
    let exported = export(&meta, &[src_store], &bundle.join("native")).unwrap();
    assert_eq!(exported.len(), 1, "symlinked brain file must be skipped: {exported:?}");

    // Symlinked target conversations dir must be refused on restore.
    let dst_store = tmp.path().join("dst-store");
    std::fs::create_dir_all(&dst_store).unwrap();
    let escape = tmp.path().join("escape");
    std::fs::create_dir_all(&escape).unwrap();
    symlink(&escape, dst_store.join("conversations")).unwrap();
    assert_eq!(guarded_plan(&bundle, &meta, &dst_store).unwrap().len(), 1);
    assert!(restore_into(&bundle, &meta, &dst_store, false, true).is_err());
}

#[test]
fn hyphenated_secrets_and_extra_credential_files_are_blocked() {
    for bad in [
        ".envrc",
        ".env-production",
        "api-key.txt",
        "private-key.txt",
        "access-token.json",
        "refresh-token.json",
        "auth-token.json",
        "id-token.json",
        "id_dsa.pub",
        "token.json",
        "tokens.json",
        "cookies.sqlite",
        "cookies.json",
        ".ssh",
        ".aws",
        ".gnupg",
        ".pypirc",
        "key.p8",
        "key.ppk",
    ] {
        assert!(!is_bundle_path(BRAIN_LABEL, &[SID, bad]), "expected block for {bad}");
    }
}

#[test]
fn brain_db_uses_brain_cap_and_does_not_wipe_brain_sidecars() {
    let tmp = tempfile::tempdir().unwrap();
    let bundle = tmp.path().join("bundle");
    let dst_store = tmp.path().join("dst");
    let meta = agy_meta("antigravity", Some("antigravity"), Some(SID));

    let _conn = create_wal_db(
        &bundle.join("src").join("conversations").join(format!("{SID}.db")),
        &[(1, "ok")],
    );
    let src_store = bundle.join("src");
    let src_brain = src_store.join("brain").join(SID);
    std::fs::create_dir_all(&src_brain).unwrap();
    std::fs::write(src_brain.join("cache.db"), b"small-brain-db").unwrap();
    export(&meta, &[src_store], &bundle.join("native")).unwrap();

    // Pre-create a sidecar next to brain cache.db on target — restoring must NOT unlink it.
    let dst_brain = dst_store.join("brain").join(SID);
    std::fs::create_dir_all(&dst_brain).unwrap();
    let brain_wal = dst_brain.join("cache.db-wal");
    std::fs::write(&brain_wal, b"keep-me").unwrap();

    let plan = guarded_plan(&bundle, &meta, &dst_store).unwrap();
    let cache_entry = plan.iter().find(|(_, dst, _)| dst.ends_with("cache.db")).unwrap();
    assert!(!cache_entry.2, "brain .db must not be classified as conversation db");
    assert_eq!(restore_into(&bundle, &meta, &dst_store, true, true).unwrap(), 2);
    assert!(brain_wal.exists(), "brain .db restore must not wipe brain sidecars");

    // Oversized brain .db (> MAX_BRAIN_FILE_BYTES, <= MAX_DB_BYTES) must be rejected by guarded_plan.
    let big_bundle = tmp.path().join("big-brain-db");
    let _c2 = create_wal_db(
        &big_bundle.join("native").join(CONVERSATION_LABEL).join(format!("{SID}.db")),
        &[(1, "ok")],
    );
    let big_brain = big_bundle.join("native").join(BRAIN_LABEL).join(SID);
    std::fs::create_dir_all(&big_brain).unwrap();
    let big = std::fs::File::create(big_brain.join("oversize.db")).unwrap();
    big.set_len(MAX_BRAIN_FILE_BYTES + 1).unwrap();
    assert!(guarded_plan(&big_bundle, &meta, &dst_store).is_err());
}

#[test]
fn fail_exists_rolls_back_without_orphans_or_part_files() {
    let tmp = tempfile::tempdir().unwrap();
    let src_store = tmp.path().join("src");
    let dst_store = tmp.path().join("dst");
    let bundle = tmp.path().join("bundle");
    let meta = agy_meta("antigravity", Some("antigravity"), Some(SID));

    let _conn =
        create_wal_db(&src_store.join("conversations").join(format!("{SID}.db")), &[(1, "ok")]);
    std::fs::create_dir_all(src_store.join("brain").join(SID)).unwrap();
    std::fs::write(src_store.join("brain").join(SID).join("plan.md"), "fresh").unwrap();
    export(&meta, &[src_store], &bundle.join("native")).unwrap();

    // Target already has <sid>.db (which commits after brain/plan.md) — fail_exists must leave zero orphans.
    std::fs::create_dir_all(dst_store.join("conversations")).unwrap();
    std::fs::write(dst_store.join("conversations").join(format!("{SID}.db")), b"existing").unwrap();
    assert!(restore_into(&bundle, &meta, &dst_store, false, true).is_err());
    assert!(!dst_store.join("brain").join(SID).join("plan.md").exists());
    let has_parts = walk_files(&dst_store, 8, false)
        .unwrap_or_default()
        .iter()
        .any(|p| p.extension().is_some_and(|e| e == "part"));
    assert!(!has_parts, "no .part staging files may remain after rollback");
}

#[test]
fn oversized_wal_is_rejected_before_sqlite_backup() {
    let tmp = tempfile::tempdir().unwrap();
    let src_store = tmp.path().join("src");
    let db = src_store.join("conversations").join(format!("{SID}.db"));
    let _conn = create_wal_db(&db, &[(1, "ok")]);
    drop(_conn);
    let wal = src_store.join("conversations").join(format!("{SID}.db-wal"));
    let f = std::fs::File::create(&wal).unwrap();
    f.set_len(128 * 1024).unwrap();
    let dest = tmp.path().join("out.db");
    let err =
        crate::adopt_antigravity::backup_conversation_db_to(&src_store, SID, &dest, 64 * 1024)
            .unwrap_err();
    assert!(err.contains("exceeds"), "expected size bound rejection, got: {err}");
    assert!(!dest.exists());
}

#[cfg(unix)]
#[test]
fn symlinked_store_root_and_fifo_are_rejected_without_hanging() {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::symlink;

    let tmp = tempfile::tempdir().unwrap();
    let meta = agy_meta("antigravity", Some("antigravity"), Some(SID));

    // FIFO inside conversations/<sid>.db must fail immediately via O_NONBLOCK (no hang).
    let fifo_store = tmp.path().join("fifo-store");
    let conv = fifo_store.join("conversations");
    std::fs::create_dir_all(&conv).unwrap();
    let fifo = conv.join(format!("{SID}.db"));
    let c_fifo = CString::new(fifo.as_os_str().as_bytes()).unwrap();
    assert_eq!(unsafe { libc::mkfifo(c_fifo.as_ptr(), 0o600) }, 0);
    assert!(open_nofollow_read(&fifo).is_err());
    assert!(
        crate::adopt_antigravity::backup_conversation_db_to(
            &fifo_store,
            SID,
            &tmp.path().join("never.db"),
            MAX_DB_BYTES
        )
        .is_err()
    );

    // Symlinked store root itself must be refused by restore_into / ensure_safe_dir.
    let src_store = tmp.path().join("src-store");
    let _conn =
        create_wal_db(&src_store.join("conversations").join(format!("{SID}.db")), &[(1, "ok")]);
    let bundle = tmp.path().join("bundle");
    export(&meta, &[src_store], &bundle.join("native")).unwrap();
    let real_escape = tmp.path().join("real-escape");
    std::fs::create_dir_all(&real_escape).unwrap();
    let link_store = tmp.path().join("link-store");
    symlink(&real_escape, &link_store).unwrap();
    assert!(restore_into(&bundle, &meta, &link_store, false, true).is_err());
}

#[test]
fn copy_private_bounded_cleans_dest_on_copy_error_and_preserves_existing() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("src.txt");
    std::fs::write(&src, b"fresh-bytes").unwrap();

    // Existing dest must never be unlinked or overwritten on AlreadyExists.
    let existing = tmp.path().join("existing.txt");
    std::fs::write(&existing, b"keep-me").unwrap();
    let err = copy_private_bounded(&src, &existing, 64).unwrap_err();
    assert_eq!(
        err.downcast_ref::<std::io::Error>().map(std::io::Error::kind),
        Some(std::io::ErrorKind::AlreadyExists)
    );
    assert_eq!(std::fs::read(&existing).unwrap(), b"keep-me");

    // Oversize file must be rejected without leaving dest behind.
    let oversize_dst = tmp.path().join("oversize.txt");
    assert!(copy_private_bounded(&src, &oversize_dst, 4).is_err());
    assert!(!oversize_dst.exists());

    // Mid-copy read error after create_new(true) must unlink the newly created dest.
    #[cfg(target_os = "linux")]
    {
        let proc_mem = std::path::Path::new("/proc/self/mem");
        if open_nofollow_read(proc_mem).is_ok() {
            let partial = tmp.path().join("partial.bin");
            assert!(copy_private_bounded(proc_mem, &partial, 64).is_err());
            assert!(!partial.exists(), "partial file must be removed on mid-copy failure");
        }
    }
}
