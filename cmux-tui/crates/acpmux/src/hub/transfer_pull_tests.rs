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

/// The checkout comes from the repository that `repo` names, at a host this machine knows: the
/// source names both, and git sends the person's credentials to where the URL goes.
#[test]
fn a_move_clones_the_repository_it_names_from_a_known_host_only() {
    let url = |repo: &str, url: &str| {
        let v = json!({"repo": repo, "url": url, "branch": "lane/x", "subdir": ""});
        named_folder(v.as_object().unwrap()).map(|made| match made {
            crate::session_move_plan::Folder::Worktree { url, .. } => url,
            other => panic!("{other:?}"),
        })
    };
    for (given, made) in [
        ("https://github.com/o/n.git", "https://github.com/o/n.git"),
        ("https://github.com/o/n", "https://github.com/o/n.git"),
        ("https://name:pass@github.com/o/n.git", "https://github.com/o/n.git"),
        ("https://gitlab.com/o/n.git", "https://gitlab.com/o/n.git"),
        ("git@github.com:o/n.git", "git@github.com:o/n.git"),
        ("ssh://git@bitbucket.org/o/n.git", "git@bitbucket.org:o/n.git"),
    ] {
        assert_eq!(url("o/n", given).unwrap(), made, "{given}");
    }
    for bad in [
        "https://github.com.evil.example/o/n.git",
        "https://github.com@evil.example/o/n.git",
        "https://github.com:8443/o/n.git",
        "https://github.com/o/other.git",
        "https://github.com/other/n.git",
        "https://github.com/o/n.git?x=1",
        "https://github.com/o/n/../../x/y",
        "git@github.com.evil.example:o/n.git",
        "git@evil.example:github.com/o/n.git",
        "ssh://git@github.com:22/o/n.git",
        "ssh://-oProxyCommand=x/o/n.git",
        "http://github.com/o/n.git",
        "https://git.example.com/o/n.git",
    ] {
        assert!(url("o/n", bad).is_err(), "{bad}");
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

/// A checkout that a move through the hub makes waits for the person's trust on each machine: the
/// app answers for another machine too, and a Linux machine can be more than one person's.
#[tokio::test]
async fn a_checkout_made_for_a_hub_move_waits_for_trust() {
    let dir = tempfile::tempdir().unwrap();
    let dir = dir.path().canonicalize().unwrap();
    for vm in [false, true] {
        let mut cfg = crate::config::Config::default();
        cfg.store.mode = crate::config::StoreMode::Memory;
        cfg.vm_host = Some(vm);
        let hub = Hub::new(
            cfg.clone(),
            crate::store::open(&cfg.store, std::path::Path::new("/unused")).unwrap(),
        );
        let paths = crate::trust::Paths {
            claude_json: dir.join("claude.json"),
            codex_config: dir.join("config.toml"),
            record: dir.join(format!("trust-{vm}.json")),
            agent_home: None,
            cmux_worktrees: None,
            peer_scratch: None,
        };
        hub.set_trust_gate(Some(paths.clone()));
        let made = dir.join("made").to_string_lossy().into_owned();
        std::fs::create_dir_all(&made).unwrap();
        hub.hold_moved_folder(&made).await.unwrap();
        assert!(crate::trust::untrusted(&paths, &made), "vmHost {vm}");
    }
}
