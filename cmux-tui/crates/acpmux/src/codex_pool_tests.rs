use super::*;
use serde_json::json;

fn env(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
}

#[test]
fn split_env_keeps_the_chats_values_out_of_the_key() {
    let a = split_env(env(&[
        ("CODEX_HOME", "/h/.codex"),
        ("PATH", "/bin"),
        ("ACPMUX_SESSION_ID", "chat-a"),
        ("TMPDIR", "/tmp/a"),
        (THREAD_ENV, "ACPMUX_SESSION_ID,TMPDIR"),
    ]));
    let b = split_env(env(&[
        ("CODEX_HOME", "/h/.codex"),
        ("PATH", "/bin"),
        ("ACPMUX_SESSION_ID", "chat-b"),
        ("TMPDIR", "/tmp/b"),
        (THREAD_ENV, "ACPMUX_SESSION_ID,TMPDIR"),
    ]));
    assert_eq!(a.server, b.server);
    assert!(!a.server.contains_key(THREAD_ENV));
    assert_eq!(a.thread.get("ACPMUX_SESSION_ID").map(String::as_str), Some("chat-a"));
    let args = vec!["app-server".to_owned()];
    assert_eq!(key(501, "codex", &args, &a.server), key(501, "codex", &args, &b.server));
}

#[test]
fn another_login_or_config_is_another_server() {
    let args = vec!["app-server".to_owned()];
    let one = env(&[("CODEX_HOME", "/h/one")]);
    let two = env(&[("CODEX_HOME", "/h/two")]);
    assert_ne!(key(501, "codex", &args, &one), key(501, "codex", &args, &two));
    let other_args = vec!["app-server".to_owned(), "-c".to_owned(), "model=x".to_owned()];
    assert_ne!(key(501, "codex", &args, &one), key(501, "codex", &other_args, &one));
    assert_ne!(key(501, "codex", &args, &one), key(502, "codex", &args, &one));
}

#[test]
fn changed_names_are_the_ones_set_or_changed() {
    let before =
        vec![("A".to_owned(), Some("1".to_owned())), ("B".to_owned(), Some("2".to_owned()))];
    let after = vec![
        ("A".to_owned(), Some("1".to_owned())),
        ("B".to_owned(), Some("3".to_owned())),
        ("C".to_owned(), Some("4".to_owned())),
        ("D".to_owned(), None),
    ];
    assert_eq!(changed_names(&before, &after), vec!["B".to_owned(), "C".to_owned()]);
}

#[test]
fn socket_path_stays_short() {
    let short = socket_for(Path::new("/h/.acpmux"), 501, "abc");
    assert_eq!(short, PathBuf::from("/h/.acpmux/run/codex-pool/abc.sock"));
    let long = socket_for(Path::new(&"/x".repeat(60)), 501, "abc");
    assert_eq!(long, PathBuf::from("/tmp/acpmux-codex-pool-501/abc.sock"));
}

#[test]
fn thread_requests_carry_the_chats_env() {
    let thread_env = env(&[("ACPMUX_SESSION_ID", "chat-a"), ("TMPDIR", "/tmp/a")]);
    let mut f = Filter::default();
    let mut start = json!({"id": 3, "method": "thread/start", "params": {"cwd": "/w",
        "config": {"mcp_servers": {"cmux": {}}, "shell_environment_policy": {"set": {"TMPDIR": "/own"}}}}});
    f.from_client(&mut start, &thread_env);
    let set = &start["params"]["config"]["shell_environment_policy"]["set"];
    assert_eq!(set["ACPMUX_SESSION_ID"], "chat-a");
    // The request's own value wins.
    assert_eq!(set["TMPDIR"], "/own");
    assert!(start["params"]["config"]["mcp_servers"]["cmux"].is_object());
    let mut resume = json!({"id": 4, "method": "thread/resume", "params": {"threadId": "t1"}});
    f.from_client(&mut resume, &thread_env);
    assert_eq!(resume["params"]["config"]["shell_environment_policy"]["set"]["TMPDIR"], "/tmp/a");
    let mut turn = json!({"id": 5, "method": "turn/start", "params": {"threadId": "t1"}});
    f.from_client(&mut turn, &thread_env);
    assert!(turn["params"].get("config").is_none());
}

fn started(tid: &str, parent: Option<&str>) -> Value {
    json!({"method": "thread/started", "params": {"thread": {"id": tid, "parentThreadId": parent}}})
}

fn status(tid: &str) -> Value {
    json!({"method": "thread/status/changed", "params": {"threadId": tid, "status": {"type": "idle"}}})
}

#[test]
fn another_chats_threads_are_dropped() {
    let mut f = Filter::default();
    let none = BTreeMap::new();
    let mut start = json!({"id": 1, "method": "thread/start", "params": {}});
    f.from_client(&mut start, &none);
    // The server says the thread started before it answers: held, then passed on.
    assert!(f.from_server(started("mine", None)).is_empty());
    let out = f.from_server(json!({"id": 1, "result": {"thread": {"id": "mine"}}}));
    assert_eq!(out.len(), 2);
    assert_eq!(out[1]["method"], "thread/started");
    // Another chat's thread: dropped, its status changes too.
    assert!(f.from_server(started("theirs", None)).is_empty());
    assert!(f.from_server(status("theirs")).is_empty());
    assert_eq!(f.from_server(status("mine")).len(), 1);
    // A subagent of ours is ours.
    assert_eq!(f.from_server(started("sub", Some("mine"))).len(), 1);
    assert_eq!(f.from_server(status("sub")).len(), 1);
    // Items and turns reach only subscribers: passed on.
    let item = json!({"method": "item/completed", "params": {"threadId": "mine", "item": {}}});
    assert_eq!(f.from_server(item).len(), 1);
    // Global notices pass.
    let limits = json!({"method": "account/rateLimits/updated", "params": {}});
    assert_eq!(f.from_server(limits).len(), 1);
    // A broadcast about a thread never seen, with nothing of ours starting: dropped.
    assert!(f.from_server(status("older")).is_empty());
}

#[test]
fn a_held_start_of_another_chat_is_dropped_once_ours_answers() {
    let mut f = Filter::default();
    let mut start = json!({"id": "s", "method": "thread/start", "params": {}});
    f.from_client(&mut start, &BTreeMap::new());
    assert!(f.from_server(started("theirs", None)).is_empty());
    assert!(f.from_server(status("theirs")).is_empty());
    let out = f.from_server(json!({"id": "s", "result": {"thread": {"id": "mine"}}}));
    assert_eq!(out.len(), 1, "only the answer: {out:?}");
    assert!(f.from_server(status("theirs")).is_empty());
}

#[test]
fn server_requests_and_own_answers() {
    let mut f = Filter::default();
    let ask = json!({"id": 9, "method": "item/commandExecution/requestApproval", "params": {"threadId": "x"}});
    assert_eq!(f.from_server(ask).len(), 1);
    let own = json!({"id": format!("{OWN_ID}unsubscribe.0"), "result": {"status": "unsubscribed"}});
    assert!(f.from_server(own).is_empty());
    f.mine.insert("b".into());
    f.mine.insert("a".into());
    let unsub = f.unsubscribes();
    assert_eq!(unsub.len(), 2);
    assert_eq!(unsub[0]["method"], "thread/unsubscribe");
    assert_eq!(unsub[0]["params"]["threadId"], "a");
}

#[test]
fn the_switch_turns_it_off() {
    assert!(!wanted(&env(&[(SWITCH_ENV, "0")])));
}

#[cfg(unix)]
#[test]
fn only_a_codex_that_listens_on_a_socket_is_pooled() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let write = |name: &str, body: &str| {
        let p = dir.path().join(name);
        std::fs::write(&p, body).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    };
    let new =
        write("codex-new", "#!/bin/sh\necho '--listen <URL>  stdio://, unix://, unix://PATH'\n");
    let old = write("codex-old", "#!/bin/sh\necho '--listen <URL>  stdio://, ws://IP:PORT'\n");
    assert!(serves_unix(new.to_str().unwrap(), None));
    assert!(!serves_unix(old.to_str().unwrap(), None));
    let path = dir.path().to_str().unwrap();
    assert!(serves_unix("codex-new", Some(path)));
    assert!(!serves_unix("codex-missing", Some(path)));
}
