use super::*;
use crate::agent_credentials::AgentCredential;

#[tokio::test]
async fn saved_cloud_keys_and_claude_tokens_are_declined_before_the_pool_queues_a_start() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let hub = Hub::new(crate::config::Config::default(), Box::new(store));
    hub.enable_agent_hosts();
    assert!(hub.pool_enabled().await);

    for (harness, variable, value) in [
        ("claude", "ANTHROPIC_API_KEY", "fixture-key"),
        ("claude", "ANTHROPIC_AUTH_TOKEN", "sk-ant-oat-fixture"),
        ("claude", "CLAUDE_CODE_OAUTH_TOKEN", "sk-ant-oat-fixture"),
        ("codex", "OPENAI_API_KEY", "fixture-key"),
        ("gemini", "GEMINI_API_KEY", "fixture-key"),
        ("gemini", "GOOGLE_API_KEY", "fixture-key"),
        ("grok", "XAI_API_KEY", "fixture-key"),
    ] {
        let credential = AgentCredential::parse(&json!({"env":{(variable):value}})).unwrap();
        let request = PrewarmRequest {
            harness: Some(harness.to_owned()),
            cwd: Some(root.path().to_path_buf()),
            shape: PrewarmShape { credential: Some(credential), ..Default::default() },
            ..Default::default()
        };
        let reply = hub.prewarm(request).await.unwrap();
        assert_eq!(reply, json!({"accepted": false}), "{variable}");
    }
}

/// A Claude token naming its owner's connection binding is warmed: a withdrawal of the binding
/// reaches the entry (`pool_withdraw_bindings`), so a saved-token Cloud start no longer always
/// runs its harness's `session/new` cold.
#[tokio::test]
async fn a_bound_claude_token_is_accepted_and_its_withdrawal_supersedes_the_hint() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let hub = Hub::new(crate::config::Config::default(), Box::new(store));
    hub.enable_agent_hosts();
    let binding = format!("claude-token:{}", "a".repeat(64));
    for variable in ["ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN"] {
        let credential = AgentCredential::parse(
            &json!({"env":{(variable):"sk-ant-oat-fixture"},"connection":binding}),
        )
        .unwrap();
        assert_eq!(credential.connection(), Some(binding.as_str()));
        let request = PrewarmRequest {
            harness: Some("claude".to_owned()),
            cwd: Some(root.path().to_path_buf()),
            shape: PrewarmShape { credential: Some(credential), ..Default::default() },
            ..Default::default()
        };
        let reply = hub.prewarm(request).await.unwrap();
        assert_eq!(reply, json!({"accepted": true}), "{variable}");
        // The hint is still in its debounce: the withdrawal supersedes it, so it never starts.
        let before = hub.pool.hint_gen.load(Ordering::SeqCst);
        hub.pool_withdraw_bindings(&[binding.as_str()].into_iter().collect());
        assert_eq!(hub.pool.hint_gen.load(Ordering::SeqCst), before + 1);
    }
}

/// A sign-in failure on a harness evicts its pooled entries and advances only that harness's
/// invalidation epoch, leaving unrelated harnesses' pooled entries and debounced prewarms alone,
/// and stopping an in-flight prewarm that passed debounce before the eviction.
#[tokio::test]
async fn pool_evict_harness_drops_only_that_harness_and_blocks_in_flight_starts() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.pool.debounce_ms = 5_000;
    let hub = Hub::new(cfg, Box::new(store));
    hub.enable_agent_hosts();

    let claude_key = PoolKey { harness: "claude".into(), ..super::key_tests::key("a") };
    let codex_key = PoolKey { harness: "codex".into(), ..super::key_tests::key("b") };
    {
        let mut pool = lock(&hub.pool.pool);
        assert!(pool.want(Role::Hinted, claude_key.clone(), Duration::ZERO).start.is_some());
        assert!(pool.want(Role::Hinted, codex_key.clone(), Duration::ZERO).start.is_some());
    }
    let hint_before = hub.pool.hint_gen.load(Ordering::SeqCst);
    let claude_epoch_before = hub.pool_harness_gen("claude");
    let codex_epoch_before = hub.pool_harness_gen("codex");

    hub.pool_evict_harness("claude");

    assert_eq!(
        hub.pool.hint_gen.load(Ordering::SeqCst),
        hint_before,
        "evicting one harness must not cancel other harnesses' debounced hints"
    );
    assert_eq!(hub.pool_harness_gen("claude"), claude_epoch_before + 1);
    assert_eq!(hub.pool_harness_gen("codex"), codex_epoch_before);

    let remaining: Vec<String> =
        lock(&hub.pool.pool).view().into_iter().map(|v| v.key.harness).collect();
    assert_eq!(remaining, vec!["codex".to_owned()]);

    // A prewarm task that finished `pool_spec_in` before the eviction must not re-insert into
    // the pool when it reaches `pool_want_checked` with its stale epoch.
    let spawn: HarnessProfile =
        serde_json::from_value(json!({"kind": "claude-stdio", "argv": ["claude"]})).unwrap();
    let draft = super::super::resolve::draft_meta(super::super::resolve::Draft {
        id: String::new(),
        agent: "claude",
        profile: &spawn,
        family: "claude",
        preset: None,
        model_request: None,
        cwd: PathBuf::from("/a"),
        agent_session_id: None,
        policy: None,
        remote: false,
    });
    let stale_spec = PoolSpec {
        pi_context: None,
        key: claude_key,
        spawn,
        draft,
        answer: crate::agent_tools::CodexAnswer::default(),
    };
    assert!(
        !hub.pool_want_checked(Role::Hinted, stale_spec, Some(claude_epoch_before), false, None)
            .await,
        "stale prewarm must be dropped instead of re-warming an evicted harness"
    );
    let after: Vec<String> =
        lock(&hub.pool.pool).view().into_iter().map(|v| v.key.harness).collect();
    assert_eq!(after, vec!["codex".to_owned()]);
}

/// Starting the Ollama harness starts Ollama, so nothing prewarms it in the background.
#[tokio::test]
async fn ollama_is_never_prewarmed() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let hub = Hub::new(crate::config::Config::default(), Box::new(store));
    hub.enable_agent_hosts();
    let spawn: HarnessProfile = serde_json::from_value(
        json!({"argv": ["cmux-tui", "acp", "ollama-agent", "--", "opencode", "acp"]}),
    )
    .unwrap();
    let draft = super::super::resolve::draft_meta(super::super::resolve::Draft {
        id: String::new(),
        agent: "ollama",
        profile: &spawn,
        family: "ollama",
        preset: None,
        model_request: None,
        cwd: PathBuf::from("/a"),
        agent_session_id: None,
        policy: None,
        remote: false,
    });
    let key = PoolKey { harness: "ollama".into(), ..super::key_tests::key("a") };
    let answer = crate::agent_tools::CodexAnswer::default();
    let spec = PoolSpec { pi_context: None, key, spawn, draft, answer };
    assert!(!hub.pool_want_checked(Role::Spare, spec, None, true, None).await);
    assert!(lock(&hub.pool.pool).view().is_empty());
}

/// An immediate prewarm (`immediate: true`, sent by `agent-session-prewarm` for a committed Cloud
/// start) skips `pool.debounce_ms` so the following `agent-session-start` sees the warming entry
/// instead of missing the pool.
#[tokio::test]
async fn immediate_prewarm_skips_pool_debounce() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.pool.debounce_ms = 5_000;
    let hub = Hub::new(cfg, Box::new(store));
    hub.enable_agent_hosts();
    let started = std::time::Instant::now();
    let request = PrewarmRequest {
        harness: Some("nonexistent-harness-for-debounce-test".to_owned()),
        cwd: Some(root.path().to_path_buf()),
        wait: true,
        immediate: true,
        ..Default::default()
    };
    let result = hub.prewarm(request).await;
    assert!(
        result.is_err(),
        "unknown harness should fail immediately without waiting for debounce"
    );
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "immediate prewarm waited for debounce_ms: {:?}",
        started.elapsed()
    );
}

/// A `session/new` claim waiting on a warming entry is counted for its key while it waits, and
/// its arrival wakes a pooled Claude Code's warm call (`start.rs` `warm_claude`), so the claim
/// never waits on that call's API round trip (run 46309451110: warm `session_new` 7532 ms).
#[tokio::test]
async fn a_claim_waiting_on_a_warming_entry_is_seen_by_its_warm_call() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let hub = Hub::new(crate::config::Config::default(), Box::new(store));
    let (a, b) = (super::key_tests::key("a"), super::key_tests::key("b"));
    assert!(!hub.pool_claim_waits(&a));
    let arrived = hub.pool.claim_arrived.notified();
    {
        let _one = hub.pool_claim_waiting(&a);
        let _two = hub.pool_claim_waiting(&a);
        assert!(hub.pool_claim_waits(&a));
        assert!(!hub.pool_claim_waits(&b), "another key's warm call is not cut short");
        tokio::time::timeout(Duration::from_secs(1), arrived)
            .await
            .expect("a claim wakes the warm call");
        drop(_one);
        assert!(hub.pool_claim_waits(&a), "a second claim still waits");
    }
    assert!(!hub.pool_claim_waits(&a));
    assert!(lock(&hub.pool.claim_waits).is_empty());
}

#[tokio::test]
async fn pi_spares_match_the_folder_instructions_loaded_at_session_start() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let hub = Hub::new(crate::config::Config::default(), Box::new(store));
    let profile: HarnessProfile = serde_json::from_value(json!({"argv":["pi-acp"]})).unwrap();
    let draft = super::super::resolve::draft_meta(super::super::resolve::Draft {
        id: String::new(),
        agent: "pi",
        profile: &profile,
        family: "pi",
        preset: None,
        model_request: None,
        cwd: root.path().to_owned(),
        agent_session_id: None,
        policy: None,
        remote: false,
    });
    let env = Default::default();
    let spec = || hub.pool_spec_for(&draft, &profile, &env, None);
    let before = spec().await.unwrap().key;
    let file = root.path().join("AGENTS.md");
    let prefix = "a".repeat(48_000);
    std::fs::write(&file, format!("{prefix}1")).unwrap();
    let warmed = spec().await.unwrap();
    let first = warmed.key.clone();
    assert!(warmed.context_current().await);
    assert_ne!(before, first, "a new instruction file needs a new Pi process");
    assert_eq!(first, spec().await.unwrap().key);
    std::fs::rename(&file, root.path().join("original")).unwrap();
    assert!(!warmed.context_current().await);
    std::fs::write(&file, format!("{prefix}1")).unwrap();
    assert!(!warmed.context_current().await);
    assert_ne!(first, spec().await.unwrap().key, "replaced file during startup");
    let first = spec().await.unwrap().key;
    std::fs::write(&file, format!("{prefix}2")).unwrap();
    assert_ne!(first, spec().await.unwrap().key, "same size edit beyond the fallback cap");
    let personal = root.path().join("AGENTS.override.md");
    std::fs::write(&personal, "personal rules").unwrap();
    let overridden = spec().await.unwrap().key;
    assert_ne!(first, overridden);
    std::fs::remove_file(&file).unwrap();
    assert_eq!(overridden, spec().await.unwrap().key);
    std::fs::remove_file(&personal).unwrap();
    assert_eq!(before, spec().await.unwrap().key);
    std::os::unix::fs::symlink("missing", &file).unwrap();
    assert!(spec().await.is_err(), "a linked file cannot prove it is the same folder");
}

#[tokio::test]
async fn pi_release_uses_the_original_folder_after_it_becomes_unpoolable() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let cfg = serde_json::from_value(json!({"harnesses":{"pi":{"argv":["pi-acp"]}}})).unwrap();
    let hub = Hub::new(cfg, Box::new(store));
    let cwd = root.path().to_path_buf();
    let key = hub.pool_spec(Some("pi".into()), None, cwd.clone()).await.unwrap().key;
    assert!(lock(&hub.pool.pool).want(Role::Hinted, key, Duration::ZERO).start.is_some());
    std::os::unix::fs::symlink("gone", cwd.join("AGENTS.md")).unwrap();
    let release = hub
        .pool_release(PrewarmRequest {
            harness: Some("pi".into()),
            cwd: Some(cwd),
            ..Default::default()
        })
        .await;
    assert_eq!(release["released"], 1, "{release}");
    assert!(lock(&hub.pool.pool).view().is_empty());
}

// Occupy the sole blocking thread so the real filesystem read suspends
// deterministically. Cancelling session/new there must leave the ready
// entry owned by the pool, including after waiting for a warm start.
#[test]
fn cancelling_a_pi_context_check_keeps_the_spare_tracked() {
    let rt = tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        let root = tempfile::tempdir().unwrap();
        let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
        let cfg = serde_json::from_value(json!({"harnesses":{"pi":{"argv":["pi-acp"]}}})).unwrap();
        let hub = Hub::new(cfg, Box::new(store));
        let cwd = root.path().to_path_buf();
        let spec = hub.pool_spec(Some("pi".into()), None, cwd.clone()).await.unwrap();
        let mut pool = policy::Pool::new(Duration::from_secs(30));
        let gen_id = pool.want(Role::Hinted, spec.key.clone(), Duration::ZERO).start.unwrap();
        let Take::Warming(mut wait) = pool.take(&spec.key) else { panic!("expected warm start") };
        assert!(pool.complete(&spec.key, gen_id, 42, Duration::ZERO).is_none());
        wait.changed().await.unwrap();
        let (go, gate) = std::sync::mpsc::channel::<()>();
        let (started, ready) = tokio::sync::oneshot::channel();
        let occupied = tokio::task::spawn_blocking(move || {
            let _ = started.send(());
            let _ = gate.recv();
        });
        ready.await.unwrap();
        {
            let claim = spec.take_if_current(|| pool.take(&spec.key));
            tokio::pin!(claim);
            assert!(futures_util::poll!(claim.as_mut()).is_pending());
        }
        drop(go);
        occupied.await.unwrap();
        assert_eq!(pool.ready_mut().count(), 1, "the cancelled claim lost a live host");
        std::fs::write(cwd.join("AGENTS.md"), "changed").unwrap();
        assert!(spec.take_if_current(|| pool.take(&spec.key)).await.is_none());
        assert!(matches!(pool.take(&spec.key), Take::Ready(42)));
    });
}

#[tokio::test]
async fn pi_first_message_after_a_cold_claim_uses_the_current_folder() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let hub = Hub::new(crate::config::Config::default(), Box::new(store));
    let profile: HarnessProfile = serde_json::from_value(json!({"argv":["pi-acp"]})).unwrap();
    let mut draft = super::super::resolve::draft_meta(super::super::resolve::Draft {
        id: String::new(),
        agent: "pi",
        profile: &profile,
        family: "pi",
        preset: None,
        model_request: None,
        cwd: root.path().to_owned(),
        agent_session_id: None,
        policy: None,
        remote: false,
    });

    hub.enable_agent_hosts();
    let native = root.path().join("AGENTS.md");
    std::fs::write(root.path().join("GEMINI.md"), "fallback-once").unwrap();
    for present in [true, false] {
        draft.cmux_context = Some(crate::context_inventory::snapshot_session(
            &draft,
            &crate::config::Config::default(),
        ));
        let env = Default::default();
        let key = hub.pool_spec_for(&draft, &profile, &env, None).await.unwrap().key;
        let generation =
            lock(&hub.pool.pool).want(Role::Hinted, key.clone(), Duration::ZERO).start.unwrap();
        let mut missed = None;
        let mut asked = None;
        let arrived = hub.pool.claim_arrived.notified();
        let change = async {
            arrived.await;
            assert!(hub.pool_claim_waits(&key));
            if present {
                std::fs::write(&native, "pi loads me").unwrap();
            } else {
                std::fs::remove_file(&native).unwrap();
            }
            lock(&hub.pool.pool).failed(&key, generation);
        };
        let claim = hub.pool_claim(&mut draft, &profile, &env, None, &mut asked, &mut missed);
        let (taken, ()) =
            tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(claim, change) })
                .await
                .unwrap();
        assert!(taken.is_none());
        assert_eq!(missed.as_deref(), Some("folder_context_changed"));
        let mut blocks = Vec::new();
        crate::context_inventory::append_snapshot(draft.cmux_context.as_deref(), &mut blocks);
        assert_eq!(
            serde_json::to_string(&blocks).unwrap().matches("fallback-once").count(),
            usize::from(!present),
            "native presence at cold start: {present}, miss: {missed:?}"
        );
    }
}

#[tokio::test]
async fn releasing_the_preparing_pi_hint_before_registration_is_final() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let cfg = serde_json::from_value(json!({"harnesses":{"pi":{"argv":["pi-acp"]}}})).unwrap();
    let hub = Hub::new(cfg, Box::new(store));
    hub.enable_agent_hosts();
    hub.begin_startup(false);
    let req = PrewarmRequest {
        harness: Some("pi".into()),
        cwd: Some(root.path().to_path_buf()),
        immediate: true,
        wait: true,
        ..Default::default()
    };
    let receivers = hub.startup_ready.receiver_count();
    let release = async {
        while hub.startup_ready.receiver_count() == receivers {
            tokio::task::yield_now().await;
        }
        let before = hub.pool.hint_gen.load(Ordering::SeqCst);
        hub.pool_release(PrewarmRequest { cwd: Some(root.path().join("other")), ..req.clone() })
            .await;
        assert_eq!(
            hub.pool.hint_gen.load(Ordering::SeqCst),
            before,
            "a different folder cannot withdraw this hint"
        );
        let reply = hub.pool_release(req.clone()).await;
        assert_eq!(reply["released"], 0);
        hub.startup_ready.send_replace(true);
    };
    let prepare = hub.prewarm(req.clone());
    let (reply, ()) =
        tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(prepare, release) })
            .await
            .unwrap();
    let reply = reply.unwrap();
    assert_eq!(reply["superseded"], true, "{reply}");
    assert!(lock(&hub.pool.pool).view().is_empty());
}
