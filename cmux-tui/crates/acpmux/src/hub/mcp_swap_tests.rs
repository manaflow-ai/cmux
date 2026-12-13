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
