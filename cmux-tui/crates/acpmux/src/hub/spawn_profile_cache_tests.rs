use super::*;
use crate::hub::NewRequest;
use crate::routes;
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, OnceLock};

/// Serializes tests in this module that mutate the process-wide `routes::epoch()` against tests
/// that assert exact `ReadProfileCache::builds()` counts.
fn routes_epoch_lock() -> &'static tokio::sync::RwLock<()> {
    static LOCK: OnceLock<tokio::sync::RwLock<()>> = OnceLock::new();
    LOCK.get_or_init(|| tokio::sync::RwLock::new(()))
}

fn test_hub(root: &Path) -> (Arc<Hub>, HarnessProfile) {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut config: crate::config::Config = serde_json::from_value(json!({
        "store": {"mode": "memory"},
        "harnesses": {
            "antigravity": {
                "argv": ["python3", fake],
                "family": "antigravity",
                "env": {"TEST_HARNESS_MARKER": "v1"}
            }
        },
        "defaultHarness": "antigravity",
    }))
    .unwrap();
    config.path = Some(root.join("config.json"));
    config.profile_sources = crate::config::ProfileSources::none();
    config.profile_sources.cmux_json = Some(root.join("cmux.json"));
    let profile = config.harnesses["antigravity"].clone();
    let store = crate::store::open(&config.store, root).unwrap();
    (Hub::new(config, store), profile)
}

async fn make_session(hub: &Arc<Hub>, root: &Path, name: &str) -> Arc<Session> {
    let req = NewRequest {
        harness: Some("antigravity".into()),
        cwd: Some(root.to_path_buf()),
        name: Some(name.into()),
        ..Default::default()
    };
    hub.new_session(req).await.unwrap()
}

#[tokio::test]
async fn read_profile_for_launch_env_and_antigravity_homes_hit_cache() {
    let _epoch_guard = routes_epoch_lock().read().await;
    let epoch_before = crate::routes::epoch();
    let root = tempfile::tempdir().unwrap();
    let (hub, profile) = test_hub(root.path());
    let session = make_session(&hub, root.path(), "ag-cache-hit").await;
    let meta = session.meta();
    let defaults = BTreeMap::new();

    let first = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    assert_eq!(hub.read_profile_cache.builds(), 1);

    // Repeated calls via read_profile_for, launch_env, and antigravity_homes_for all reuse the
    // cached projection instead of re-running spawn_profile_read.
    for _ in 0..5 {
        let again = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
        assert_eq!(again, first);
    }
    for _ in 0..5 {
        let (_is_claude, env) = hub.launch_env(&meta).await.unwrap();
        assert_eq!(env.get("TEST_HARNESS_MARKER").map(String::as_str), Some("v1"));
    }
    for _ in 0..5 {
        let homes = hub.antigravity_homes_for(&session).await;
        assert!(!homes.is_empty());
    }
    let epoch_bumps = crate::routes::epoch().saturating_sub(epoch_before);
    assert!(
        hub.read_profile_cache.builds() <= 1 + epoch_bumps,
        "repeated read_profile_for / launch_env / antigravity_homes_for must build once (builds={}, epoch_bumps={epoch_bumps})",
        hub.read_profile_cache.builds()
    );
}

#[tokio::test]
async fn read_profile_cache_invalidates_on_session_env_route_epoch_and_forget() {
    let _epoch_guard = routes_epoch_lock().write().await;
    let root = tempfile::tempdir().unwrap();
    let (hub, profile) = test_hub(root.path());
    let session = make_session(&hub, root.path(), "ag-cache-inval").await;
    let mut meta = session.meta();
    let defaults = BTreeMap::new();

    let p1 = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    assert_eq!(hub.read_profile_cache.builds(), 1);
    assert_eq!(p1.env.get("CUSTOM_KEY"), None);

    // 1. Session env change invalidates immediately.
    meta.session_env.insert("CUSTOM_KEY".into(), "alpha".into());
    let p2 = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    assert_eq!(hub.read_profile_cache.builds(), 2);
    assert_eq!(p2.env.get("CUSTOM_KEY").map(String::as_str), Some("alpha"));

    // 2. Route binding change invalidates immediately via routes::epoch() / StateStamp.
    let (routes_dir, state_dir) = routes::places(&*hub.config.read().await);
    let route = serde_json::from_value(json!({
        "kind": "direct-subscription",
        "families": ["antigravity"]
    }))
    .unwrap();
    routes::add(routes_dir.as_deref(), "ag-route-1", &route, false).unwrap();
    routes::set_binding(&state_dir, &format!("chat:{}", meta.id), Some("ag-route-1")).unwrap();
    let p3 = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    assert_eq!(hub.read_profile_cache.builds(), 3);
    assert_eq!(p3.env.get(crate::routes::NAME_KEY).map(String::as_str), Some("ag-route-1"));

    // 3. Explicit Hub epoch bump (catalog reload / settings watch) invalidates immediately.
    hub.bump_read_profile_epoch();
    let _ = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    assert_eq!(hub.read_profile_cache.builds(), 4);

    // 4. Forgetting the session drops its cache entry (close / eviction path).
    hub.forget_read_profile(&meta.id);
    assert_eq!(hub.read_profile_cache.len(), 0);
    let _ = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    assert_eq!(hub.read_profile_cache.builds(), 5);
}

#[tokio::test]
async fn read_profile_cache_stays_bounded_to_max_entries() {
    let root = tempfile::tempdir().unwrap();
    let (hub, profile) = test_hub(root.path());
    let base = make_session(&hub, root.path(), "ag-bound").await.meta();
    let defaults = BTreeMap::new();

    for i in 0..(super::MAX_READ_PROFILE_ENTRIES + 25) {
        let mut meta = base.clone();
        meta.id = format!("bounded-session-{i}");
        let _ = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    }
    let len = hub.read_profile_cache.len();
    assert_eq!(len, super::MAX_READ_PROFILE_ENTRIES);
}

#[derive(Clone, Default)]
struct BufWriter(Arc<Mutex<Vec<u8>>>);

impl std::io::Write for BufWriter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[tokio::test(flavor = "current_thread")]
async fn read_profile_for_does_not_spam_info_log_while_spawn_profile_for_still_logs() {
    let root = tempfile::tempdir().unwrap();
    let (hub, profile) = test_hub(root.path());
    let session = make_session(&hub, root.path(), "ag-log-gate").await;
    let meta = session.meta();
    let defaults = BTreeMap::new();

    let buf = BufWriter::default();
    let writer = buf.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_max_level(tracing::Level::INFO)
        .with_ansi(false)
        .with_writer(move || writer.clone())
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);

    // Read-only projection (`preparing_launch == false`): must NOT emit the INFO launch line.
    let _ = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    let after_read = String::from_utf8_lossy(&buf.0.lock().unwrap()).into_owned();
    assert!(
        !after_read.contains("agent launches with no delivered credential"),
        "read_profile_for must not log launch INFO line, got: {after_read}"
    );

    // Actual launch preparation (`preparing_launch == true`): preserves the INFO line.
    let _ = hub.spawn_profile_for(&meta, &profile, &defaults).await.unwrap();
    let after_spawn = String::from_utf8_lossy(&buf.0.lock().unwrap()).into_owned();
    assert!(
        after_spawn.contains("agent launches with no delivered credential"),
        "spawn_profile_for must keep the INFO launch line, got: {after_spawn}"
    );
}

#[tokio::test]
async fn antigravity_homes_for_uses_recorded_launch_env_without_profile_projection() {
    let root = tempfile::tempdir().unwrap();
    let isolated_home = tempfile::tempdir().unwrap();
    let (hub, _profile) = test_hub(root.path());
    let session = make_session(&hub, root.path(), "ag-launched-fastpath").await;

    // Live session with isolated HOME in recorded launch_env: resolves directly without building
    // any read-only profile projection.
    *session.launch_env.lock().unwrap() =
        Some(BTreeMap::from([("HOME".into(), isolated_home.path().display().to_string())]));
    let expected = isolated_home.path().join(".gemini/antigravity-cli");
    for _ in 0..5 {
        let homes = hub.antigravity_homes_for(&session).await;
        assert_eq!(homes.first(), Some(&expected));
        let sync_homes = hub.antigravity_homes_for_sync(&session);
        assert_eq!(sync_homes.first(), Some(&expected));
    }
    assert_eq!(
        hub.read_profile_cache.builds(),
        0,
        "antigravity_homes_for must use session.launch_env without building a profile projection"
    );

    // Live session launched with no isolated HOME: still resolves directly from launch_env.
    *session.launch_env.lock().unwrap() = Some(BTreeMap::new());
    let homes = hub.antigravity_homes_for(&session).await;
    assert_eq!(homes, vec![hub.harness_homes().antigravity]);
    assert_eq!(
        hub.read_profile_cache.builds(),
        0,
        "launched session with empty launch_env must not fall back to read_profile_for"
    );
}

#[tokio::test(flavor = "current_thread")]
async fn bg_env_and_legacy_stale_do_not_emit_launch_info_log_and_reuse_cache() {
    let _epoch_guard = routes_epoch_lock().read().await;
    let root = tempfile::tempdir().unwrap();
    let (hub, profile) = test_hub(root.path());
    let session = make_session(&hub, root.path(), "ag-non-launch").await;
    let mut meta = session.meta();
    meta.spawn_argv = Some(profile.argv.clone());
    let defaults = BTreeMap::new();

    let buf = BufWriter::default();
    let writer = buf.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_max_level(tracing::Level::INFO)
        .with_ansi(false)
        .with_writer(move || writer.clone())
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);

    let epoch_before = crate::routes::epoch();
    let _ = hub.bg_env(&session, &meta).await.unwrap();
    let _ = hub.bg_env(&session, &meta).await.unwrap();
    let stale = hub.legacy_stale(&profile, &meta, &defaults).await;
    assert!(stale.is_some());
    let epoch_bumps = crate::routes::epoch().saturating_sub(epoch_before);
    assert!(
        hub.read_profile_cache.builds() <= 1 + epoch_bumps,
        "bg_env and legacy_stale must share ReadProfileCache (builds={}, epoch_bumps={epoch_bumps})",
        hub.read_profile_cache.builds()
    );

    let logged = String::from_utf8_lossy(&buf.0.lock().unwrap()).into_owned();
    assert!(
        !logged.contains("agent launches with no delivered credential"),
        "non-launch callers bg_env / legacy_stale must not emit launch INFO line, got: {logged}"
    );
}

#[tokio::test]
async fn read_profile_cache_invalidates_on_claude_token_recovery_change() {
    let _epoch_guard = routes_epoch_lock().read().await;
    let root = tempfile::tempdir().unwrap();
    let (hub, profile) = test_hub(root.path());
    let session = make_session(&hub, root.path(), "ag-recovery-inval").await;
    let mut meta = session.meta();
    let defaults = BTreeMap::new();

    let _ = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    assert_eq!(hub.read_profile_cache.builds(), 1);

    // Switching to MachineLogin on a non-Claude harness must miss the cache and fail the route
    // gate instead of returning the stale cached Ok profile.
    meta.claude_token_recovery = Some(crate::store::ClaudeTokenRecovery::MachineLogin);
    let err = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("gate")).and_then(|g| g.as_str()),
        Some("claude.login.not_claude_launch"),
        "MachineLogin must bypass the stale cached profile and evaluate launch requirements"
    );

    // Switching to Rejected misses the cache and rebuilds once.
    meta.claude_token_recovery = Some(crate::store::ClaudeTokenRecovery::LegacyRejected);
    let _ = hub.read_profile_for(&meta, &profile, &defaults).await.unwrap();
    assert_eq!(
        hub.read_profile_cache.builds(),
        2,
        "claude_token_recovery change must invalidate ReadProfileCache immediately"
    );
}
