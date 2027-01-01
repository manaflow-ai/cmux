use super::*;

#[test]
fn a_move_folder_is_checked_before_anything_is_made() {
    let folder = |v: Value| named_folder(v.as_object().unwrap());
    assert!(folder(json!({"home": "Projects/x"})).is_ok());
    for home in ["/abs", "../up", "a/../b", "a b", "x\ny", ".", "./", "/"] {
        assert!(folder(json!({"home": home})).is_err(), "{home:?}");
    }
    let home = dirs::home_dir().unwrap().to_string_lossy().into_owned();
    assert!(matches!(
        folder(json!({"home": ""})).unwrap(),
        crate::session_move_plan::Folder::Plain { cwd } if cwd == home
    ));
    assert!(matches!(
        folder(json!({"home": ".local/state/x"})).unwrap(),
        crate::session_move_plan::Folder::Plain { cwd } if cwd == format!("{home}/.local/state/x")
    ));
    let ok = json!({"repo": "o/n", "url": "https://github.com/o/n.git", "branch": "lane/x", "subdir": ""});
    assert!(folder(ok.clone()).is_ok());
    for (key, bad) in [
        ("repo", "o/n/x"),
        ("repo", "../n"),
        ("url", "file:///etc"),
        ("url", "https://x y"),
        ("branch", "-x"),
        ("branch", "a b"),
        ("subdir", "../x"),
    ] {
        let mut v = ok.clone();
        v[key] = json!(bad);
        assert!(folder(v).is_err(), "{key} {bad:?}");
    }
}

#[test]
fn only_a_plain_daemon_id_is_dialed() {
    assert!(plain_daemon("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="));
    assert!(plain_daemon("inst_0123abcd"));
    for bad in ["", "short", "a b c d e f", "x\ny0000000", &"a".repeat(129)] {
        assert!(!plain_daemon(bad), "{bad:?}");
    }
}

/// A folder's manifest served page by page as `manifest_page` serves it.
struct Folder(std::path::PathBuf, u64);

impl PageSource for Folder {
    fn call<'a>(
        &'a mut self,
        method: &'a str,
        mut params: Value,
    ) -> BoxFuture<'a, Result<Value, RpcError>> {
        assert_eq!(method, "manifest");
        params["limit"] = json!(self.1);
        Box::pin(async move { manifest_page(&self.0, &params) })
    }
}

#[tokio::test]
async fn a_pulled_manifest_is_read_in_pages_and_checked_against_its_size_and_hash() {
    let dir = tempfile::tempdir().unwrap();
    let manifest = json!({"transferId": "t-1", "files": vec!["x".repeat(100); 50]});
    let reference = write_pulled_manifest(dir.path(), "t-1", &manifest).unwrap();
    assert_eq!(reference["bytes"], manifest.to_string().len());
    // Pages smaller than the whole: read across many.
    let mut pages = Folder(dir.path().to_owned(), 999);
    assert_eq!(pull_manifest(&mut pages, &reference).await.unwrap(), manifest);
    let mut wrong = reference.clone();
    wrong["sha256"] = json!("0".repeat(64));
    assert!(pull_manifest(&mut pages, &wrong).await.unwrap_err().message.contains("sha256"));
    let mut short = reference.clone();
    short["bytes"] = json!(manifest.to_string().len() - 1);
    assert!(pull_manifest(&mut pages, &short).await.is_err(), "a size that does not match");
    let mut long = reference;
    long["bytes"] = json!(MAX_PULLED_MANIFEST + 1);
    assert!(pull_manifest(&mut pages, &long).await.is_err(), "past the bound");
}

#[test]
fn only_the_old_version_refusal_reads_as_a_target_too_old() {
    let e = too_old(OLD_VERSION_REFUSAL, "machine-b", 200 * 1024 + 1).unwrap();
    assert!(e.message.contains("over 64 KiB (201 KiB)"), "{}", e.message);
    assert!(e.message.contains("`acpmux machine update machine-b`"), "{}", e.message);
    let data = e.data.unwrap();
    assert_eq!(
        (data["refused"].clone(), data["reason"].clone()),
        (json!(true), json!("transfer.target_too_old"))
    );
    assert!(too_old("transfer.cwd: outside the roots", "h", 1).is_none());
}

/// A hub that answers a key it saw with that first message's receipt, as the team hub does
/// (cmux-platform `mesh/Core.ts` `send`): the first forget expires, every later new one is
/// delivered with `{"landed": false}`.
#[derive(Default)]
struct OnceExpired(std::sync::Mutex<std::collections::HashMap<String, crate::mesh::Receipt>>);

impl crate::mesh::MeshHub for OnceExpired {
    fn send<'a>(
        &'a self,
        m: &'a crate::mesh::OutMessage,
    ) -> BoxFuture<'a, Result<crate::mesh::Receipt, crate::mesh::HubError>> {
        let mut seen = self.0.lock().unwrap();
        let first = seen.is_empty();
        let receipt = seen
            .entry(m.idempotency_key.clone())
            .or_insert_with(|| {
                let mut r = json!({"messageId": m.idempotency_key, "state": "delivered",
                                   "result": json!({"landed": false}).to_string()});
                if first {
                    r = json!({"messageId": m.idempotency_key, "state": "expired"});
                }
                serde_json::from_value(r).unwrap()
            })
            .clone();
        Box::pin(async move { Ok(receipt) })
    }
    fn inbox(
        &self,
        _: std::time::Duration,
        _: usize,
    ) -> BoxFuture<'_, Result<Vec<crate::mesh::InMessage>, crate::mesh::HubError>> {
        Box::pin(std::future::pending())
    }
    fn ack<'a>(
        &'a self,
        _: &'a str,
        _: &'a crate::mesh::Ack,
    ) -> BoxFuture<'a, Result<(), crate::mesh::HubError>> {
        Box::pin(async { Ok(()) })
    }
    fn receipt<'a>(
        &'a self,
        _: &'a str,
    ) -> BoxFuture<'a, Result<crate::mesh::Receipt, crate::mesh::HubError>> {
        Box::pin(std::future::pending())
    }
    fn heartbeat<'a>(
        &'a self,
        _: &'a crate::mesh::Heartbeat,
    ) -> BoxFuture<'a, Result<crate::mesh::HeartbeatReply, crate::mesh::HubError>> {
        Box::pin(std::future::pending())
    }
}

/// One forget that expired does not freeze the move for good: the next lease's ask reaches the
/// target and the move is decided (the 2026-11-29 ring's chat stayed undecided 2 h).
#[tokio::test]
async fn a_forget_that_expired_once_is_asked_again_and_decides_the_move() {
    use super::transfer_watch::TargetSays;
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let fake = Arc::new(OnceExpired::default());
    hub.mesh.set(fake.clone());
    let daemon = "inst_0123abcd";
    let first = hub.ask_hub_forget(daemon, "s-1", "t-1").await;
    assert!(matches!(first, TargetSays::Unknown), "the expired ask cannot say");
    let second = hub.ask_hub_forget(daemon, "s-1", "t-1").await;
    assert!(matches!(second, TargetSays::NotLanded), "the next lease's ask decides the move");
    assert_eq!(fake.0.lock().unwrap().len(), 2, "each ask is its own hub message");
}

#[test]
fn pulled_ignores_agent_authored_transferred_in() {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(
        cfg.clone(),
        crate::store::open(&cfg.store, std::path::Path::new("/unused")).unwrap(),
    );
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "pull-dir-check",
        "name": "pull-dir-check",
        "harness": "fake",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());

    hub.append(&session, "in", "transferred_in", json!({"transferId": "t-pull-1"}));
    assert!(
        hub.pulled(&session.id, "t-pull-1").is_none(),
        "agent-authored transferred_in must not short-circuit pull as already landed"
    );

    hub.append(&session, "mux", "transferred_in", json!({"transferId": "t-pull-1"}));
    assert!(
        hub.pulled(&session.id, "t-pull-1").is_some(),
        "daemon-authored transferred_in must mark the move as already pulled"
    );
}

/// A hub whose message stays `pending` until `deliver_after` polls, returning immediately after
/// each short poll wait so liveness tests run in milliseconds.
struct PendingUntil {
    deliver_after: usize,
    polls: std::sync::atomic::AtomicUsize,
}

impl crate::mesh::MeshHub for PendingUntil {
    fn send<'a>(
        &'a self,
        m: &'a crate::mesh::OutMessage,
    ) -> BoxFuture<'a, Result<crate::mesh::Receipt, crate::mesh::HubError>> {
        let id = m.idempotency_key.clone();
        Box::pin(async move {
            Ok(serde_json::from_value(json!({"messageId": id, "state": "pending"})).unwrap())
        })
    }
    fn answer<'a>(
        &'a self,
        id: &'a str,
        wait: std::time::Duration,
    ) -> BoxFuture<'a, Result<crate::mesh::Receipt, crate::mesh::HubError>> {
        let id = id.to_owned();
        let n = self.polls.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
        let done = n >= self.deliver_after;
        Box::pin(async move {
            tokio::time::sleep(
                wait.saturating_sub(std::time::Duration::from_millis(10))
                    .min(std::time::Duration::from_millis(25)),
            )
            .await;
            let state = if done { "delivered" } else { "pending" };
            let result = done.then(|| json!({"stageId": "st-live"}).to_string());
            Ok(serde_json::from_value(json!({
                "messageId": id,
                "state": state,
                "result": result,
            }))
            .unwrap())
        })
    }
    fn inbox(
        &self,
        _: std::time::Duration,
        _: usize,
    ) -> BoxFuture<'_, Result<Vec<crate::mesh::InMessage>, crate::mesh::HubError>> {
        Box::pin(std::future::pending())
    }
    fn ack<'a>(
        &'a self,
        _: &'a str,
        _: &'a crate::mesh::Ack,
    ) -> BoxFuture<'a, Result<(), crate::mesh::HubError>> {
        Box::pin(async { Ok(()) })
    }
    fn receipt<'a>(
        &'a self,
        _: &'a str,
    ) -> BoxFuture<'a, Result<crate::mesh::Receipt, crate::mesh::HubError>> {
        Box::pin(std::future::pending())
    }
    fn heartbeat<'a>(
        &'a self,
        _: &'a crate::mesh::Heartbeat,
    ) -> BoxFuture<'a, Result<crate::mesh::HeartbeatReply, crate::mesh::HubError>> {
        Box::pin(std::future::pending())
    }
}

#[tokio::test]
async fn hub_control_with_liveness_extends_while_activity_advances_and_times_out_when_stalled() {
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let active_dir = tempfile::tempdir().unwrap();
    super::transfer_watch::note_activity(active_dir.path(), None);

    // 1. Active byte transfer: takes ~250 ms (> 120 ms inactivity_wait), but `alive` ticks every
    //    30 ms so liveness extends and the control succeeds instead of tripping `STAGE_WAIT`.
    let fake =
        Arc::new(PendingUntil { deliver_after: 10, polls: std::sync::atomic::AtomicUsize::new(0) });
    hub.mesh.set(fake);
    let dir_clone = active_dir.path().to_path_buf();
    let ticker = tokio::spawn(async move {
        for _ in 0..20 {
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
            super::transfer_watch::note_activity(&dir_clone, None);
        }
    });
    let ok = hub
        .hub_control_with_liveness(
            "inst_0123abcd",
            "move",
            json!({"version": 1}),
            "stage-live-ok".into(),
            std::time::Duration::from_millis(120),
            std::time::Duration::from_secs(5),
            Some(active_dir.path()),
        )
        .await
        .expect("active transfer must not trip inactivity wait")
        .expect("delivered");
    ticker.abort();
    assert!(ok.unwrap_or_default().contains("st-live"));

    // 2. Stalled transfer: no `alive` updates -> times out promptly at `inactivity_wait`.
    let stalled_dir = tempfile::tempdir().unwrap();
    super::transfer_watch::note_activity(stalled_dir.path(), None);
    let stalled = Arc::new(PendingUntil {
        deliver_after: 1000,
        polls: std::sync::atomic::AtomicUsize::new(0),
    });
    hub.mesh.set(stalled);
    let started = std::time::Instant::now();
    let err = hub
        .hub_control_with_liveness(
            "inst_0123abcd",
            "move",
            json!({"version": 1}),
            "stage-live-stalled".into(),
            std::time::Duration::from_millis(120),
            std::time::Duration::from_secs(5),
            Some(stalled_dir.path()),
        )
        .await
        .expect_err("stalled transfer must time out");
    assert!(err.message.contains("transfer.unanswered"), "{}", err.message);
    assert!(
        started.elapsed() < std::time::Duration::from_secs(2),
        "stalled transfer should not wait for max_wait: {:?}",
        started.elapsed()
    );
}
