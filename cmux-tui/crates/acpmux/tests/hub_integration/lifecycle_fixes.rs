//! Session lifecycle fixes: the load race, the npx launch cache, model
//! probe errors and the idle harness exit.
use super::*;

/// A temporary failure to load an existing conversation must not replace it with a new
/// conversation. ACP adapters often put the useful cause in data.details.
#[tokio::test]
async fn capacity_during_resume_keeps_the_conversation_and_reports_the_cause_once() {
    let cause = "Selected model is at capacity.";
    let env = BTreeMap::from([("FAKE_LOAD_ERROR".to_owned(), cause.to_owned())]);
    let (hub, mut c) = setup_env(PermissionPolicy::ApproveAll, env).await;
    let id = new_session(&mut c, "resume-capacity").await;
    let session = hub.resolve(&id).unwrap();
    let original = session.meta().agent_session_id;
    hub.detach_child(&session).await;
    let error = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "continue"}]}),
        )
        .await
        .expect_err("a capacity error cannot start a replacement conversation");
    assert!(error.contains(cause), "{error}");
    assert_eq!(session.meta().agent_session_id, original);
    let events = hub.events(&id, 0, 10_000).unwrap();
    assert_eq!(events.iter().filter(|e| e.kind == "resume_failed").count(), 1);
    assert_eq!(events.iter().filter(|e| e.kind == "turn_result").count(), 1);
    assert_eq!(
        events.iter().filter(|e| e.dir == "out" && e.kind == method::SESSION_NEW).count(),
        1
    );
    assert_eq!(hub.session_summary(&session)["retry"], Value::Null);
}

/// A failed load must not leave an unloaded live child eligible for the fast path.
#[tokio::test]
async fn capacity_resume_retries_loading_before_the_next_prompt() {
    let recovered =
        std::env::temp_dir().join(format!("acpmux-load-recovered-{}", uuid::Uuid::now_v7()));
    let env = BTreeMap::from([
        ("FAKE_LOAD_ERROR".to_owned(), "Selected model is at capacity.".to_owned()),
        ("FAKE_LOAD_RECOVERED".to_owned(), recovered.to_string_lossy().into_owned()),
    ]);
    let (hub, mut c) = setup_env(PermissionPolicy::ApproveAll, env).await;
    let id = new_session(&mut c, "resume-capacity-recovery").await;
    let session = hub.resolve(&id).unwrap();
    let original = session.meta().agent_session_id;
    hub.detach_child(&session).await;
    let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": "continue"}]});
    let error = c.request(method::SESSION_PROMPT, prompt.clone()).await.unwrap_err();
    assert!(error.contains("at capacity"), "{error}");
    std::fs::write(&recovered, b"available").unwrap();
    let answer = c.request(method::SESSION_PROMPT, prompt).await;
    std::fs::remove_file(&recovered).unwrap();
    answer.expect("the next prompt must reload the preserved conversation");
    assert_eq!(session.meta().agent_session_id, original);
    let events = hub.events(&id, 0, 10_000).unwrap();
    assert_eq!(
        events.iter().filter(|e| e.dir == "out" && e.kind == method::SESSION_LOAD).count(),
        2
    );
    assert_eq!(
        events.iter().filter(|e| e.dir == "out" && e.kind == method::SESSION_NEW).count(),
        1
    );
    assert_eq!(hub.session_summary(&session)["lastTurn"]["status"], "completed");
}

/// An agent that advertises `sessionCapabilities.resume` is resumed with `session/resume`
/// instead of `session/load` when acpmux does not need a history replay, avoiding a full-log
/// download on wake.
#[tokio::test]
async fn agent_with_resume_capability_uses_session_resume_instead_of_load() {
    let env = BTreeMap::from([("FAKE_SUPPORTS_RESUME".to_owned(), "1".to_owned())]);
    let (hub, mut c) = setup_env(PermissionPolicy::ApproveAll, env).await;
    let id = new_session(&mut c, "uses-resume").await;
    let session = hub.resolve(&id).unwrap();
    let original = session.meta().agent_session_id;
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "turn one"}]}),
    )
    .await
    .unwrap();
    hub.detach_child(&session).await;
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "turn two"}]}),
    )
    .await
    .unwrap();
    assert_eq!(session.meta().agent_session_id, original);
    let events = hub.events(&id, 0, 10_000).unwrap();
    assert_eq!(
        events.iter().filter(|e| e.dir == "out" && e.kind == method::SESSION_RESUME).count(),
        1
    );
    assert_eq!(
        events.iter().filter(|e| e.dir == "out" && e.kind == method::SESSION_LOAD).count(),
        0
    );
    assert_eq!(
        events.iter().filter(|e| e.dir == "out" && e.kind == method::SESSION_NEW).count(),
        1
    );
}

/// A started `cloud-v2` chat whose `session/resume` fails (timeout, outage, auth, or even a
/// non-retryable error) must NEVER silently retire `agent_session_id` and spawn a replacement
/// `session/new` onto an empty Cloud VM. Once Cloud recovers, the next prompt resumes the
/// original session and passes `_meta.acpmux.chatId`.
#[tokio::test]
async fn cloud_v2_failed_resume_never_detaches_to_new_session() {
    let err_file =
        std::env::temp_dir().join(format!("acpmux-cloud-v2-err-{}", uuid::Uuid::now_v7()));
    let env = BTreeMap::from([
        ("FAKE_SUPPORTS_RESUME".to_owned(), "1".to_owned()),
        ("FAKE_LOAD_ERROR_FILE".to_owned(), err_file.to_string_lossy().into_owned()),
    ]);
    let (hub, mut c) =
        setup_family(PermissionPolicy::ApproveAll, env, BTreeMap::new(), true, Some("cloud-v2"))
            .await;
    let id = new_session(&mut c, "cloud-v2-no-detach").await;
    let session = hub.resolve(&id).unwrap();
    let original = session.meta().agent_session_id;
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "create files on vm"}]}),
    )
    .await
    .unwrap();
    hub.detach_child(&session).await;

    // 1. Timeout with retryable flag (exact production failure shape).
    std::fs::write(
        &err_file,
        serde_json::to_vec(&json!({
            "code": -32603,
            "message": "Cloud did not answer within 20 s (the chat's log). Try again.",
            "data": {"retryable": true, "code": "cloud_timeout"}
        }))
        .unwrap(),
    )
    .unwrap();
    let timeout_err = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "still there?"}]}),
        )
        .await
        .expect_err("timed-out cloud-v2 resume must fail instead of falling back to session/new");
    assert!(timeout_err.contains("Cloud did not answer within 20 s"), "{timeout_err}");
    assert_eq!(session.meta().agent_session_id, original);

    // 2. Non-retryable error (e.g. auth or deleted thread) on a started cloud-v2 chat must ALSO
    // preserve `agent_session_id` rather than silently detaching onto an empty VM.
    std::fs::write(
        &err_file,
        serde_json::to_vec(&json!({
            "code": -32002,
            "message": "This Cloud chat no longer exists. Start a new chat to go on."
        }))
        .unwrap(),
    )
    .unwrap();
    let gone_err = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "try again"}]}),
        )
        .await
        .expect_err("non-retryable cloud-v2 resume failure must not detach to session/new");
    assert!(gone_err.contains("no longer exists"), "{gone_err}");
    assert_eq!(session.meta().agent_session_id, original);

    // 3. Once recovered, the next prompt resumes the exact original agent session id.
    let _ = std::fs::remove_file(&err_file);
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "recovered"}]}),
    )
    .await
    .expect("recovered cloud-v2 session should resume cleanly");
    assert_eq!(session.meta().agent_session_id, original);
    let events = hub.events(&id, 0, 10_000).unwrap();
    assert_eq!(
        events.iter().filter(|e| e.dir == "out" && e.kind == method::SESSION_NEW).count(),
        1,
        "must never create a replacement session/new"
    );
    let resumes: Vec<_> =
        events.iter().filter(|e| e.dir == "out" && e.kind == method::SESSION_RESUME).collect();
    assert_eq!(resumes.len(), 3, "every wake attempt should call session/resume");
    for ev in &resumes {
        assert_eq!(
            ev.msg.pointer("/params/_meta/acpmux/chatId").and_then(Value::as_str),
            Some(id.as_str()),
            "cloud-v2 resume must carry explicit _meta.acpmux.chatId: {}",
            ev.msg
        );
    }
}

/// When a non-cloud harness legitimately falls back from a failed `session/load` to a fresh
/// `session/new` (`level: "rehydrate"`), `pending_rehydrate` is persisted on disk so a daemon
/// restart before the next prompt does not drop `<restored_transcript>`.
#[tokio::test]
async fn pending_rehydrate_survives_daemon_restart_before_next_prompt() {
    let dir =
        std::env::temp_dir().join(format!("acpmux-rehydrate-restart-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let err_file = dir.join("load-err.json");
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let profile = HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env: BTreeMap::from([(
            "FAKE_LOAD_ERROR_FILE".to_owned(),
            err_file.to_string_lossy().into_owned(),
        )]),
        description: None,
        fallback: None,
        family: Some("fake".into()),
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut cfg = Config {
        harnesses: BTreeMap::from([("fake".to_owned(), profile)]),
        default_harness: Some("fake".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Local;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let state = dir.join("state");

    let start = |cfg: &Config| {
        let store = acpmux::store::open(&cfg.store, &state).unwrap();
        let hub = Hub::new(cfg.clone(), store);
        hold_person_key(&hub);
        hub
    };

    let hub1 = start(&cfg);
    let mut c1 = connect(&hub1).await;
    c1.become_person().await;
    let id = new_session(&mut c1, "rehydrate-persist").await;
    c1.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "SECRET_CODEWORD_7741"}]}),
    )
    .await
    .unwrap();
    let s1 = hub1.resolve(&id).unwrap();
    let original = s1.meta().agent_session_id.clone();
    hub1.detach_child(&s1).await;

    // Force session/load to fail permanently during warm wake -> falls back to session/new
    // with `level: "rehydrate"` BEFORE any prompt is sent.
    std::fs::write(
        &err_file,
        serde_json::to_vec(&json!({"code": -32002, "message": "no rollout found for session"}))
            .unwrap(),
    )
    .unwrap();
    hub1.warm_sessions(std::slice::from_ref(&id), 1, false, true).await;
    assert_ne!(s1.meta().agent_session_id, original, "expected fallback to fresh session/new");
    assert!(
        s1.meta().fork_start.as_ref().is_some_and(|s| s.rehydrate),
        "rehydrate must be persisted in meta"
    );

    // Daemon restarts BEFORE the next prompt arrives (simulating a Nightly restart).
    let _ = std::fs::remove_file(&err_file);
    hub1.shutdown_all().await;

    let hub2 = start(&cfg);
    let mut c2 = connect(&hub2).await;
    c2.become_person().await;
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while hub2.resolve(&id).is_err() {
        assert!(std::time::Instant::now() < deadline, "session did not reload after restart");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let s2 = hub2.resolve(&id).unwrap();
    assert!(
        s2.meta().fork_start.as_ref().is_some_and(|s| s.rehydrate),
        "rehydrate must survive daemon restart"
    );

    let before = hub2.events(&id, 0, 10_000).unwrap().len();
    c2.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "what was the codeword?"}]}),
    )
    .await
    .unwrap();
    let echoed: String = hub2
        .events(&id, 0, 10_000)
        .unwrap()
        .into_iter()
        .skip(before)
        .filter(|e| e.kind == "agent_message_chunk")
        .filter_map(|e| {
            e.msg.pointer("/params/update/content/text").and_then(Value::as_str).map(str::to_owned)
        })
        .collect();
    assert!(
        echoed.contains("<restored_transcript") && echoed.contains("SECRET_CODEWORD_7741"),
        "prompt after restart must still carry <restored_transcript>: {echoed}"
    );
    assert!(s2.meta().fork_start.is_none(), "persisted rehydrate must clear once consumed");

    hub2.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A prompt that arrives while another caller is still loading the
/// session's respawned agent waits for the load: the agent is not handed
/// out before `session/load` answered (it would answer "Session not found",
/// and the prompt would be lost).
#[tokio::test]
async fn a_prompt_during_a_slow_session_load_waits_for_the_load() {
    let gate = std::env::temp_dir().join(format!("acpmux-load-gate-{}", uuid::Uuid::now_v7()));
    let env = BTreeMap::from([("FAKE_LOAD_GATE".to_owned(), gate.to_string_lossy().into_owned())]);
    let (hub, mut c) = setup_env(PermissionPolicy::ApproveAll, env).await;
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "slow-load"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve("slow-load").unwrap();
    hub.detach_child(&session).await;
    // Another caller (the pane's `_acpmux/warm`) respawns it; the load hangs.
    let warmer = {
        let hub = hub.clone();
        let id = id.clone();
        tokio::spawn(async move { hub.warm_sessions(&[id], 1, false, true).await })
    };
    let load_sent = || {
        hub.events(&id, 0, 10_000)
            .unwrap()
            .iter()
            .any(|e| e.dir == "out" && e.kind == method::SESSION_LOAD)
    };
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while !load_sent() {
        assert!(std::time::Instant::now() < deadline, "session/load was never sent");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    c.next += 1;
    let prompt_id = c.next;
    c.tx.send(
        Message::request(
            prompt_id,
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "during load"}]}),
        )
        .to_line(),
    )
    .await
    .unwrap();
    // The prompt is in flight before the load answers.
    tokio::time::sleep(Duration::from_millis(200)).await;
    std::fs::write(&gate, b"open").unwrap();
    let answer = loop {
        let line = tokio::time::timeout(Duration::from_secs(20), c.rx.recv())
            .await
            .expect("timeout waiting for the prompt answer")
            .expect("connection closed");
        if let Message::Response { id: rid, result, error } = Message::parse(&line).unwrap()
            && rid == prompt_id
        {
            break (result, error);
        }
    };
    let _ = std::fs::remove_file(&gate);
    assert!(answer.1.is_none(), "prompt during load failed: {:?}", answer.1);
    assert_eq!(answer.0.unwrap()["stopReason"], "end_turn");
    warmer.await.unwrap();
}

/// A harness launched as `npx -y PACKAGE` (Codex without codex-acp on
/// PATH) is resolved to the package's installed bin once, in the
/// background after startup; the model probe and every session spawn run
/// that bin, never npx.
#[cfg(unix)]
#[tokio::test]
async fn an_npx_package_launch_is_resolved_once_and_never_spawned_through_npx() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let dir = std::env::temp_dir().join(format!("acpmux-npx-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let log = dir.join("npx.log");
    let bin = dir.join("fake-acp");
    write_executable(
        &bin,
        format!("#!/bin/sh\nexec python3 {}\n", crate::daemon_env::sh_quote(fake)),
    );
    // `npx -y -p PKG -c 'command -v fake-acp'` prints the bin; any other
    // use is a launch through npx.
    let npx = dir.join("npx");
    write_executable(
        &npx,
        format!(
            "#!/bin/sh\ncase \" $* \" in *\" -c \"*) echo resolve >> {log}; echo {bin}; exit 0;; esac\necho run >> {log}\nexec python3 {fake}\n",
            log = crate::daemon_env::sh_quote(log.display()),
            bin = crate::daemon_env::sh_quote(bin.display()),
            fake = crate::daemon_env::sh_quote(fake),
        ),
    );
    let mut agents = BTreeMap::new();
    agents.insert(
        "fake".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv: vec![
                npx.to_string_lossy().into_owned(),
                "-y".into(),
                "@scope/fake-acp@1.0.0".into(),
            ],
            env: BTreeMap::new(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    hub.finish_startup().await;
    let lines = || std::fs::read_to_string(&log).unwrap_or_default();
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    // The startup model probe has run (it lists the fake's models).
    while !hub.models_catalog().await.to_string().contains("\"m2\"") {
        assert!(
            std::time::Instant::now() < deadline,
            "the model probe never ran; npx log: {}",
            lines()
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    for name in ["npx-a", "npx-b"] {
        hub.new_session(acpmux::hub::NewRequest {
            name: Some(name.into()),
            cwd: Some(std::env::temp_dir()),
            ..Default::default()
        })
        .await
        .unwrap();
    }
    assert_eq!(lines(), "resolve\n", "npx ran as a launcher, or resolved more than once");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A harness whose startup model probe fails (Gemini: the adapter dies
/// before it answers) is reported with the probe's error in
/// `_acpmux/models` and `_acpmux/harnesses`, so the pane can show it
/// unavailable with the reason instead of failing the pick seconds later.
#[tokio::test]
async fn a_failed_model_probe_is_reported_with_its_reason() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let profile = |argv: Vec<String>| HarnessProfile {
        kind: Default::default(),
        argv,
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut agents = BTreeMap::new();
    agents.insert("fake".to_owned(), profile(vec!["python3".into(), fake.into()]));
    agents.insert(
        "broken".to_owned(),
        profile(vec!["python3".into(), "-c".into(), "import sys; sys.exit(3)".into()]),
    );
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    hub.finish_startup().await;
    let entry = |catalog: &Value, name: &str| {
        catalog["harnesses"]
            .as_array()
            .unwrap()
            .iter()
            .find(|h| h["harness"] == name)
            .cloned()
            .unwrap()
    };
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        let catalog = hub.models_catalog().await;
        if entry(&catalog, "broken").get("probeError").is_some_and(|e| !e.is_null())
            && catalog.to_string().contains("\"m2\"")
        {
            assert!(
                entry(&catalog, "fake").get("probeError").is_none(),
                "a good probe reports no error: {catalog}"
            );
            break;
        }
        assert!(std::time::Instant::now() < deadline, "no probe error reported: {catalog}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut c = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    let listed = c.request(method::MUX_HARNESSES, json!({})).await.unwrap();
    let reason = listed["harnesses"]["broken"]["probeError"].as_str().unwrap_or_default();
    assert!(!reason.is_empty(), "{listed}");
    assert!(listed["harnesses"]["fake"].get("probeError").is_none(), "{listed}");
}

/// A session's harness that nobody uses exits after the idle period
/// (measured on the hub's injected clock): no turn, no activity. A client
/// attached to it does not keep it (`hub/idle.rs`): the attached session's
/// harness exits too. The session keeps its record and resumes on the next
/// prompt.
#[tokio::test]
async fn an_idle_session_harness_exits_attached_or_not_and_resumes_on_the_next_prompt() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let clock = acpmux::clock::ManualClock::new();
    hub.set_clock(clock.clone());
    hub.set_idle_child(Some(Duration::from_secs(300)));
    let mut ids = Vec::new();
    for name in ["idle-gone", "idle-attached"] {
        let s = c
            .request(
                method::SESSION_NEW,
                json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": name}}}),
            )
            .await
            .unwrap();
        ids.push(s["sessionId"].as_str().unwrap().to_owned());
    }
    // session/new attached this connection to both; let go of the first.
    c.request(method::MUX_DETACH, json!({"sessionId": ids[0]})).await.unwrap();
    let status = |name: &str| hub.session_summary(&hub.resolve(name).unwrap())["status"].clone();
    let settle = || tokio::time::sleep(Duration::from_millis(150));
    clock.advance(Duration::from_secs(299));
    settle().await;
    assert_eq!(status("idle-gone"), "ready", "stopped before the idle period ended");
    assert_eq!(status("idle-attached"), "ready", "stopped before the idle period ended");
    clock.advance(Duration::from_secs(2));
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while status("idle-gone") != "idle" || status("idle-attached") != "idle" {
        assert!(std::time::Instant::now() < deadline, "the idle harnesses never exited");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    // The stopped sessions resume on their next prompt.
    for id in &ids {
        let r = c
            .request(
                method::SESSION_PROMPT,
                json!({"sessionId": id, "prompt": [{"type": "text", "text": "back"}]}),
            )
            .await
            .unwrap();
        assert_eq!(r["stopReason"], "end_turn");
        let kinds: Vec<String> =
            hub.events(id, 0, 1000).unwrap().into_iter().map(|e| e.kind).collect();
        assert!(kinds.iter().any(|k| k == "resumed"), "{kinds:?}");
    }
}

/// Shutdown owns every child from its first step: once it stopped the idle
/// reaper, the reaper never stops a harness again (a hosted one is handed
/// off to the next daemon, not terminated), even for a child published
/// after that step. (Once the shutdown reads its plan no agent starts at
/// all, `quit_spawn.rs`.)
#[tokio::test]
async fn the_idle_reaper_stops_for_good_when_shutdown_starts() {
    let (hub, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let clock = acpmux::clock::ManualClock::new();
    hub.set_clock(clock.clone());
    hub.set_idle_child(Some(Duration::from_secs(300)));
    hub.stop_idle_reaper();
    let s = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "after-stop"}}}),
        )
        .await
        .unwrap();
    c.request(method::MUX_DETACH, json!({"sessionId": s["sessionId"]})).await.unwrap();
    clock.advance(Duration::from_secs(3600));
    tokio::time::sleep(Duration::from_millis(300)).await;
    let session = hub.resolve("after-stop").unwrap();
    assert_eq!(hub.session_summary(&session)["status"], "ready", "reaped during shutdown");
}

/// Creates an executable (0755) script without this process ever holding a
/// write descriptor for it.
///
/// Tests run on many threads. A sibling test that forks while this process
/// holds such a descriptor hands a copy to its child until that child execs,
/// and executing the script in that window fails with ETXTBSY ("Text file
/// busy"). `O_CLOEXEC` does not close that window, and a temp file plus a
/// rename does not either (the child holds the same inode). A short-lived
/// `sh` opens, writes, and closes the file in its own process, so no fork of
/// this process can inherit it. (The same helper as cmux-tui's `test_exec`.)
#[cfg(unix)]
fn write_executable(path: impl AsRef<std::path::Path>, contents: impl AsRef<[u8]>) {
    use std::io::Write as _;
    use std::process::{Command, Stdio};
    let path = path.as_ref();
    let mut child = Command::new("/bin/sh")
        .args(["-c", "cat >\"$1\" && chmod 755 \"$1\"", "sh"])
        .arg(path)
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(contents.as_ref()).unwrap();
    assert!(child.wait().unwrap().success(), "could not write {}", path.display());
}

/// LAUNCH-NO-TCC-PROMPTS: a model probe starts an agent and opens a session
/// in its folder, so it never runs in the home folder or `/` (an agent
/// there reads Downloads, Documents and Desktop at once and macOS asks the
/// user in the app's name). It runs in acpmux's own probe folder.
#[tokio::test]
async fn a_model_probe_runs_its_agent_outside_the_home_folder() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let dir = std::env::temp_dir().join(format!("acpmux-probe-cwd-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let report = dir.join("probe-cwd.txt");
    let argv = vec![
        "/bin/sh".to_owned(),
        "-c".to_owned(),
        format!("/bin/pwd -P > '{}'; exec python3 '{fake}'", report.display()),
    ];
    let mut agents = BTreeMap::new();
    agents.insert(
        "fake".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv,
            env: BTreeMap::new(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    hub.finish_startup().await;
    // A background probe waits for the lists' first read (or the startup bound): read them.
    hub.models_catalog().await;
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    let mut cwd = String::new();
    while cwd.is_empty() && std::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(20)).await;
        cwd = std::fs::read_to_string(&report).unwrap_or_default().trim().to_owned();
    }
    assert!(!cwd.is_empty(), "the model probe never ran");
    let home = dirs::home_dir().and_then(|h| std::fs::canonicalize(h).ok()).unwrap();
    assert_ne!(std::path::Path::new(&cwd), home.as_path(), "probe ran in the home folder");
    assert_ne!(cwd, "/", "probe ran in the root folder");
    assert_eq!(
        acpmux::protected_folders::unasked_refusal(std::path::Path::new(&cwd)),
        None,
        "probe ran in a guarded folder: {cwd}"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// A client that uses a few harnesses (the Chief: `ACPMUX_PROBE_HARNESSES`)
/// gets model probes for those only: a Claude-only Chief never starts
/// codex-acp at daemon start.
#[tokio::test]
async fn the_model_probes_start_only_the_listed_harnesses() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let dir = std::env::temp_dir().join(format!("acpmux-probe-only-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let report = |name: &str| dir.join(format!("{name}.started"));
    let profile = |name: &str| HarnessProfile {
        kind: Default::default(),
        argv: vec![
            "/bin/sh".to_owned(),
            "-c".to_owned(),
            format!("touch '{}'; exec python3 '{fake}'", report(name).display()),
        ],
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let agents = BTreeMap::from([
        ("used".to_owned(), profile("used")),
        ("unused".to_owned(), profile("unused")),
    ]);
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("used".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hub.set_probe_only(Some(["used".to_owned()].into()));
    hub.begin_startup(false);
    hub.finish_startup().await;
    // A background probe waits for the lists' first read (or the startup bound): read them.
    hub.models_catalog().await;
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while !report("used").exists() && std::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(report("used").exists(), "the listed harness was never probed");
    // Both probes start at once: a moment more for one that should not.
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(!report("unused").exists(), "a harness outside the list was started");
    let _ = std::fs::remove_dir_all(&dir);
}

/// An engine change to a harness outside the start-time list (a Claude-only
/// Chief set to codex) still gets that harness's model list: the client asks
/// for it (`_acpmux/models {"probe": [...]}`), and the probe runs then.
#[tokio::test]
async fn a_harness_allowed_later_is_probed_and_its_models_listed() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let dir = std::env::temp_dir().join(format!("acpmux-probe-later-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let started = dir.join("later.started");
    let profile = |marker: Option<&std::path::Path>| HarnessProfile {
        kind: Default::default(),
        argv: match marker {
            Some(m) => vec![
                "/bin/sh".to_owned(),
                "-c".to_owned(),
                format!("touch '{}'; exec python3 '{fake}'", m.display()),
            ],
            None => vec!["python3".to_owned(), fake.to_owned()],
        },
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let agents = BTreeMap::from([
        ("claude-only".to_owned(), profile(None)),
        ("later".to_owned(), profile(Some(&started))),
    ]);
    let mut cfg = Config {
        harnesses: agents,
        default_harness: Some("claude-only".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hub.set_probe_only(Some(["claude-only".to_owned()].into()));
    hub.begin_startup(false);
    hub.finish_startup().await;
    let listed = |catalog: &serde_json::Value| {
        catalog["harnesses"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|h| h["harness"] == "later" && h["models"].to_string().contains("m2"))
    };
    // Outside the start-time list: never started.
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(!started.exists(), "a harness outside the list was started at daemon start");
    hub.allow_probes(["later".to_owned()].into()).await;
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    let mut catalog = hub.models_catalog().await;
    while !listed(&catalog) && std::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(50)).await;
        catalog = hub.models_catalog().await;
    }
    assert!(started.exists(), "the later harness was never probed");
    assert!(listed(&catalog), "the later harness has no probed model list: {catalog}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// cx-m5up: an agent that stays alive but never answers its start fails
/// the request with a typed deadline instead of holding the session's spawn
/// lock (and every later request of the session) forever, and the same
/// session starts normally once the agent answers.
#[tokio::test]
async fn an_agent_that_never_answers_its_start_fails_with_a_deadline() {
    let gate = std::env::temp_dir().join(format!("acpmux-start-gate-{}", uuid::Uuid::now_v7()));
    std::fs::write(&gate, b"").unwrap();
    let env = BTreeMap::from([("FAKE_START_GATE".to_owned(), gate.to_string_lossy().into_owned())]);
    let (hub, _person) = setup_env(PermissionPolicy::ApproveAll, env).await;
    // An agent's connection: the person's start has no deadline (the tests below).
    let mut c = agent_client(&hub);
    let created = c
        .request(
            method::SESSION_NEW,
            json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": "gated"}}}),
        )
        .await
        .unwrap();
    let id = created["sessionId"].as_str().unwrap().to_owned();
    // Stop the agent; the next prompt starts a fresh one that never reads.
    c.request(method::MUX_KILL, json!({"sessionId": id})).await.unwrap();
    std::fs::remove_file(&gate).unwrap();
    // The short budget bounds only the start that never answers. The healthy
    // starts keep the default: one took 0.3-2.5 s while this binary ran its
    // tests at once on rbx, past a 1.5 s budget (cx-nx5mb).
    hub.config.write().await.agent_start_timeout_ms = Some(1_500);
    let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": "hello"}]});
    let refused = c
        .request(method::SESSION_PROMPT, prompt.clone())
        .await
        .expect_err("a prompt whose agent never started succeeded");
    assert!(refused.contains("agent_start did not finish within"), "{refused}");
    // Its start was tried again before the turn failed, and says how often (`start_retry.rs`).
    assert!(refused.contains("its start was tried 4 times"), "{refused}");
    let events = hub.events(&id, 0, 100_000).unwrap();
    let count = |kind: &str| events.iter().filter(|e| e.kind == kind).count();
    assert_eq!(count("agent_start_retrying"), 3);
    assert_eq!(count("agent_start_timed_out"), 4);
    // The agent answers from now on: the same session prompts normally.
    std::fs::write(&gate, b"").unwrap();
    hub.config.write().await.agent_start_timeout_ms = None;
    let answered = c.request(method::SESSION_PROMPT, prompt).await.unwrap();
    assert!(answered["stopReason"].is_string(), "{answered}");
    let _ = std::fs::remove_file(&gate);
}

/// A connection that is not the person: an agent's or a lane's `acpmux` client.
fn agent_client(hub: &Arc<Hub>) -> TestClient {
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    TestClient { tx: in_tx, rx: out_rx, next: 0 }
}

/// A hub with two harnesses: `fake`, and `gated`, whose agent starts only once `gate` exists.
async fn gated_hub(gate: &std::path::Path, extra: &[(&str, &str)]) -> (Arc<Hub>, TestClient) {
    let cfg = gated_config(gate, extra);
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hold_person_key(&hub);
    let c = connect(&hub).await;
    (hub, c)
}

/// [`gated_hub`]'s config, in memory.
fn gated_config(gate: &std::path::Path, extra: &[(&str, &str)]) -> Config {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let profile = |env: BTreeMap<String, String>| HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env,
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut gated = BTreeMap::from([("FAKE_START_GATE".to_owned(), gate.display().to_string())]);
    gated.extend(extra.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())));
    let harnesses = BTreeMap::from([
        ("fake".to_owned(), profile(BTreeMap::new())),
        ("gated".to_owned(), profile(gated)),
    ]);
    let mut cfg = Config { harnesses, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    cfg
}

fn new_params(name: &str, harness: &str) -> Value {
    json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {"name": name, "harness": harness}}})
}

/// The `agent_start_waiting` records of session `name` (`Hub::person_start`).
fn start_waits(hub: &Hub, name: &str) -> usize {
    let Ok(s) = hub.resolve(name) else { return 0 };
    hub.events(&s.id, 0, 100_000)
        .unwrap()
        .iter()
        .filter(|e| e.kind == "agent_start_waiting")
        .count()
}

/// Leo, 2026-10-31: "I tshouldn't matter if my computer is loaded" / "I should be always
/// able to satrt new chats". On a host at load ~390 the person's new chats failed with "no
/// harness session within 90s". The person's start has no deadline: past `agentStartTimeoutMs` it
/// keeps waiting and says so (`agent_start_waiting`), and the chat starts once its agent answers.
#[tokio::test]
async fn the_persons_slow_start_keeps_waiting_past_the_start_budget_and_says_so() {
    let gate = std::env::temp_dir().join(format!("acpmux-person-gate-{}", uuid::Uuid::now_v7()));
    let (hub, mut person) = gated_hub(&gate, &[]).await;
    hub.config.write().await.agent_start_timeout_ms = Some(300);
    let started = tokio::spawn(async move {
        person.request(method::SESSION_NEW, new_params("slow-host", "gated")).await
    });
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while start_waits(&hub, "slow-host") < 3 {
        assert!(!started.is_finished(), "the person's start ended: {:?}", started.await);
        assert!(std::time::Instant::now() < deadline, "the start never said it still waits");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    // Several budgets later the start still waits: the agent answers now.
    assert!(!started.is_finished(), "the person's start ended: {:?}", started.await);
    std::fs::write(&gate, b"").unwrap();
    let created = tokio::time::timeout(Duration::from_secs(20), started)
        .await
        .expect("the start never ended once its agent answered")
        .unwrap()
        .expect("the person's slow start failed");
    assert!(created["sessionId"].is_string(), "{created}");
    let _ = std::fs::remove_file(&gate);
}

/// no-hangs (2026-11-24): the person's start has no deadline, so a harness that waits on input
/// or a lock (no CPU, no thread ready, nothing read in) held the new chat "starting" forever, and
/// on Linux nothing read the harness's state at all. Now it ends `harness_hung` once its harness
/// did no work for `START_HUNG` (shortened here), on Linux as on macOS.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test]
async fn the_persons_start_of_a_harness_that_does_nothing_ends_as_hung() {
    let gate = std::env::temp_dir().join(format!("acpmux-idle-gate-{}", uuid::Uuid::now_v7()));
    let mut cfg = gated_config(&gate, &[]);
    let idle = HarnessProfile {
        argv: vec!["sleep".into(), "600".into()],
        ..cfg.harnesses["fake"].clone()
    };
    cfg.harnesses.insert("idle".to_owned(), idle);
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hold_person_key(&hub);
    hub.config.write().await.agent_start_timeout_ms = Some(300);
    hub.set_start_hung(Duration::from_secs(2));
    let mut person = connect(&hub).await;
    let began = std::time::Instant::now();
    let answered = tokio::time::timeout(
        Duration::from_secs(30),
        person.request(method::SESSION_NEW, new_params("idle-start", "idle")),
    )
    .await
    .expect("the person's start of an idle harness never ended");
    let error = answered.expect_err("an idle harness answered its start");
    assert!(error.contains("did no work"), "{error}");
    assert!(began.elapsed() >= Duration::from_secs(2), "ended before START_HUNG");
}

/// A Chief turn answers a person's message, so killing its start at a wall clock on a loaded host
/// loses the start and the turn (load 469, `session/new: no answer within 200 s`). A start that
/// asks for it (`waitStart`, from a connection that is not an agent's) waits on its harness and
/// says so, as the person's does.
#[tokio::test]
async fn a_chiefs_slow_start_waits_on_its_harness_past_the_start_budget() {
    let gate = std::env::temp_dir().join(format!("acpmux-chief-gate-{}", uuid::Uuid::now_v7()));
    let (hub, _person) = gated_hub(&gate, &[]).await;
    hub.config.write().await.agent_start_timeout_ms = Some(300);
    let mut chief = agent_client(&hub);
    let started = tokio::spawn(async move {
        let params = json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {
            "name": "chief-turn", "harness": "gated", "waitStart": true,
        }}});
        chief.request(method::SESSION_NEW, params).await
    });
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while start_waits(&hub, "chief-turn") < 3 {
        assert!(!started.is_finished(), "the Chief's start ended: {:?}", started.await);
        assert!(std::time::Instant::now() < deadline, "the start never said it still waits");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    std::fs::write(&gate, b"").unwrap();
    let created = tokio::time::timeout(Duration::from_secs(20), started)
        .await
        .expect("the start never ended once its agent answered")
        .unwrap()
        .expect("the Chief's slow start failed");
    assert!(created["sessionId"].is_string(), "{created}");
    let _ = std::fs::remove_file(&gate);
}

/// #36028: a Chief session's later starts wait on its harness too. A kept Chief session
/// hibernates between turns; after a daemon restart (several on 2026-11-04) its wake died at the
/// 90 s deadline again, because the ask lived only in the first daemon's memory.
#[tokio::test]
async fn a_chiefs_session_still_waits_on_its_harness_after_a_daemon_restart() {
    let gate = std::env::temp_dir().join(format!("acpmux-chief-wake-{}", uuid::Uuid::now_v7()));
    let dir = std::env::temp_dir().join(format!("acpmux-chief-store-{}", uuid::Uuid::now_v7()));
    let mut cfg = gated_config(&gate, &[]);
    cfg.store.mode = StoreMode::Local;
    cfg.agent_start_timeout_ms = Some(300);
    // The first start is quick: its gate is open.
    std::fs::write(&gate, b"").unwrap();
    let hub = Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, &dir).unwrap());
    hold_person_key(&hub);
    let mut chief = agent_client(&hub);
    let params = json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {
        "name": "chief-kept", "harness": "gated", "waitStart": true,
    }}});
    let created = chief.request(method::SESSION_NEW, params).await.expect("the first start");
    let id = created["sessionId"].as_str().unwrap().to_owned();
    hub.shutdown_all().await;
    drop(hub);
    // The next daemon reads the session back; its agent is slow to start now.
    std::fs::remove_file(&gate).unwrap();
    let hub = Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, &dir).unwrap());
    hold_person_key(&hub);
    let mut chief = agent_client(&hub);
    // The first start may have logged its own waits; only the wake's count.
    let before = start_waits(&hub, "chief-kept");
    let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": "the next turn"}]});
    let turn = tokio::spawn(async move { chief.request(method::SESSION_PROMPT, prompt).await });
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while start_waits(&hub, "chief-kept") < before + 3 {
        assert!(!turn.is_finished(), "the wake ended at its deadline: {:?}", turn.await);
        assert!(std::time::Instant::now() < deadline, "the wake never said it still waits");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    std::fs::write(&gate, b"").unwrap();
    let answered = tokio::time::timeout(Duration::from_secs(20), turn)
        .await
        .expect("the turn never ended once its agent answered")
        .unwrap();
    answered.expect("the woken Chief turn failed");
    hub.shutdown_all().await;
    let _ = std::fs::remove_file(&gate);
    let _ = std::fs::remove_dir_all(&dir);
}

/// Nor for a connection that says it runs in a session, an agent's or a lane's.
#[tokio::test]
async fn an_agents_connection_cannot_ask_its_start_to_wait() {
    let gate = std::env::temp_dir().join(format!("acpmux-agent-gate-{}", uuid::Uuid::now_v7()));
    let (hub, _person) = gated_hub(&gate, &[]).await;
    hub.config.write().await.agent_start_timeout_ms = Some(300);
    let mut agent = agent_client(&hub);
    // An agent's connection names its session in its first `initialize`.
    let hello = json!({"protocolVersion": 1, "_meta": {"acpmux": {
        "callerSession": {"sessionId": "some-chat", "token": "unproven"},
    }}});
    agent.request(method::INITIALIZE, hello).await.unwrap();
    let params = json!({"cwd": cwd(), "mcpServers": [], "_meta": {"acpmux": {
        "name": "agent-start", "harness": "gated", "waitStart": true,
    }}});
    let answered =
        tokio::time::timeout(Duration::from_secs(20), agent.request(method::SESSION_NEW, params))
            .await
            .expect("an agent's start waited past its deadline");
    let error = answered.expect_err("an agent's start of a gated agent answered");
    assert!(error.contains("did not finish within 300ms"), "{error}");
    assert_eq!(start_waits(&hub, "agent-start"), 0);
}

/// The key opens nothing for a remote connection: its start keeps the deadline.
#[tokio::test]
async fn a_remote_connection_cannot_ask_its_start_to_wait() {
    let gate = std::env::temp_dir().join(format!("acpmux-remote-gate-{}", uuid::Uuid::now_v7()));
    let (hub, _person) = gated_hub(&gate, &[]).await;
    {
        let mut config = hub.config.write().await;
        config.agent_start_timeout_ms = Some(300);
        config.web_asking_modes.insert("gated".into(), vec!["normal".into()]);
    }
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        hub.clone(),
        in_rx,
        out_tx,
        acpmux::server::Origin::Peer,
    ));
    let mut remote = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    let params = json!({"mcpServers": [], "_meta": {"acpmux": {
        "name": "remote-start", "harness": "gated", "waitStart": true,
    }}});
    let answered =
        tokio::time::timeout(Duration::from_secs(20), remote.request(method::SESSION_NEW, params))
            .await
            .expect("a remote start waited past its deadline");
    let error = answered.expect_err("a remote start of a gated agent answered");
    assert!(error.contains("did not finish within 300ms"), "{error}");
    assert_eq!(start_waits(&hub, "remote-start"), 0);
}

/// The person's start still fails at once on a real error: its agent exits.
#[tokio::test]
async fn the_persons_start_fails_when_its_agent_exits() {
    let gate = std::env::temp_dir().join(format!("acpmux-person-die-{}", uuid::Uuid::now_v7()));
    std::fs::write(&gate, b"").unwrap();
    let (hub, mut person) = gated_hub(&gate, &[("FAKE_DIE_AT_START", "no login")]).await;
    hub.config.write().await.agent_start_timeout_ms = Some(300);
    let refused = tokio::time::timeout(
        Duration::from_secs(30),
        person.request(method::SESSION_NEW, new_params("dies", "gated")),
    )
    .await
    .expect("the person's start waited on an agent that exited")
    .expect_err("an agent that exited started");
    assert!(!refused.contains("did not finish within"), "{refused}");
    let _ = std::fs::remove_file(&gate);
}

/// A stop ends the person's start that is still waiting: nothing holds the chat.
#[tokio::test]
async fn a_stop_ends_the_persons_start_that_still_waits() {
    let gate = std::env::temp_dir().join(format!("acpmux-person-stop-{}", uuid::Uuid::now_v7()));
    let (hub, mut person) = gated_hub(&gate, &[]).await;
    hub.config.write().await.agent_start_timeout_ms = Some(300);
    let started = tokio::spawn(async move {
        person.request(method::SESSION_NEW, new_params("stopped", "gated")).await
    });
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while start_waits(&hub, "stopped") == 0 {
        assert!(std::time::Instant::now() < deadline, "the start never said it still waits");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let id = hub.resolve("stopped").unwrap().id.clone();
    let mut other = connect(&hub).await;
    other.request(method::MUX_KILL, json!({"sessionId": id})).await.unwrap();
    let ended = tokio::time::timeout(Duration::from_secs(20), started)
        .await
        .expect("the person's start outlived its stop")
        .unwrap();
    assert!(ended.is_err(), "{ended:?}");
}

/// A person's new chat never waits behind agents' starts: with four lanes' agents stuck in their
/// start, the person's chat on another harness starts at once.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_start_never_waits_behind_lanes_that_are_stuck_starting() {
    let gate = std::env::temp_dir().join(format!("acpmux-lanes-gate-{}", uuid::Uuid::now_v7()));
    let (hub, mut person) = gated_hub(&gate, &[]).await;
    let mut lanes = Vec::new();
    for i in 0..4 {
        let mut lane = agent_client(&hub);
        lanes.push(tokio::spawn(async move {
            lane.request(method::SESSION_NEW, new_params(&format!("lane-{i}"), "gated")).await
        }));
    }
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while (0..4).filter(|i| hub.resolve(&format!("lane-{i}")).is_ok()).count() < 4 {
        assert!(std::time::Instant::now() < deadline, "the lanes' chats were never created");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let began = std::time::Instant::now();
    let created = tokio::time::timeout(
        Duration::from_secs(20),
        person.request(method::SESSION_NEW, new_params("person-chat", "fake")),
    )
    .await
    .expect("the person's start waited behind the lanes")
    .expect("the person's start failed");
    assert!(created["sessionId"].is_string(), "{created}");
    assert!(lanes.iter().all(|l| !l.is_finished()), "a lane's start ended before its gate opened");
    eprintln!("person start beside 4 stuck lane starts: {:?}", began.elapsed());
    std::fs::write(&gate, b"").unwrap();
    for lane in lanes {
        let _ = tokio::time::timeout(Duration::from_secs(30), lane).await;
    }
    let _ = std::fs::remove_file(&gate);
}

/// The PR's load bench (not run by default): `LOAD_STARTS` starts of each kind at once on a host
/// under synthetic CPU load (`LOAD_BURNERS` busy loops, default 4 per CPU), with a 2 s
/// `agentStartTimeoutMs`. The agent connection's starts keep the deadline, as every start did
/// before; the person's wait. Prints how many failed and how long the person's took.
/// `cargo test -p acpmux --test hub_integration -- --ignored starts_under_load --nocapture`
#[tokio::test(flavor = "multi_thread", worker_threads = 8)]
#[ignore = "a load bench: run by hand"]
async fn starts_under_load() {
    let n: usize = std::env::var("LOAD_STARTS").ok().and_then(|v| v.parse().ok()).unwrap_or(24);
    let cpus = std::thread::available_parallelism().map_or(4, |n| n.get());
    let burners: usize =
        std::env::var("LOAD_BURNERS").ok().and_then(|v| v.parse().ok()).unwrap_or(4 * cpus);
    let gate = std::env::temp_dir().join(format!("acpmux-load-gate-{}", uuid::Uuid::now_v7()));
    std::fs::write(&gate, b"").unwrap();
    let (hub, _person) = gated_hub(&gate, &[]).await;
    hub.config.write().await.agent_start_timeout_ms = Some(2_000);
    // Our own busy loops, ended below by their handles.
    let mut load: Vec<std::process::Child> = (0..burners)
        .map(|_| {
            std::process::Command::new("sh")
                .args(["-c", "while :; do :; done"])
                .spawn()
                .expect("a busy loop")
        })
        .collect();
    tokio::time::sleep(Duration::from_secs(2)).await;
    let mut runs = Vec::new();
    for i in 0..n {
        for person in [true, false] {
            let mut c = if person { connect(&hub).await } else { agent_client(&hub) };
            let name = format!("{}-{i}", if person { "person" } else { "agent" });
            runs.push(tokio::spawn(async move {
                let began = std::time::Instant::now();
                let r = c.request(method::SESSION_NEW, new_params(&name, "fake")).await;
                (person, r.is_ok(), began.elapsed(), r.err())
            }));
        }
    }
    let mut person_ms = Vec::new();
    let (mut person_failed, mut agent_failed) = (0, 0);
    let mut agent_ms = Vec::new();
    for run in runs {
        let (person, ok, took, err) =
            tokio::time::timeout(Duration::from_secs(600), run).await.unwrap().unwrap();
        let ms = took.as_millis() as u64;
        match (person, ok) {
            (true, true) => person_ms.push(ms),
            (true, false) => {
                person_failed += 1;
                eprintln!("person start failed: {err:?}");
            }
            (false, true) => agent_ms.push(ms),
            (false, false) => agent_failed += 1,
        }
    }
    for child in &mut load {
        let _ = child.kill();
        let _ = child.wait();
    }
    let _ = std::fs::remove_file(&gate);
    let pct = |v: &mut Vec<u64>, p: usize| {
        v.sort_unstable();
        v.get((v.len().saturating_sub(1)) * p / 100).copied().unwrap_or(0)
    };
    eprintln!(
        "LOAD cpus={cpus} burners={burners} starts={n}/kind budget=2000ms | agent (as before): failed {agent_failed}/{n}, p50 {} ms max {} ms | person: failed {person_failed}/{n}, p50 {} ms max {} ms",
        pct(&mut agent_ms, 50),
        pct(&mut agent_ms, 100),
        pct(&mut person_ms, 50),
        pct(&mut person_ms, 100),
    );
    assert_eq!(person_failed, 0, "a person's start failed under load");
}
