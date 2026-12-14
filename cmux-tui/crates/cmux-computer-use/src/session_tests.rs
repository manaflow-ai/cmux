use super::*;

fn tmpdir(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("cmux-cu-sessions-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

#[test]
fn grants_survive_a_worker_restart() {
    let dir = tmpdir("restart");
    let first = Sessions::open(Some(&dir));
    first.grant("agent-1", "com.apple.Safari");
    first.update_saved(|s| s.set_always("org.mozilla.firefox"));
    drop(first);
    let second = Sessions::open(Some(&dir));
    assert!(second.has_grant("agent-1", "com.apple.safari"));
    assert!(!second.has_grant("agent-2", "com.apple.Safari"));
    assert!(second.saved().is_always("org.mozilla.firefox"));
    second.revoke_all(None);
    assert!(!Sessions::open(Some(&dir)).has_grant("agent-1", "com.apple.Safari"));
}

#[test]
fn a_retried_call_returns_the_first_result() {
    let s = Sessions::open(None);
    assert_eq!(s.prior("a", "c1"), Prior::New);
    s.begin("a", "c1");
    s.remember("a", "c1", "{\"ok\":1}".into());
    assert_eq!(s.prior("a", "c1"), Prior::Finished("{\"ok\":1}".into()));
    assert_eq!(s.prior("b", "c1"), Prior::New);
}

#[test]
fn finished_and_interrupted_calls_survive_a_worker_restart() {
    let dir = tmpdir("calls");
    let first = Sessions::open(Some(&dir));
    first.begin("remote:mini:s1", "done");
    first.remember("remote:mini:s1", "done", "r".into());
    // The worker stops after this one started acting, before it answered.
    first.begin("remote:mini:s1", "cut");
    drop(first);
    let second = Sessions::open(Some(&dir));
    assert_eq!(second.prior("remote:mini:s1", "done"), Prior::Finished("r".into()));
    assert_eq!(second.prior("remote:mini:s1", "cut"), Prior::Interrupted);
    second.revoke_all(None);
    // Revoking grants keeps the call records.
    assert_eq!(Sessions::open(Some(&dir)).prior("remote:mini:s1", "cut"), Prior::Interrupted);
}

#[test]
fn hostile_session_keys_stay_one_file_in_the_sessions_folder() {
    let dir = tmpdir("keys");
    let s = Sessions::open(Some(&dir));
    s.grant("../../etc/x", "a");
    assert!(!dir.join("etc").exists() && !dir.parent().unwrap().join("etc").exists());
    let files: Vec<_> = std::fs::read_dir(dir.join("sessions")).unwrap().flatten().collect();
    assert_eq!(files.len(), 1);
    assert!(!files[0].file_name().to_string_lossy().contains('/'));
    assert!(Sessions::open(Some(&dir)).has_grant("../../etc/x", "a"));
    assert_ne!(file_name("a:b"), file_name("a_b"));
}

#[test]
fn retry_retention_uses_the_existing_inclusive_cutoff() {
    let mut file = SessionFile::default();
    let at = CALL_MEMORY.as_secs() + 100;
    for (id, timestamp) in [("expired", 99), ("boundary", 100), ("recent", at)] {
        file.calls.push_back(CallRecord {
            id: id.into(),
            at: timestamp,
            result: Some("synthetic-result".into()),
        });
    }
    assert!(file.prune_calls(at));
    assert_eq!(
        file.calls.iter().map(|call| call.id.as_str()).collect::<Vec<_>>(),
        vec!["boundary", "recent"]
    );
    assert!(!file.prune_calls(at));
}

#[test]
fn opening_a_session_removes_expired_results_from_its_file() {
    let dir = tmpdir("expired-on-load");
    let first = Sessions::open(Some(&dir));
    let key = "fixture-session";
    let path = dir.join("sessions").join(file_name(key));
    let at = now();
    let mut file = SessionFile::default();
    file.calls.push_back(CallRecord {
        id: "expired".into(),
        at: at.saturating_sub(CALL_MEMORY.as_secs() + 60),
        result: Some("synthetic-old-content".into()),
    });
    file.calls.push_back(CallRecord { id: "started".into(), at, result: None });
    file.calls.push_back(CallRecord {
        id: "recent".into(),
        at,
        result: Some("synthetic-current-result".into()),
    });
    write_private(&path, &serde_json::to_vec(&file).unwrap());
    drop(first);

    let second = Sessions::open(Some(&dir));
    assert_eq!(second.prior(key, "expired"), Prior::New);
    assert_eq!(second.prior(key, "started"), Prior::Interrupted);
    assert_eq!(
        second.prior(key, "recent"),
        Prior::Finished("synthetic-current-result".into())
    );
    let disk: SessionFile = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(disk.calls.len(), 2);
    assert!(!std::fs::read_to_string(&path).unwrap().contains("synthetic-old-content"));
    drop(second);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn recording_a_call_prunes_expired_history_in_a_loaded_session() {
    let dir = tmpdir("expired-on-record");
    let sessions = Sessions::open(Some(&dir));
    let key = "fixture-session";
    sessions.remember(key, "old", "synthetic-old-content".into());
    {
        let mut state = sessions.lock();
        let session = sessions.session(&mut state, key);
        session.file.calls.front_mut().unwrap().at =
            now().saturating_sub(CALL_MEMORY.as_secs() + 60);
    }
    sessions.begin(key, "new");
    let path = dir.join("sessions").join(file_name(key));
    let disk: SessionFile = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(disk.calls.len(), 1);
    assert_eq!(disk.calls.front().unwrap().id, "new");
    assert_eq!(sessions.prior(key, "new"), Prior::Interrupted);
    drop(sessions);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn revocation_is_scoped_and_global_revocation_covers_unloaded_sessions() {
    let dir = tmpdir("revoke-scope");
    let app = "example.fixture";
    let first = Sessions::open(Some(&dir));
    for key in ["local:fixture", "remote:machine-a:fixture", "remote:machine-b:fixture"] {
        first.grant(key, app);
        first.begin(key, "started");
    }
    first.revoke_all(Some("remote:machine-a:fixture"));
    drop(first);

    let second = Sessions::open(Some(&dir));
    assert!(!second.has_grant("remote:machine-a:fixture", app));
    assert!(second.has_grant("local:fixture", app));
    // machine-b has not been loaded by this worker.
    second.revoke_all(None);
    drop(second);

    let third = Sessions::open(Some(&dir));
    for key in ["local:fixture", "remote:machine-a:fixture", "remote:machine-b:fixture"] {
        assert!(!third.has_grant(key, app));
        assert_eq!(third.prior(key, "started"), Prior::Interrupted);
    }
    drop(third);
    std::fs::remove_dir_all(dir).unwrap();
}
