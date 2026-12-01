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

/// A sign-in failure on a harness evicts its pooled entries and supersedes pending prewarm hints,
/// so a retry after re-authenticating starts fresh instead of grabbing a stale process.
#[tokio::test]
async fn pool_evict_harness_supersedes_pending_hints() {
    let root = tempfile::tempdir().unwrap();
    let store = crate::store::LocalStore::new(root.path().join("sessions"), 64 * 1024).unwrap();
    let hub = Hub::new(crate::config::Config::default(), Box::new(store));
    hub.enable_agent_hosts();
    let before = hub.pool.hint_gen.load(Ordering::SeqCst);
    hub.pool_evict_harness("claude");
    assert_eq!(hub.pool.hint_gen.load(Ordering::SeqCst), before + 1);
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
