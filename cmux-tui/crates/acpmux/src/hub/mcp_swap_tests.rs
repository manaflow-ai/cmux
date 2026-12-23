use super::*;

fn user() -> Map<String, Value> {
    json!({
        "slack": {"type": "http", "url": "http://127.0.0.1:47000/mcp/slack"},
        "github": {"type": "stdio", "command": "lane-gh-mcp", "args": []},
        "notes": {"type": "http", "url": "http://127.0.0.1:47000/mcp/notes"},
    })
    .as_object()
    .cloned()
    .unwrap()
}

fn row(name: &str, scope: &str, config: Value) -> Value {
    let transport = if config.get("command").is_some() { "stdio" } else { "http" };
    json!({"name": name, "status": "connected", "scope": scope, "transport": transport, "config": config})
}

#[test]
fn a_stdio_user_server_now_by_url_moves() {
    let status = json!({"mcpServers": [
        row("slack", "user", json!({"type": "stdio", "command": "python3", "args": ["/x/slack_mcp.py"]})),
        row("github", "user", json!({"type": "stdio", "command": "lane-gh-mcp", "args": []})),
    ]});
    let plan = plan(&status, &user(), &HashSet::new()).unwrap();
    assert_eq!(plan.servers.keys().collect::<Vec<_>>(), ["slack"]);
    assert_eq!(plan.servers["slack"]["url"], "http://127.0.0.1:47000/mcp/slack");
    assert_eq!(
        plan.moved,
        [("slack".to_owned(), "python3".to_owned(), vec!["/x/slack_mcp.py".to_owned()])]
    );
}

#[test]
fn servers_set_before_are_sent_again_and_acpmux_own_never() {
    // `notes` was swapped by an earlier pass (dynamic now); `cmux` is acpmux's own --mcp-config
    // server; a set leaving `notes` out would remove it, with its user copy not restored.
    let status = json!({"mcpServers": [
        row("notes", "dynamic", json!({"type": "http", "url": "http://127.0.0.1:47000/mcp/notes"})),
        row("cmux", "dynamic", json!({"type": "stdio", "command": "acpmux", "args": ["mcp"]})),
        row("slack", "user", json!({"type": "stdio", "command": "python3", "args": ["/x/slack_mcp.py"]})),
    ]});
    let mut u = user();
    u.insert("cmux".into(), json!({"type": "http", "url": "http://x/cmux"}));
    let own: HashSet<String> = ["cmux".to_owned()].into();
    let plan = plan(&status, &u, &own).unwrap();
    let mut names: Vec<_> = plan.servers.keys().cloned().collect();
    names.sort();
    assert_eq!(names, ["notes", "slack"]);
    assert_eq!(plan.moved.len(), 1);
}

#[test]
fn nothing_moves_when_nothing_changed() {
    let status = json!({"mcpServers": [
        row("notes", "dynamic", json!({"type": "http", "url": "http://127.0.0.1:47000/mcp/notes"})),
        row("github", "user", json!({"type": "stdio", "command": "lane-gh-mcp", "args": []})),
        // A user server already reached by URL is not stdio: nothing to end.
        row("slack", "user", json!({"type": "http", "url": "http://127.0.0.1:47000/mcp/slack"})),
    ]});
    assert_eq!(plan(&status, &user(), &HashSet::new()), None);
    assert_eq!(plan(&json!({}), &user(), &HashSet::new()), None);
}

#[test]
fn user_servers_reads_the_file_and_tolerates_a_bad_one() {
    let dir = tempfile::tempdir().unwrap();
    let good = dir.path().join("good.json");
    std::fs::write(&good, json!({"mcpServers": user()}).to_string()).unwrap();
    assert_eq!(user_servers(&good).len(), 3);
    let bad = dir.path().join("bad.json");
    std::fs::write(&bad, "{not json").unwrap();
    assert!(user_servers(&bad).is_empty());
    assert!(user_servers(&dir.path().join("missing.json")).is_empty());
}

#[cfg(target_os = "linux")]
#[test]
fn only_the_exact_shadowed_child_ends() {
    // This test process is the "harness": two children, one running the old server's argv.
    let mut keep = std::process::Command::new("sleep").arg("301").spawn().unwrap();
    let mut old = std::process::Command::new("sleep").arg("302").spawn().unwrap();
    let me = std::process::id();
    let ended = end_shadowed(me, &[vec!["sleep".to_owned(), "302".to_owned()]]);
    assert_eq!(ended, 1);
    assert!(old.wait().is_ok());
    assert!(keep.try_wait().unwrap().is_none(), "a child with other args keeps running");
    keep.kill().ok();
    keep.wait().ok();
}

#[tokio::test(start_paused = true)]
async fn mcp_swap_loop_parks_when_no_live_sessions_exist_and_wakes_on_live_session() {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let passes = Arc::new(AtomicUsize::new(0));
    let weak = Arc::downgrade(&hub);
    let looped = {
        let passes = passes.clone();
        tokio::spawn(async move {
            mcp_swap_loop_with(weak, SWEEP_EVERY, move |hub, seen| {
                let passes = passes.clone();
                async move {
                    passes.fetch_add(1, Ordering::SeqCst);
                    hub.swap_moved_servers(seen).await
                }
            })
            .await;
        })
    };

    // 0 live sessions: 5 sweep intervals pass with zero wakeups.
    tokio::time::sleep(SWEEP_EVERY * 5).await;
    assert_eq!(passes.load(Ordering::SeqCst), 0, "idle hub must not run mcp-swap sweeps");

    // Adding a live session wakes the loop immediately.
    let m: SessionMeta = serde_json::from_value(json!({
        "schema": META_SCHEMA,
        "id": "swap-live",
        "name": "swap-live",
        "harness": "fake",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1
    }))
    .unwrap();
    let _s = hub.insert_test_session(m);
    tokio::time::sleep(SWEEP_EVERY + std::time::Duration::from_secs(1)).await;
    assert!(passes.load(Ordering::SeqCst) >= 1, "live session must wake mcp-swap loop");

    // Removing the live session parks the loop back to zero wakeups.
    hub.remove_live_session_index("swap-live");
    tokio::time::sleep(SWEEP_EVERY * 2).await;
    let settled = passes.load(Ordering::SeqCst);
    tokio::time::sleep(SWEEP_EVERY * 5).await;
    assert_eq!(
        passes.load(Ordering::SeqCst),
        settled,
        "mcp-swap loop must park again once no live sessions remain"
    );

    hub.stop_idle_reaper();
    tokio::time::timeout(std::time::Duration::from_secs(1), looped)
        .await
        .expect("shutdown wakes and ends parked mcp-swap loop")
        .unwrap();
}
