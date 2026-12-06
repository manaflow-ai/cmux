use super::super::{Spec, new_pool, specs};
use super::*;

/// A fake MCP server: each answer carries its pid, the method, how many requests it saw and
/// the env `WHO`; `initialize` must come first, as a real server wants it.
const SERVER: &str = r#"
import sys, json, os
seen = 0
init = False
for l in sys.stdin:
    m = json.loads(l)
    if "method" not in m or "id" not in m:
        continue
    seen += 1
    if m["method"] == "initialize":
        init = True
    elif not init:
        print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32002, "message": "not initialized"}}), flush=True)
        continue
    if m["method"] == "tools/call":
        tok = m.get("params", {}).get("_meta", {}).get("progressToken")
        if tok is not None:
            print(json.dumps({"jsonrpc": "2.0", "method": "notifications/progress", "params": {"progressToken": tok, "progress": 1}}), flush=True)
    r = {"pid": os.getpid(), "m": m["method"], "seen": seen, "who": os.environ.get("WHO"), "cwd": os.getcwd()}
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
"#;

fn spec() -> Spec {
    Spec { command: "python3".into(), args: vec!["-c".into(), SERVER.into()], ..Default::default() }
}

fn req(id: Value, method: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": method, "params": {}})
}

async fn ask(pool: &Arc<Pool>, session: &str, key: &str, m: Value) -> Value {
    let none = |_: Value| {};
    tokio::time::timeout(Duration::from_secs(20), call_on(pool, session, key, m, &none))
        .await
        .expect("answered in time")
        .expect("a request is answered")
}

#[tokio::test]
async fn sessions_share_one_server_and_lists_come_from_the_pool() {
    let dir = tempfile::tempdir().unwrap();
    let spec = spec();
    let key = spec.key();
    specs().lock().unwrap().insert(key.clone(), spec);
    let pool = new_pool(dir.path());
    let mut pids = Vec::new();
    for n in 0..5 {
        let session = format!("s{n}");
        let init = ask(&pool, &session, &key, req(json!(n), "initialize")).await;
        assert_eq!(init["id"], n, "each chat gets its own id back");
        let list = ask(&pool, &session, &key, req(json!("l"), "tools/list")).await;
        assert_eq!(list["id"], "l");
        // The server saw one initialize and one tools/list, whatever the number of chats.
        assert_eq!(
            list["result"]["seen"], 2,
            "chat {n}: list answered by the pool after the first"
        );
        let ping = ask(&pool, &session, &key, req(json!(9), "ping")).await;
        assert_eq!(ping["result"], json!({}));
        let call = ask(&pool, &session, &key, req(json!(n + 100), "tools/call")).await;
        assert_eq!(call["id"], n + 100);
        pids.push(call["result"]["pid"].clone());
    }
    pids.dedup();
    assert_eq!(pids.len(), 1, "one server for every chat");
    let sh = super::super::shared(&pool, &key).await.unwrap();
    assert!(sh.lock().clients.is_empty(), "an HTTP chat holds no client between requests");
    assert!(sh.lock().order.is_empty(), "never asked a request of the server's");
}

#[tokio::test]
async fn a_restarted_server_hears_the_chat_initialize_again() {
    let dir = tempfile::tempdir().unwrap();
    let spec = spec();
    let key = spec.key();
    specs().lock().unwrap().insert(key.clone(), spec);
    let pool = new_pool(dir.path());
    ask(&pool, "r1", &key, req(json!(1), "initialize")).await;
    let first = ask(&pool, "r1", &key, req(json!(2), "tools/call")).await;
    // The server goes away (an idle stop, a crash).
    let sh = super::super::shared(&pool, &key).await.unwrap();
    let child = {
        let mut st = sh.lock();
        st.generation += 1;
        st.to_server = None;
        st.child.take()
    };
    reap(child).await;
    let again = ask(&pool, "r1", &key, req(json!(3), "tools/call")).await;
    assert!(again.get("error").is_none(), "replayed initialize first: {again}");
    assert_ne!(again["result"]["pid"], first["result"]["pid"], "a new server");
    // And a chat the hub never saw initialize (it did with the daemon before) still works.
    let fresh = ask(&pool, "never-initialized", &key, req(json!(4), "tools/call")).await;
    assert!(fresh.get("error").is_none(), "{fresh}");
}

#[tokio::test]
async fn a_per_call_server_runs_each_call_with_the_chat_env_and_folder() {
    let dir = tempfile::tempdir().unwrap();
    let spec = spec();
    let key = spec.key();
    specs().lock().unwrap().insert(key.clone(), spec);
    let pool = new_pool(dir.path());
    let folder = dir.path().canonicalize().unwrap();
    for who in ["alice", "bob"] {
        let env = BTreeMap::from([("WHO".to_owned(), who.to_owned())]);
        seat(who, &key, Some((env, Some(folder.clone()))));
    }
    ask(&pool, "alice", &key, req(json!(0), "initialize")).await;
    let list = ask(&pool, "alice", &key, req(json!(1), "tools/list")).await;
    let a = ask(&pool, "alice", &key, req(json!(2), "tools/call")).await;
    let b = ask(&pool, "bob", &key, req(json!(3), "tools/call")).await;
    assert_eq!(a["id"], 2);
    assert_eq!(a["result"]["who"], "alice");
    assert_eq!(b["result"]["who"], "bob");
    assert_eq!(a["result"]["cwd"], folder.to_string_lossy().as_ref());
    assert_ne!(a["result"]["pid"], b["result"]["pid"], "a process per call");
    assert_ne!(a["result"]["pid"], list["result"]["pid"], "lists from the pooled server");
    forget("alice");
    forget("bob");
}

#[tokio::test]
async fn progress_reaches_the_caller_under_its_own_token() {
    let dir = tempfile::tempdir().unwrap();
    let spec = spec();
    let key = spec.key();
    specs().lock().unwrap().insert(key.clone(), spec);
    let pool = new_pool(dir.path());
    ask(&pool, "p", &key, req(json!(0), "initialize")).await;
    let notes = Arc::new(Mutex::new(Vec::new()));
    let sink = notes.clone();
    let progress = move |v: Value| sink.lock().unwrap().push(v);
    let m = json!({"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"_meta": {"progressToken": "mine"}}});
    let answer = call_on(&pool, "p", &key, m, &progress).await.unwrap();
    assert_eq!(answer["id"], 5);
    let notes = notes.lock().unwrap();
    assert_eq!(notes.len(), 1);
    assert_eq!(notes[0]["params"]["progressToken"], "mine");
}

#[test]
fn the_hub_is_on_unless_turned_off() {
    let none = BTreeMap::new();
    assert!(on(&none, Some("{}")));
    assert!(on(&none, None));
    assert!(on(&none, Some(r#"{"agents": {"mcpServers": {"hub": true}}}"#)));
    assert!(!on(&none, Some(r#"{"agents": {"mcpServers": {"hub": false}}}"#)));
    let on_env = BTreeMap::from([(HUB_ENV.to_owned(), "1".to_owned())]);
    assert!(on(&on_env, Some(r#"{"agents": {"mcpServers": {"hub": false}}}"#)));
    let off = BTreeMap::from([(HUB_ENV.to_owned(), "0".to_owned())]);
    assert!(!on(&off, Some(r#"{"agents": {"mcpServers": {"hub": true}}}"#)));
}
