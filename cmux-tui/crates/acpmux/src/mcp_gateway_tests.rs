use super::*;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// A stdio MCP server like `cmux mcp serve`: answers `initialize`, `tools/list` and `tools/call`.
/// A call answers its pid and the client name of the last `initialize` it saw, and sends one
/// `notifications/progress` first when the request carries a progress token. A call before any
/// `initialize` is an error, as in a real server.
const FAKE: &str = r#"
import json, os, sys
client = None
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m:
        continue
    method, i = m.get("method"), m["id"]
    if method == "initialize":
        client = m["params"]["clientInfo"]["name"]
        out = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake"}}
    elif client is None:
        print(json.dumps({"jsonrpc": "2.0", "id": i, "error": {"code": -32002, "message": "not initialized"}}), flush=True)
        continue
    elif method == "tools/list":
        out = {"tools": [{"name": "who", "inputSchema": {"type": "object"}}]}
    else:
        token = m.get("params", {}).get("_meta", {}).get("progressToken")
        if token is not None:
            print(json.dumps({"jsonrpc": "2.0", "method": "notifications/progress", "params": {"progressToken": token, "progress": 1}}), flush=True)
        out = {"content": [{"type": "text", "text": f"{os.getpid()} {client} {os.getcwd()}"}]}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": out}), flush=True)
"#;

fn launch(dir: &Path) -> Launch {
    Launch {
        command: "python3".into(),
        args: vec!["-c".into(), FAKE.into()],
        env: vec![("FAKE_ENV".into(), "1".into())],
        cwd: Some(dir.to_owned()),
    }
}

async fn gateway(home: &Path, idle: Duration) -> Arc<Gateway> {
    // No handover wait: a test that binds a second gateway over a live one wants the fallback at
    // once, not the window a daemon gives the daemon it replaces.
    bind_at(home, crate::config::socket_path(), idle, Duration::from_millis(50), Duration::ZERO)
        .await
        .expect("gateway binds")
}

/// A gateway that waits `handover` for the port in the home's record, as the daemon's does.
async fn gateway_waiting(home: &Path, handover: Duration) -> Arc<Gateway> {
    bind_at(home, home.join("d.sock"), IDLE_STOP, Duration::from_millis(50), handover)
        .await
        .expect("gateway binds")
}

/// A loopback port nothing listens on: bound to learn its number, then let go.
async fn free_port() -> u16 {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.expect("a free port");
    listener.local_addr().expect("its address").port()
}

/// The `run/mcp-gateway.json` an earlier daemon left: `port` is the one it advertised last and
/// `earlier` the ones it advertised before that.
fn keep_record(home: &Path, port: u16, earlier: &[u16]) {
    keep_record_held(home, port, earlier, None);
}

/// [`keep_record`] naming the daemon that holds `port`.
fn keep_record_held(home: &Path, port: u16, earlier: &[u16], holder: Option<Holder>) {
    let record = Listener { port, key: "ab".repeat(32), earlier: earlier.to_vec(), holder };
    crate::agent_tools::write_private(
        &home.join("run").join("mcp-gateway.json"),
        &serde_json::to_vec(&record).expect("the record"),
    )
    .expect("keeps the record");
}

/// The `--mcp-config` the daemon wrote for a chat: what the harness dials for as long as it runs.
fn write_chat_config(home: &Path, session: &str, port: u16) {
    let config = json!({"mcpServers": {"acpmux": {"type": "http",
        "url": format!("http://127.0.0.1:{port}/mcp/{session}/tools/acpmux")}}});
    crate::agent_tools::write_private(
        &home.join("run").join("mcp").join(format!("{session}.json")),
        &serde_json::to_vec(&config).expect("the config"),
    )
    .expect("writes the config");
}

fn read_record(home: &Path) -> Listener {
    let bytes = std::fs::read(home.join("run").join("mcp-gateway.json")).expect("the record");
    serde_json::from_slice(&bytes).expect("the record parses")
}

/// [`rpc`] at `port`, which a chat's config may name instead of the gateway's current one.
async fn rpc_at(g: &Gateway, port: u16, session: &str, message: Value) -> Value {
    let auth = g.endpoint(session).authorization;
    let (status, body) = request(
        port,
        "POST",
        &format!("/mcp/{session}"),
        &[("authorization", &auth), ("content-type", "application/json")],
        &message.to_string(),
    )
    .await;
    assert!(status.contains("200"), "{status}: {body}");
    serde_json::from_str(&body).expect("one JSON message")
}

/// One HTTP request; answers the status line and the body.
async fn request(
    port: u16,
    method: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: &str,
) -> (String, String) {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).await.expect("connects");
    let mut head = format!("{method} {path} HTTP/1.1\r\ncontent-length: {}\r\n", body.len());
    let mut host = false;
    for (k, v) in headers {
        host |= k.eq_ignore_ascii_case("host");
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    if !host {
        head.push_str(&format!("host: 127.0.0.1:{port}\r\n"));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(body.as_bytes()).await.unwrap();
    let mut answer = String::new();
    stream.read_to_string(&mut answer).await.unwrap();
    let (head, body) = answer.split_once("\r\n\r\n").unwrap_or((&answer, ""));
    (head.lines().next().unwrap_or("").to_owned(), body.to_owned())
}

async fn rpc(g: &Gateway, session: &str, message: Value) -> Value {
    let auth = g.endpoint(session).authorization;
    let (status, body) = request(
        g.port(),
        "POST",
        &format!("/mcp/{session}"),
        &[("authorization", &auth), ("content-type", "application/json")],
        &message.to_string(),
    )
    .await;
    assert!(status.contains("200"), "{status}: {body}");
    serde_json::from_str(&body).expect("one JSON message")
}

fn call(id: u64) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": "tools/call", "params": {"name": "who", "arguments": {}}})
}

fn text(answer: &Value) -> String {
    answer.pointer("/result/content/0/text").and_then(Value::as_str).unwrap_or_default().to_owned()
}

fn gone(pid: u32) -> bool {
    // A zombie still answers kill(0); `ps` says Z for it.
    let state =
        std::process::Command::new("ps").args(["-o", "stat=", "-p", &pid.to_string()]).output();
    state.map_or(true, |o| {
        let s = String::from_utf8_lossy(&o.stdout);
        s.trim().is_empty() || s.trim_start().starts_with('Z')
    })
}

async fn until(what: &str, mut ok: impl AsyncFnMut() -> bool) {
    for _ in 0..200 {
        if ok().await {
            return;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("{what}");
}

#[tokio::test]
async fn no_server_runs_until_the_chats_first_request_and_one_answers_it() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-a", launch(home.path())).unwrap();
    assert_eq!(g.server_pid("chat-a").await, None, "a registered chat holds no process");
    let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "harness"}}});
    let answer = rpc(&g, "chat-a", init).await;
    assert_eq!(answer.pointer("/result/serverInfo/name"), Some(&json!("fake")));
    let answer = rpc(&g, "chat-a", call(2)).await;
    let pid = g.server_pid("chat-a").await.expect("runs after a request");
    let canonical = home.path().canonicalize().unwrap();
    assert_eq!(
        text(&answer),
        format!("{pid} harness {}", canonical.display()),
        "its folder is the chat's"
    );
}

#[tokio::test]
async fn an_idle_chats_server_stops_and_its_next_call_starts_one_that_was_initialized_as_the_harness()
 {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), Duration::from_millis(200)).await;
    g.keep("chat-b", launch(home.path())).unwrap();
    let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "harness"}}});
    rpc(&g, "chat-b", init).await;
    let first = g.server_pid("chat-b").await.expect("runs");
    until("the idle server stops", async || g.server_pid("chat-b").await.is_none() && gone(first))
        .await;
    // No `initialize` from the harness now: the gateway replays the one it kept.
    let answer = rpc(&g, "chat-b", call(7)).await;
    let second = g.server_pid("chat-b").await.expect("runs again");
    assert_ne!(first, second);
    assert!(text(&answer).starts_with(&format!("{second} harness ")), "{answer}");
    assert_eq!(answer["id"], json!(7));
}

/// The idle-server look woke an idle daemon every 30 s with no chat holding anything, the one wake
/// left at idle but the lag canary's (`tests/daemon_idle.rs`: the runtime's pool ran in 2 of 6
/// windows). It looks only while a chat used since its last stop may still hold a server or tool
/// servers, and sleeps on the next request.
#[tokio::test]
async fn an_idle_gateway_looks_for_idle_servers_only_while_a_chat_holds_one() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), Duration::from_millis(200)).await;
    g.keep("chat-r", launch(home.path())).unwrap();
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(g.reap_passes.load(Ordering::Relaxed), 0, "looked with no chat used");
    let answer = rpc(&g, "chat-r", call(1)).await;
    assert_eq!(answer["id"], json!(1), "{answer}");
    let pid = g.server_pid("chat-r").await.expect("runs");
    until("the idle server stops", async || g.server_pid("chat-r").await.is_none() && gone(pid))
        .await;
    let stopped = g.reap_passes.load(Ordering::Relaxed);
    assert!(stopped > 0, "the idle server stopped with no look");
    tokio::time::sleep(Duration::from_millis(400)).await;
    // One more look at most: a request during a look's sleep leaves it one wake.
    let after = g.reap_passes.load(Ordering::Relaxed);
    assert!(after <= stopped + 1, "{} looks after every server stopped", after - stopped);
    let answer = rpc(&g, "chat-r", call(2)).await;
    assert_eq!(answer["id"], json!(2), "{answer}");
    until("a used chat is looked at again", async || g.reap_passes.load(Ordering::Relaxed) > after)
        .await;
}

#[tokio::test]
async fn thirty_chats_hold_no_process_while_idle() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), Duration::from_millis(200)).await;
    // Each chat's call starts its server; on a slow host the first ones may
    // already be idle and stopped before the last call, so count the answers.
    for n in 0..30 {
        let id = format!("chat-{n}");
        g.keep(&id, launch(home.path())).unwrap();
        let answer = rpc(&g, &id, call(1)).await;
        assert_eq!(answer["id"], json!(1), "{answer}");
        assert!(!text(&answer).is_empty(), "{answer}");
    }
    assert!(g.running() >= 1);
    until("every idle server stops", async || g.running() == 0).await;
}

#[tokio::test]
async fn a_request_without_its_chats_token_from_a_page_or_for_another_host_is_refused() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-c", launch(home.path())).unwrap();
    g.keep("chat-d", launch(home.path())).unwrap();
    let body = call(1).to_string();
    let port = g.port();
    let own = g.endpoint("chat-c").authorization;
    let other = g.endpoint("chat-d").authorization;
    let (status, _) = request(port, "POST", "/mcp/chat-c", &[], &body).await;
    assert!(status.contains("401"), "{status}");
    let (status, _) =
        request(port, "POST", "/mcp/chat-c", &[("authorization", &other)], &body).await;
    assert!(status.contains("401"), "another chat's token: {status}");
    let page = [("authorization", own.as_str()), ("origin", "https://example.com")];
    let (status, _) = request(port, "POST", "/mcp/chat-c", &page, &body).await;
    assert!(status.contains("403"), "a page: {status}");
    let rebound = [("authorization", own.as_str()), ("host", "evil.example:80")];
    let (status, _) = request(port, "POST", "/mcp/chat-c", &rebound, &body).await;
    assert!(status.contains("403"), "another host: {status}");
    assert_eq!(g.server_pid("chat-c").await, None, "nothing refused started a server");
}

#[tokio::test]
async fn a_call_with_a_progress_token_streams_its_progress_then_its_answer() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-e", launch(home.path())).unwrap();
    let auth = g.endpoint("chat-e").authorization;
    let mut message = call(3);
    message["params"]["_meta"] = json!({"progressToken": "p1"});
    let (status, body) = request(
        g.port(),
        "POST",
        "/mcp/chat-e",
        &[("authorization", &auth), ("accept", "application/json, text/event-stream")],
        &message.to_string(),
    )
    .await;
    assert!(status.contains("200"), "{status}");
    let events: Vec<Value> = body
        .lines()
        .filter_map(|l| l.strip_prefix("data: "))
        .map(|d| serde_json::from_str(d).unwrap())
        .collect();
    assert_eq!(events.len(), 2, "{body}");
    assert_eq!(events[0]["method"], json!("notifications/progress"));
    assert_eq!(events[1]["id"], json!(3));
}

#[tokio::test]
async fn the_next_daemon_takes_the_same_tokens_and_finds_the_chat() {
    let home = tempfile::tempdir().unwrap();
    let first = gateway(home.path(), IDLE_STOP).await;
    first.keep("chat-f", launch(home.path())).unwrap();
    let endpoint = first.endpoint("chat-f");
    // A second gateway on the same home stands for the daemon after an update.
    let next = gateway(home.path(), IDLE_STOP).await;
    assert_eq!(next.endpoint("chat-f").authorization, endpoint.authorization);
    let answer = rpc(&next, "chat-f", call(4)).await;
    assert!(text(&answer).starts_with(&next.server_pid("chat-f").await.unwrap().to_string()));
}

/// The daemon a restart replaces still holds the port for a moment after its successor starts
/// (`daemon.stops.json`, `handover: another daemon of this home starts`). The successor waits for
/// it instead of taking a free port, which every live chat's config would then miss.
#[tokio::test]
async fn a_gateway_waits_out_the_handover_and_keeps_the_port_its_chats_are_configured_at() {
    let home = tempfile::tempdir().unwrap();
    let kept = free_port().await;
    keep_record(home.path(), kept, &[]);
    // The daemon being replaced, letting the port go a moment after its successor starts.
    let predecessor = TcpListener::bind(("127.0.0.1", kept)).await.expect("holds the kept port");
    let (g, ()) = tokio::join!(gateway_waiting(home.path(), Duration::from_secs(10)), async move {
        tokio::time::sleep(Duration::from_millis(400)).await;
        drop(predecessor);
    });
    assert_eq!(g.port(), kept, "it waited for the port the chats name, instead of moving");
    assert_eq!(read_record(home.path()).earlier, Vec::<u16>::new(), "nothing was left behind");
}

/// A port it cannot have (another program's, not a predecessor's) still moves the gateway, and the
/// port it leaves is written down, so a later daemon can take it back.
#[tokio::test]
async fn a_port_it_cannot_take_moves_the_gateway_and_is_remembered() {
    let home = tempfile::tempdir().unwrap();
    let kept = free_port().await;
    keep_record(home.path(), kept, &[]);
    let _squatter = TcpListener::bind(("127.0.0.1", kept)).await.expect("holds the kept port");
    let g = gateway_waiting(home.path(), Duration::ZERO).await;
    assert_ne!(g.port(), kept, "the port is taken, so new chats get a free one");
    assert_eq!(g.recovered_ports(), Vec::<u16>::new(), "it is still taken, so not served");
    let record = read_record(home.path());
    assert_eq!(record.port, g.port());
    assert_eq!(record.earlier, vec![kept], "the port the chats name is remembered");
}

/// The record names the daemon that holds the port: a live one of this home is waited for, as
/// any handover is.
#[tokio::test]
async fn a_gateway_waits_for_a_live_predecessor_of_its_own_home() {
    let home = tempfile::tempdir().unwrap();
    let kept = free_port().await;
    keep_record_held(home.path(), kept, &[], Holder::of_self(home.path()));
    let predecessor = TcpListener::bind(("127.0.0.1", kept)).await.expect("holds the kept port");
    let (g, ()) = tokio::join!(gateway_waiting(home.path(), Duration::from_secs(10)), async move {
        tokio::time::sleep(Duration::from_millis(400)).await;
        drop(predecessor);
    });
    assert_eq!(g.port(), kept, "it waited for its own home's predecessor");
    assert_eq!(read_record(home.path()).holder, Holder::of_self(home.path()), "it names itself");
}

/// A home copied from another (a cloned machine): its record names the original home's daemon,
/// which keeps the port. The copy's start takes a free port at once instead of waiting
/// HANDOVER_WAIT, which made `daemon start` miss its readiness budget (own-machines-e2e
/// clone-own-identity, 2026-11-22).
#[cfg(unix)] // a holder needs the process start time (`process_identity`, Unix only)
#[tokio::test]
async fn a_copied_home_does_not_wait_for_the_port_its_original_holds() {
    let original = tempfile::tempdir().unwrap();
    let copy = tempfile::tempdir().unwrap();
    let kept = free_port().await;
    keep_record_held(copy.path(), kept, &[], Holder::of_self(original.path()));
    let _original = TcpListener::bind(("127.0.0.1", kept)).await.expect("holds the kept port");
    let started = Instant::now();
    let g = gateway_waiting(copy.path(), Duration::from_secs(10)).await;
    assert!(started.elapsed() < Duration::from_secs(3), "waited {:?}", started.elapsed());
    assert_ne!(g.port(), kept, "the original's port is not this home's to wait for");
    assert_eq!(read_record(copy.path()).earlier, vec![kept]);
}

/// A holder that is gone (its pid now another process, or none) never lets the port go: whatever
/// holds it is another program, so the gateway moves at once.
#[cfg(unix)] // a holder needs the process start time (`process_identity`, Unix only)
#[tokio::test]
async fn a_port_its_gone_holder_left_to_another_program_is_not_waited_for() {
    let home = tempfile::tempdir().unwrap();
    let kept = free_port().await;
    let mut gone = Holder::of_self(home.path()).expect("this process's start time");
    gone.started_ms = gone.started_ms.saturating_sub(1);
    keep_record_held(home.path(), kept, &[], Some(gone));
    let _squatter = TcpListener::bind(("127.0.0.1", kept)).await.expect("holds the kept port");
    let started = Instant::now();
    let g = gateway_waiting(home.path(), Duration::from_secs(10)).await;
    assert!(started.elapsed() < Duration::from_secs(3), "waited {:?}", started.elapsed());
    assert_ne!(g.port(), kept);
}

/// The chats stranded by an earlier move: the gateway binds every port it advertised before that
/// is free again and serves the same routes and tokens there, so a config written at the old port
/// reaches its tools without being rewritten.
#[tokio::test]
async fn a_chat_configured_before_a_restart_moved_the_gateway_is_served_at_its_old_port() {
    let home = tempfile::tempdir().unwrap();
    let stranded = free_port().await;
    let now = free_port().await;
    keep_record(home.path(), now, &[stranded]);
    let g = gateway_waiting(home.path(), Duration::ZERO).await;
    assert_eq!(g.port(), now, "new chats get the port the record advertises");
    assert_eq!(g.recovered_ports(), vec![stranded], "the stranded port is free, so it is served");
    g.keep("chat-h", launch(home.path())).unwrap();
    let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "harness"}}});
    let answer = rpc_at(&g, stranded, "chat-h", init).await;
    assert_eq!(
        answer.pointer("/result/serverInfo/name"),
        Some(&json!("fake")),
        "the old port answers, instead of ECONNREFUSED"
    );
    let answer = rpc_at(&g, stranded, "chat-h", call(2)).await;
    assert!(text(&answer).starts_with(&g.server_pid("chat-h").await.unwrap().to_string()));
    // Its endpoint still names the current port: the old one is for the chats already configured.
    assert_eq!(g.endpoint("chat-h").url, format!("http://127.0.0.1:{now}/mcp/chat-h"));
    assert_eq!(read_record(home.path()).earlier, vec![stranded], "still remembered for the next");
}

/// The chats a short or lost record forgot: `run/mcp-gateway.json` remembers a bounded list of a
/// single daemon's runs, but the `--mcp-config` files name every port a live chat still dials, so
/// the gateway reads those too and serves what it can bind.
#[tokio::test]
async fn a_chat_configured_at_a_port_the_record_forgot_is_served_again() {
    let home = tempfile::tempdir().unwrap();
    let forgotten = free_port().await;
    let now = free_port().await;
    // A record that has nothing to say about `forgotten`: it fell off, or this daemon is new.
    keep_record(home.path(), now, &[]);
    write_chat_config(home.path(), "chat-j", forgotten);
    let g = gateway_waiting(home.path(), Duration::ZERO).await;
    assert_eq!(g.port(), now, "new chats still get the port the record advertises");
    assert_eq!(
        g.recovered_ports(),
        vec![forgotten],
        "the port the chat's own config names is served, though no record named it"
    );
    g.keep("chat-j", launch(home.path())).unwrap();
    let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "harness"}}});
    let answer = rpc_at(&g, forgotten, "chat-j", init).await;
    assert_eq!(
        answer.pointer("/result/serverInfo/name"),
        Some(&json!("fake")),
        "the forgotten port answers, instead of ECONNREFUSED"
    );
    assert!(
        read_record(home.path()).earlier.contains(&forgotten),
        "and it is written down, so the next daemon takes it back too"
    );
}

/// A loopback url that is not one of this gateway's routes is not a port to take: another server's.
#[test]
fn a_loopback_url_that_is_not_a_gateway_route_is_not_read_as_a_port() {
    let home = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(home.path().join("run").join("mcp")).unwrap();
    std::fs::write(
        home.path().join("run").join("mcp").join("chat-k.json"),
        r#"{"mcpServers": {"other": {"url": "http://127.0.0.1:7777/sse"},
             "acpmux": {"url": "http://127.0.0.1:41227/mcp/chat-k/tools/acpmux"}}}"#,
    )
    .unwrap();
    assert_eq!(ports_chats_are_configured_at(home.path()), vec![41_227]);
}

/// With no kept port, the port comes from the home path, not from the kernel: a daemon whose
/// record was lost (a reinstall, a wiped run directory, an unreadable file) lands where its
/// predecessor landed, which is where the live chats are configured.
#[tokio::test]
async fn a_gateway_with_no_record_takes_the_port_its_home_derives() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway_waiting(home.path(), Duration::ZERO).await;
    // The derived port sits in Linux's ephemeral range, so a parallel test's port-0 bind can hold
    // it: `bind_derived` then steps upward through its tries, which is still the home's own port
    // window and not a fresh ephemeral one. Exact equality failed whenever that happened.
    let first = derived_port(home.path());
    let window: Vec<u16> = (0..DERIVED_PORT_TRIES)
        .map(|step| {
            let within = (u64::from(first.saturating_sub(DERIVED_PORT_BASE))
                .saturating_add(u64::from(step)))
                & DERIVED_PORT_MASK;
            DERIVED_PORT_BASE.saturating_add(u16::try_from(within).unwrap())
        })
        .collect();
    assert!(
        window.contains(&g.port()),
        "the home's derived port window {window:?}, instead of a fresh ephemeral one no config names: {}",
        g.port()
    );
    assert_eq!(read_record(home.path()).port, g.port());
}

/// The mask stands in for the span, so a port is derived without a remainder: they must agree, or
/// a derived port could land outside the dynamic range.
#[test]
fn the_derived_port_mask_is_the_span() {
    assert_eq!(DERIVED_PORT_MASK + 1, u64::from(DERIVED_PORT_SPAN));
    assert!(DERIVED_PORT_SPAN.is_power_of_two(), "a mask only stands in for a power of two");
}

/// Two homes on one machine derive different ports, and one home derives the same port every time.
#[test]
fn the_port_a_home_derives_is_its_own_and_does_not_move() {
    let one = Path::new("/home/leo/.acpmux");
    let two = Path::new("/home/leo/.acpmux-second");
    assert_eq!(derived_port(one), derived_port(one));
    assert_ne!(derived_port(one), derived_port(two));
    for home in [one, two] {
        let port = derived_port(home);
        assert!((DERIVED_PORT_BASE..DERIVED_PORT_BASE + DERIVED_PORT_SPAN).contains(&port));
    }
}

/// The derived port held by something else (another home that probed into it, any program): the
/// gateway steps up from it instead of jumping to an ephemeral port.
#[tokio::test]
async fn a_derived_port_something_else_holds_steps_the_gateway_up() {
    let home = tempfile::tempdir().unwrap();
    let first = derived_port(home.path());
    let Ok(_squatter) = TcpListener::bind(("127.0.0.1", first)).await else {
        // Another test's gateway or a real daemon already holds it; nothing to prove here.
        return;
    };
    let g = gateway_waiting(home.path(), Duration::ZERO).await;
    assert_eq!(g.port(), first + 1, "one up from the derived port, not an ephemeral one");
}

/// `stdio_view` reads a chat's `cmux` entry at an earlier port as its stdio launch too; a reader
/// that judged it by url alone (`bg_hook::route`) saw a stranded chat as somebody else's server.
#[test]
fn the_bg_hook_reads_a_gateway_server_at_an_earlier_port_as_its_stdio_launch() {
    let home = tempfile::tempdir().unwrap();
    keep_record(home.path(), 41_000, &[41_227]);
    let launch = Launch {
        command: "/bin/cmux".into(),
        args: vec!["mcp".into(), "serve".into()],
        env: vec![("CMUX_SESSION".into(), "chat-i".into())],
        cwd: None,
    };
    let kept = Kept { launch, initialize: None, answers: None };
    crate::agent_tools::write_private(
        &launch_path(home.path(), "chat-i"),
        &serde_json::to_vec(&kept).unwrap(),
    )
    .unwrap();
    let config = json!({"mcpServers": {"cmux": {"type": "http", "url": "http://127.0.0.1:41227/mcp/chat-i"}}});
    let view = stdio_view(home.path(), "chat-i", config);
    assert_eq!(view.pointer("/mcpServers/cmux/type"), Some(&json!("stdio")));
    assert_eq!(view.pointer("/mcpServers/cmux/command"), Some(&json!("/bin/cmux")));
}

#[tokio::test]
async fn a_closed_chats_server_ends_with_it() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-g", launch(home.path())).unwrap();
    rpc(&g, "chat-g", call(1)).await;
    let pid = g.server_pid("chat-g").await.unwrap();
    let chat = g.chats.lock().unwrap().remove("chat-g").unwrap();
    chat.stop().await;
    until("the closed chat's server ends", async || gone(pid)).await;
}

/// Before: a pooled session's end (a discarded or expired spare) never reached the chat close
/// that forgets a chat, so the `cmux mcp serve` its harness's start began ran on, the daemon's
/// child, for the whole idle window; a spare pool thrash left hundreds. After: it ends with the
/// pooled session, long before the idle window, and its launch file and MCP config go too.
#[tokio::test]
async fn a_pooled_sessions_server_ends_with_it_not_after_the_idle_window() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("spare-a", launch(home.path())).unwrap();
    let config = crate::agent_tools::mcp_config_path(home.path(), "spare-a");
    std::fs::write(&config, "{}").unwrap();
    rpc(&g, "spare-a", call(1)).await;
    let pid = g.server_pid("spare-a").await.unwrap();
    assert!(launch_path(home.path(), "spare-a").exists());
    pooled_ended_on(Some(&*g), home.path(), "spare-a", false);
    until("the ended pooled session's server ends", async || gone(pid)).await;
    assert_eq!(g.running(), 0, "{} chats hold a server", g.running());
    assert!(!g.chats.lock().unwrap().contains_key("spare-a"), "the gateway still holds the chat");
    assert!(!launch_path(home.path(), "spare-a").exists(), "its launch file is left");
    assert!(!config.exists(), "its MCP config is left");
}

/// A pooled session a chat claimed is that chat's id: its end stops the server, as a
/// hibernation does, and keeps the chat's launch, so the chat's next call starts one again.
#[tokio::test]
async fn a_claimed_pooled_sessions_end_stops_its_server_and_keeps_the_chat() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("spare-b", launch(home.path())).unwrap();
    rpc(&g, "spare-b", call(1)).await;
    let pid = g.server_pid("spare-b").await.unwrap();
    pooled_ended_on(Some(&*g), home.path(), "spare-b", true);
    until("the claimed pooled session's server ends", async || gone(pid)).await;
    assert!(launch_path(home.path(), "spare-b").exists(), "the chat's launch went");
    rpc(&g, "spare-b", call(2)).await;
    let again = g.server_pid("spare-b").await.expect("the chat's next call starts its server");
    assert_ne!(again, pid);
}

fn init(id: u64) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "harness"}}})
}

fn list(id: u64) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": "tools/list", "params": {}})
}

/// A harness start (a new chat, each wake) asks `initialize` and `tools/list`, which started the
/// chat's server and kept it for the idle window although the chat may never call a tool. After
/// one start answered them, the next start of the same launch is answered with no process, the
/// same list (so the harness's prompt prefix stays the same), and a call still starts the server
/// initialized as the harness was.
#[tokio::test]
async fn a_wake_is_answered_its_start_with_no_process_and_a_call_starts_one() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-w", launch(home.path())).unwrap();
    let first_init = rpc(&g, "chat-w", init(1)).await;
    let first_list = rpc(&g, "chat-w", list(2)).await;
    let first = g.server_pid("chat-w").await.expect("the first start runs the server");
    assert_eq!(first_list.pointer("/result/tools/0/name"), Some(&json!("who")));
    // The harness hibernates: its server goes now, not after the idle window.
    hibernated_on(&g, "chat-w");
    until("the hibernated chat's server stops", async || {
        g.server_pid("chat-w").await.is_none() && gone(first)
    })
    .await;
    // Its wake: the same start, answered with no process.
    let again_init = rpc(&g, "chat-w", init(3)).await;
    let again_list = rpc(&g, "chat-w", list(4)).await;
    let ping = rpc(&g, "chat-w", json!({"jsonrpc": "2.0", "id": 5, "method": "ping"})).await;
    assert_eq!(g.server_pid("chat-w").await, None, "a wake's start holds no process");
    assert_eq!(again_init["result"], first_init["result"]);
    assert_eq!(again_init["id"], json!(3));
    assert_eq!(again_list["result"], first_list["result"], "the same list, the same prompt");
    assert_eq!(again_list["id"], json!(4));
    assert_eq!(ping["result"], json!({}));
    // A call starts it, initialized as the harness was.
    let answer = rpc(&g, "chat-w", call(6)).await;
    let second = g.server_pid("chat-w").await.expect("a call runs the server");
    assert!(text(&answer).starts_with(&format!("{second} harness ")), "{answer}");
    // The next daemon has the answers too (the launch file keeps them).
    let next = gateway(home.path(), IDLE_STOP).await;
    assert!(next.chat("chat-w").unwrap().kept_answer("tools/list", &json!({})).is_some());
}

/// The number for item (1) of Leo's 04:31Z ask: a harness start (`initialize` then
/// `tools/list`) on a chat whose server stopped, answered by starting the server (no kept
/// answers: a first start, or another build) and from the kept answers (every later wake).
#[tokio::test]
async fn a_start_from_kept_answers_skips_the_server_start_numbers() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    let mut cold = Vec::new();
    let mut kept = Vec::new();
    for round in 0..5u64 {
        let session = format!("chat-n{round}");
        // Each round its own launch: one launch's later chats are answered from the first's
        // shared answer, so only another launch is a cold start.
        let mut cold_launch = launch(home.path());
        cold_launch.env.push(("ROUND".into(), round.to_string()));
        g.keep(&session, cold_launch).unwrap();
        let started = Instant::now();
        rpc(&g, &session, init(1)).await;
        rpc(&g, &session, list(2)).await;
        cold.push(started.elapsed());
        let pid = g.server_pid(&session).await.expect("the first start runs the server");
        hibernated_on(&g, &session);
        until("the server stops", async || g.server_pid(&session).await.is_none() && gone(pid))
            .await;
        let started = Instant::now();
        rpc(&g, &session, init(3)).await;
        rpc(&g, &session, list(4)).await;
        kept.push(started.elapsed());
        assert_eq!(g.server_pid(&session).await, None, "answered with no process");
    }
    cold.sort();
    kept.sort();
    eprintln!(
        "start after an idle stop (initialize + tools/list, median of 5): server start {:?}, kept answers {:?}",
        cold[2], kept[2]
    );
    assert!(kept[2] < cold[2]);
}

/// Another launch (the person's settings changed it) or another `initialize` (another harness)
/// is answered by the server, never from what an earlier one was told.
#[tokio::test]
async fn another_launch_or_another_initialize_is_answered_by_the_server() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-x", launch(home.path())).unwrap();
    rpc(&g, "chat-x", init(1)).await;
    rpc(&g, "chat-x", list(2)).await;
    let chat = g.chat("chat-x").unwrap();
    assert!(chat.kept_answer("tools/list", &json!({})).is_some());
    let other = json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "codex"}});
    assert_eq!(chat.kept_answer("initialize", &other), None, "another harness asks afresh");
    let mut changed = launch(home.path());
    changed.env.push(("ANOTHER".into(), "1".into()));
    g.keep("chat-x", changed).unwrap();
    assert_eq!(g.chat("chat-x").unwrap().kept_answer("tools/list", &json!({})), None);
    // Another binary at the same path: answered afresh.
    let chat = g.chat("chat-x").unwrap();
    chat.keep_answer("tools/list", json!({}), json!({"tools": []}));
    chat.kept.lock().unwrap().answers.as_mut().unwrap().stamp = "an older build".into();
    assert_eq!(chat.kept_answer("tools/list", &json!({})), None);
}

fn hibernated_on(g: &Gateway, session: &str) {
    g.stop_chat(session);
}

/// The specs acpmux gives a chat's `cmux` server for its own five servers (`agent_tools.rs`
/// `for_session`, `folded`): each its own command and env, the acpmux server's with `allow`
/// as its tool allowlist when set.
fn tool_specs(session: &str, socket: &Path, allow: Option<&str>) -> Vec<Value> {
    let socket = socket.to_string_lossy().into_owned();
    let base = |session_env: &str| {
        let mut env = json!({"ACPMUX_SOCKET": socket, "ACPMUX_HOME": "/nonexistent"});
        env[session_env] = json!(session);
        env
    };
    let caller = |mut env: Value| {
        // What the daemon that registered the chat gave it: this gateway puts its own run's
        // token in its place.
        env["ACPMUX_SESSION_TOKEN"] = json!("a-token-of-an-earlier-daemon-run");
        env["ACPMUX_SESSION_TOKEN_SOCKET"] = json!(socket);
        env
    };
    let mut acpmux = caller(base("ACPMUX_SESSION_ID"));
    if let Some(allow) = allow {
        acpmux[crate::agent_tools::MCP_TOOLS_ENV] = json!(allow);
    }
    let spec = |name: &str, word: &str, env: Value| json!({"name": name, "command": "/bin/acpmux", "args": ["acp", word], "env": env});
    let mut computer_use = base(crate::computer_use::mcp::SESSION_ENV);
    computer_use["CMUX_TUI_SOCKET"] = json!("/nonexistent/cmux-tui.sock");
    vec![
        spec("cmux-computer-use", "computer-use-mcp", computer_use),
        spec("cmux-secrets", "secret-mcp", base("ACPMUX_SECRET_SESSION")),
        spec("cmux-sessions", "offer-mcp", base("ACPMUX_OFFER_SESSION")),
        spec("cmux-subsessions", "subsession-mcp", caller(base("ACPMUX_SESSION_ID"))),
        spec("cmux-forum", "forum-mcp", caller(base("ACPMUX_SESSION_ID"))),
        spec("acpmux", "acpmux-mcp", acpmux),
    ]
}

fn tools_launch(dir: &Path, specs: &[Value]) -> Launch {
    Launch {
        command: "/bin/cmux".into(),
        args: vec!["mcp".into(), "serve".into()],
        env: vec![
            ("CMUX_AGENT_SESSION".into(), "x".into()),
            (crate::agent_tools::UPSTREAMS_ENV.into(), Value::Array(specs.to_vec()).to_string()),
        ],
        cwd: Some(dir.to_owned()),
    }
}

/// A daemon on `socket` that answers each connection's `initialize` with the caller it proved
/// (the session its caller token names, as the daemon checks it) and any other request with
/// `{"rules": [], "caller": ..., "token": ...}`: the session and token that connection said.
#[cfg(unix)]
fn fake_daemon(socket: &Path, scope: Arc<cmux_scope::Scope>) {
    let listener = tokio::net::UnixListener::bind(socket).expect("binds the fake daemon");
    let tasks = scope.clone();
    scope.spawn_named("fake daemon", async move {
        while let Ok((stream, _)) = listener.accept().await {
            tasks.spawn_named("fake daemon connection", async move {
                let (read, mut write) = stream.into_split();
                let mut lines = BufReader::new(read).lines();
                let mut caller = Value::Null;
                while let Ok(Some(line)) = lines.next_line().await {
                    let Ok(m) = serde_json::from_str::<Value>(&line) else { continue };
                    let Some(id) = m.get("id").cloned() else { continue };
                    let result = if m["method"] == "initialize" {
                        caller = m.pointer("/params/_meta/acpmux/callerSession").cloned().unwrap_or_default();
                        let proven = caller["token"]
                            .as_str()
                            .zip(caller["sessionId"].as_str())
                            .filter(|(t, s)| *t == crate::person_tokens::caller_token(s))
                            .map(|(_, s)| s.to_owned());
                        json!({"protocolVersion": 1, "_meta": {"acpmux": {"callerSessionId": proven}}})
                    } else {
                        json!({"rules": [], "caller": caller["sessionId"], "token": caller["token"]})
                    };
                    let line = json!({"jsonrpc": "2.0", "id": id, "result": result}).to_string();
                    if write.write_all(format!("{line}\n").as_bytes()).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
}

async fn tools_rpc(g: &Gateway, session: &str, token_of: &str, message: Value) -> (String, Value) {
    let auth = g.endpoint(token_of).authorization;
    let (status, body) = request(
        g.port(),
        "POST",
        &format!("/mcp/{session}/tools"),
        &[("authorization", &auth), ("content-type", "application/json")],
        &message.to_string(),
    )
    .await;
    (status, serde_json::from_str(&body).unwrap_or(Value::Null))
}

fn for_server(server: &str, method: &str, params: Value) -> Value {
    let mut params = params;
    params["_meta"] = json!({crate::tools_mcp::SERVER_META: server});
    json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
}

/// What a server's own `acpmux *-mcp` process (and `tools-mcp`, which runs the same makers over
/// the same env) serves today: the server made in its spec's env alone.
fn stdio_served(spec: &Value) -> crate::tools_mcp::Served {
    let env: HashMap<String, String> = spec["env"]
        .as_object()
        .unwrap()
        .iter()
        .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_owned()))
        .collect();
    let name = spec["name"].as_str().unwrap();
    let at = crate::tools_mcp::SERVERS.iter().position(|(n, _)| *n == name).unwrap();
    crate::tool_env::sync_scope(env, || {
        crate::tools_mcp::MAKERS[at](&Arc::default()).expect("its own process serves it")
    })
}

#[tokio::test]
async fn each_of_acpmux_s_own_servers_answers_at_the_tool_endpoint_as_its_own_process_does() {
    let home = tempfile::tempdir().unwrap();
    let socket = home.path().join("d.sock");
    let g =
        bind_at(home.path(), socket.clone(), IDLE_STOP, Duration::from_secs(60), Duration::ZERO)
            .await
            .unwrap();
    // One chat with an allowlist on the acpmux server, one without: each answers by its own.
    let narrow = tool_specs("chat-t", &socket, Some("acpmux_ls,acpmux_send"));
    let wide = tool_specs("chat-u", &socket, None);
    g.keep("chat-t", tools_launch(home.path(), &narrow)).unwrap();
    g.keep("chat-u", tools_launch(home.path(), &wide)).unwrap();
    for (session, specs) in [("chat-t", &narrow), ("chat-u", &wide)] {
        for spec in specs.iter() {
            let name = spec["name"].as_str().unwrap();
            let own = stdio_served(spec);
            let init = json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "cmux"}});
            let (status, answer) =
                tools_rpc(&g, session, session, for_server(name, "initialize", init)).await;
            assert!(status.contains("200"), "{status}");
            assert_eq!(answer.pointer("/result/serverInfo/name"), Some(&json!(name)), "{answer}");
            assert_eq!(
                answer.pointer("/result/instructions").and_then(Value::as_str),
                own.instructions.as_deref(),
                "{name}"
            );
            let (_, answer) =
                tools_rpc(&g, session, session, for_server(name, "tools/list", json!({}))).await;
            assert_eq!(
                answer["result"]["tools"].to_string(),
                own.tools.to_string(),
                "{session} {name}: the same tools, byte for byte"
            );
        }
    }
    let names = |session: &str| {
        let g = &g;
        let session = session.to_owned();
        async move {
            let (_, answer) =
                tools_rpc(g, &session, &session, for_server("acpmux", "tools/list", json!({})))
                    .await;
            answer["result"]["tools"].as_array().unwrap().len()
        }
    };
    assert_eq!(names("chat-t").await, 2, "the chat's own allowlist");
    assert!(names("chat-u").await > 2, "another chat's server is not narrowed by it");
}

#[cfg(unix)]
#[tokio::test]
async fn a_tool_call_acts_as_the_session_in_its_url_and_another_chats_token_is_refused() {
    let home = tempfile::tempdir().unwrap();
    let socket = home.path().join("d.sock");
    let scope = Arc::new(cmux_scope::Scope::new("fake daemon"));
    fake_daemon(&socket, scope.clone());
    let g =
        bind_at(home.path(), socket.clone(), IDLE_STOP, Duration::from_secs(60), Duration::ZERO)
            .await
            .unwrap();
    for session in ["chat-v", "chat-w"] {
        g.keep(session, tools_launch(home.path(), &tool_specs(session, &socket, None))).unwrap();
    }
    for session in ["chat-v", "chat-w"] {
        let call =
            for_server("cmux-forum", "tools/call", json!({"name": "rules", "arguments": {}}));
        let (status, answer) = tools_rpc(&g, session, session, call).await;
        assert!(status.contains("200"), "{status}");
        let said = &answer["result"]["structuredContent"];
        assert_eq!(said["caller"], json!(session), "{answer}");
        assert_eq!(said["token"], json!(crate::person_tokens::caller_token(session)), "{answer}");
        assert_eq!(answer["result"]["isError"], json!(false), "{answer}");
    }
    let call = for_server("cmux-forum", "tools/call", json!({"name": "rules", "arguments": {}}));
    let (status, _) = tools_rpc(&g, "chat-v", "chat-w", call.clone()).await;
    assert!(status.contains("401"), "another chat's token: {status}");
    let (status, _) = tools_rpc(&g, "chat-none", "chat-none", call).await;
    assert!(status.contains("404"), "a chat the daemon never registered: {status}");
}

#[test]
fn the_bg_hook_reads_a_gateway_server_as_its_stdio_launch() {
    let home = tempfile::tempdir().unwrap();
    let kept = Kept { launch: launch(home.path()), initialize: None, answers: None };
    crate::agent_tools::write_private(
        &launch_path(home.path(), "chat-h"),
        &serde_json::to_vec(&kept).unwrap(),
    )
    .unwrap();
    let listener = Listener { port: 1, key: String::new(), earlier: Vec::new(), holder: None };
    crate::agent_tools::write_private(
        &home.path().join("run").join("mcp-gateway.json"),
        &serde_json::to_vec(&listener).unwrap(),
    )
    .unwrap();
    // A user's own HTTP server whose path also holds `/mcp/`, and one on another port: not ours.
    let theirs = json!({"type": "http", "url": "http://127.0.0.1:9/mcp/chat-h", "headers": {}});
    let config = json!({"mcpServers": {
        "cmux": {"type": "http", "url": "http://127.0.0.1:1/mcp/chat-h", "headers": {}},
        "users": {"type": "http", "url": "https://example.test/mcp/v1", "headers": {}},
        "other-port": theirs,
    }});
    let view = stdio_view(home.path(), "chat-h", config);
    assert_eq!(view.pointer("/mcpServers/cmux/command"), Some(&json!("python3")));
    assert_eq!(view.pointer("/mcpServers/cmux/env/FAKE_ENV"), Some(&json!("1")));
    assert_eq!(view.pointer("/mcpServers/users/type"), Some(&json!("http")), "the user's stays");
    assert_eq!(view.pointer("/mcpServers/other-port"), Some(&theirs), "another port stays");
}

#[tokio::test]
async fn a_chat_whose_folder_is_gone_gets_an_error_not_a_server_in_the_daemons_folder() {
    let home = tempfile::tempdir().unwrap();
    let gone = home.path().join("removed-checkout");
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-z", launch(&gone)).unwrap();
    let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "harness"}}});
    let answer = rpc(&g, "chat-z", init).await;
    assert!(answer.get("error").is_some(), "an error, not an answer: {answer}");
    assert_eq!(g.server_pid("chat-z").await, None, "no server started anywhere");
}

#[test]
fn a_gateway_server_is_an_http_entry_for_claude_code_and_acp() {
    let tools = crate::agent_tools::AgentTools {
        servers: vec![crate::agent_tools::McpServer {
            name: "cmux".into(),
            command: "/bin/cmux".into(),
            args: vec!["mcp".into(), "serve".into()],
            env: vec![("CMUX_AGENT_SESSION".into(), "s".into())],
        }],
        http: [(
            "cmux".to_owned(),
            Endpoint { url: "http://127.0.0.1:9/mcp/s".into(), authorization: "Bearer t".into() },
        )]
        .into(),
        ..Default::default()
    };
    let config = tools.mcp_config().unwrap();
    assert_eq!(
        config["mcpServers"]["cmux"],
        json!({"type": "http", "url": "http://127.0.0.1:9/mcp/s", "headers": {"Authorization": "Bearer t"}})
    );
    let acp = tools.acp_servers();
    assert_eq!(
        acp[0],
        json!({"type": "http", "name": "cmux", "url": "http://127.0.0.1:9/mcp/s", "headers": [{"name": "Authorization", "value": "Bearer t"}]})
    );
    assert!(crate::agent_tools::takes_http(Some(&json!({"mcpCapabilities": {"http": true}}))));
    assert!(!crate::agent_tools::takes_http(Some(&json!({"mcpCapabilities": {"http": false}}))));
    assert!(!crate::agent_tools::takes_http(None));
}

/// A server that writes progress faster than its harness reads the SSE stream: the request holds
/// one note however many come, the reader gets the newest, and the ones it replaced are counted
/// (RFD 0124 R4).
#[test]
fn progress_for_a_slow_reader_keeps_only_the_newest_note() {
    let (progress, mut notes) = watch::channel((0, None));
    let before = progress_coalesced();
    for n in 0..10_000 {
        post_progress(
            &progress,
            json!({"method": "notifications/progress", "params": {"progress": n}}),
        );
    }
    let mut seen = 0;
    let note = newest_progress(&mut notes, &mut seen).expect("the newest note");
    assert_eq!(note["params"]["progress"], 9_999);
    assert!(progress_coalesced() - before >= 9_999, "the replaced notes are counted");
    assert!(newest_progress(&mut notes, &mut seen).is_none(), "a note is read once");
    post_progress(&progress, json!({"params": {"progress": 10_000}}));
    let next = newest_progress(&mut notes, &mut seen).expect("the next note");
    assert_eq!(next["params"]["progress"], 10_000);
}

/// [`FAKE`] that answers each request on its own thread after `FAKE_SLEEP_MS`, as a server
/// whose calls run concurrently (`cmux mcp serve`, `tools_mcp::serve`) does.
const FAKE_CONCURRENT: &str = r#"
import json, os, sys, threading, time
lock = threading.Lock()
delay = int(os.environ.get("FAKE_SLEEP_MS", "0")) / 1000
# FAKE_TOGETHER=n: a tools/call is answered only once n of them are in flight at once; a
# server that gets them one after another answers "one after another" (the wait ends then).
together = int(os.environ.get("FAKE_TOGETHER", "0"))
barrier = threading.Barrier(together, timeout=30) if together else None
def say(m):
    with lock:
        print(json.dumps(m), flush=True)
def answer(i, method):
    time.sleep(delay)
    text = str(os.getpid())
    if barrier and method == "tools/call":
        try:
            barrier.wait()
        except threading.BrokenBarrierError:
            text = "one after another"
    say({"jsonrpc": "2.0", "id": i, "result": {"content": [{"type": "text", "text": text}]}})
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m:
        continue
    if m.get("method") == "initialize":
        say({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake"}}})
        continue
    threading.Thread(target=answer, args=(m["id"], m.get("method")), daemon=True).start()
"#;

fn concurrent_launch(dir: &Path, sleep_ms: u64) -> Launch {
    Launch {
        command: "python3".into(),
        args: vec!["-c".into(), FAKE_CONCURRENT.into()],
        env: vec![("FAKE_SLEEP_MS".into(), sleep_ms.to_string())],
        cwd: Some(dir.to_owned()),
    }
}

/// [`concurrent_launch`] whose server answers a tools/call only once `n` are in flight at once.
fn together_launch(dir: &Path, n: u64) -> Launch {
    let mut launch = concurrent_launch(dir, 0);
    launch.env.push(("FAKE_TOGETHER".into(), n.to_string()));
    launch
}

/// `body` POSTed to the chat's relay endpoint: its status and its JSON body (null if none).
async fn post_raw(g: &Gateway, session: &str, body: &str) -> (String, Value) {
    let auth = g.endpoint(session).authorization;
    let (status, body) = request(
        g.port(),
        "POST",
        &format!("/mcp/{session}"),
        &[("authorization", &auth), ("content-type", "application/json")],
        body,
    )
    .await;
    (status, serde_json::from_str(&body).unwrap_or(Value::Null))
}

/// `n` calls to `session` at once, each its own POST, as a harness's parallel tool calls come.
async fn parallel_calls(g: &Gateway, session: &str, n: u64) -> Duration {
    let started = Instant::now();
    let answers = futures::future::join_all((0..n).map(|i| rpc(g, session, call(100 + i)))).await;
    let took = started.elapsed();
    for (i, answer) in answers.iter().enumerate() {
        assert_eq!(answer["id"], json!(100 + i as u64), "each answer goes to its own call");
    }
    took
}

#[tokio::test]
async fn parallel_calls_to_one_chat_run_at_once_not_one_after_another() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-par", concurrent_launch(home.path(), 300)).unwrap();
    rpc(&g, "chat-par", call(1)).await;
    let one = parallel_calls(&g, "chat-par", 1).await;
    let eight = parallel_calls(&g, "chat-par", 8).await;
    // Serialized, eight would take 8x one (2.4 s); in flight together, about one.
    assert!(eight < one * 3, "eight parallel calls took {eight:?}, one took {one:?}");
}

#[tokio::test]
async fn a_batch_is_answered_as_one_array_with_each_answer_by_its_id() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    // Its three calls are answered only when all three are at the server at once: no clock.
    g.keep("chat-batch", together_launch(home.path(), 3)).unwrap();
    let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "harness"}}});
    let batch = json!([init, call(2), {"jsonrpc": "2.0", "method": "notifications/initialized"}, call(3), call(4)]);
    let (status, answer) = post_raw(&g, "chat-batch", &batch.to_string()).await;
    assert!(status.contains("200"), "{status}: {answer}");
    let answers = answer.as_array().expect("an array answers a batch");
    let ids: Vec<_> = answers.iter().map(|a| a["id"].clone()).collect();
    assert_eq!(ids, vec![json!(1), json!(2), json!(3), json!(4)], "no answer for the notification");
    for a in answers.iter().skip(1) {
        let said = text(a);
        assert!(
            !said.is_empty() && said != "one after another",
            "the batch's calls run at once: {answer}"
        );
    }
    let (status, answer) = post_raw(&g, "chat-batch", "[]").await;
    assert!(status.contains("400"), "an empty batch is invalid: {status}");
    assert_eq!(answer["error"]["code"], json!(-32600), "{answer}");
    let notes = json!([{"jsonrpc": "2.0", "method": "notifications/initialized"}]);
    let (status, _) = post_raw(&g, "chat-batch", &notes.to_string()).await;
    assert!(status.contains("202"), "a batch of notifications only: {status}");
}

#[cfg(unix)]
#[tokio::test]
async fn a_batch_to_acpmux_s_own_servers_is_answered_as_one_array() {
    let home = tempfile::tempdir().unwrap();
    let socket = home.path().join("d.sock");
    let scope = Arc::new(cmux_scope::Scope::new("fake daemon"));
    fake_daemon(&socket, scope.clone());
    let g =
        bind_at(home.path(), socket.clone(), IDLE_STOP, Duration::from_secs(60), Duration::ZERO)
            .await
            .unwrap();
    g.keep("chat-tb", tools_launch(home.path(), &tool_specs("chat-tb", &socket, None))).unwrap();
    let mut rules =
        for_server("cmux-forum", "tools/call", json!({"name": "rules", "arguments": {}}));
    rules["id"] = json!(9);
    let batch = json!([for_server("acpmux", "tools/list", json!({})), rules]);
    let (status, answer) = tools_rpc(&g, "chat-tb", "chat-tb", batch).await;
    assert!(status.contains("200"), "{status}");
    let answers = answer.as_array().expect("an array answers a batch");
    assert_eq!(answers.len(), 2, "{answer}");
    assert!(answers[0]["result"]["tools"].as_array().is_some_and(|t| !t.is_empty()), "{answer}");
    assert_eq!(answers[1]["id"], json!(9));
    assert_eq!(answers[1]["result"]["structuredContent"]["caller"], json!("chat-tb"), "{answer}");
}

/// The numbers for the PR: `cargo test -p acpmux --lib gateway_parallel_numbers -- --ignored
/// --nocapture`. Prints `GATEWAY-PARALLEL` lines.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "a measurement, not a check"]
async fn gateway_parallel_numbers() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    let ms = |d: Duration| d.as_secs_f64() * 1e3;
    // Parallel calls to one chat whose server takes 100 ms a call.
    g.keep("slow", concurrent_launch(home.path(), 100)).unwrap();
    rpc(&g, "slow", call(1)).await;
    for n in [1u64, 8, 32] {
        let mut runs = vec![];
        for _ in 0..5 {
            runs.push(ms(parallel_calls(&g, "slow", n).await));
        }
        runs.sort_by(f64::total_cmp);
        println!("GATEWAY-PARALLEL calls={n} server=100ms wall_p50_ms={:.1}", runs[runs.len() / 2]);
    }
    // 32 calls to a server that answers at once: 32 POSTs at once vs one batch POST.
    g.keep("fast", concurrent_launch(home.path(), 0)).unwrap();
    rpc(&g, "fast", call(1)).await;
    let body = Value::Array((0..32).map(|i| call(100 + i)).collect()).to_string();
    let (mut posts, mut batches) = (vec![], vec![]);
    for _ in 0..20 {
        posts.push(ms(parallel_calls(&g, "fast", 32).await));
        let started = Instant::now();
        let (status, _) = post_raw(&g, "fast", &body).await;
        batches.push(if status.contains("200") { ms(started.elapsed()) } else { f64::NAN });
    }
    posts.sort_by(f64::total_cmp);
    batches.sort_by(f64::total_cmp);
    println!(
        "GATEWAY-PARALLEL calls=32 server=0ms posts_p50_ms={:.2} batch_p50_ms={:.2}",
        posts[10], batches[10]
    );
    // Duress: 32 chats, each 8 parallel calls of 100 ms, all at once.
    for c in 0..32 {
        g.keep(&format!("duress-{c}"), concurrent_launch(home.path(), 100)).unwrap();
    }
    futures::future::join_all((0..32).map(|c| {
        let g = &g;
        async move { rpc(g, &format!("duress-{c}"), call(1)).await }
    }))
    .await;
    let started = Instant::now();
    futures::future::join_all((0..32).map(|c| {
        let g = &g;
        async move { parallel_calls(g, &format!("duress-{c}"), 8).await }
    }))
    .await;
    println!(
        "GATEWAY-PARALLEL duress chats=32 calls_each=8 server=100ms wall_ms={:.1} (serial would be {} ms per chat)",
        ms(started.elapsed()),
        8 * 100
    );
}

/// A launch for chat `session`: the session id in its env, as acpmux's own launch carries it.
fn launch_for(dir: &Path, session: &str) -> Launch {
    let mut launch = launch(dir);
    launch.env.push(("CMUX_SESSION_ID".into(), session.into()));
    // A chat's own secret, unlike its session id nowhere in the server's answers.
    let token: String = session.chars().rev().collect();
    launch.env.push(("ACPMUX_SESSION_TOKEN".into(), format!("token-{token}")));
    launch
}

/// Every new chat's harness asks `initialize` and `tools/list` first. Once one chat's server
/// answered them, a new chat of the same launch (but its session id) is answered with no process,
/// its session id in place of the other's, and its own call still starts its own server.
#[tokio::test]
async fn a_new_chat_of_the_same_shape_starts_with_no_process() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-a", launch_for(home.path(), "chat-a")).unwrap();
    let first_init = rpc(&g, "chat-a", init(1)).await;
    let first_list = rpc(&g, "chat-a", list(2)).await;
    assert!(g.server_pid("chat-a").await.is_some(), "the first chat's start runs its server");
    // Its server's answer names its session: the new chat's names the new chat's.
    let chat = g.chat("chat-a").unwrap();
    let launch = chat.kept.lock().unwrap().launch.clone();
    let named = json!({"tools": [{"name": "who", "description": "for chat-a", "inputSchema": {"type": "object"}}]});
    chat.share_answer(&launch, "tools/list", &json!({}), &named);

    g.keep("chat-b", launch_for(home.path(), "chat-b")).unwrap();
    let again_init = rpc(&g, "chat-b", init(3)).await;
    let again_list = rpc(&g, "chat-b", list(4)).await;
    assert_eq!(g.server_pid("chat-b").await, None, "the new chat's start holds no process");
    assert_eq!(again_init["result"], first_init["result"]);
    assert_eq!(again_init["id"], json!(3));
    assert_eq!(again_list.pointer("/result/tools/0/description"), Some(&json!("for chat-b")));
    assert_ne!(again_list["result"], first_list["result"]);
    // It is the new chat's own kept answer now: its wakes get the same list.
    assert!(g.chat("chat-b").unwrap().kept_answer("tools/list", &json!({})).is_some());
    // A call starts its own server, initialized as its harness was.
    let answer = rpc(&g, "chat-b", call(5)).await;
    let pid = g.server_pid("chat-b").await.expect("a call runs the new chat's server");
    assert!(text(&answer).starts_with(&format!("{pid} harness ")), "{answer}");
}

/// A launch for chat `session` as acpmux makes one: its upstreams (`CMUX_MCP_UPSTREAMS`) carry
/// the chat's own token and the gateway's bearer for its `/tools` endpoint, nested in their
/// JSON, as well as its session id.
fn launch_with_upstreams(dir: &Path, session: &str) -> Launch {
    let mut launch = launch(dir);
    launch.env.push(("CMUX_SESSION_ID".into(), session.into()));
    let seed = session.len() * 7 + session.bytes().map(usize::from).sum::<usize>();
    let token = format!("{seed:0>64}");
    let bearer: String = token.chars().rev().collect::<String>() + "b";
    let upstreams = json!([
        {"name": "acpmux", "command": "acpmux", "args": ["tools-mcp"],
         "env": {"ACPMUX_SESSION_ID": session, "ACPMUX_SESSION_TOKEN": token},
         "http": {"url": format!("http://127.0.0.1:1/mcp/{session}/tools"),
                  "headers": {"Authorization": format!("Bearer {bearer}")}}},
    ]);
    launch.env.push((crate::agent_tools::UPSTREAMS_ENV.into(), upstreams.to_string()));
    launch
}

/// Two chats whose launches differ only by their session and the secrets nested in their
/// upstreams are one shape: the second chat's start holds no process (cmux#65869: every real
/// chat's launch had such secrets, so no new chat was ever answered from another's start).
#[tokio::test]
async fn upstream_secrets_do_not_make_a_new_shape() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    let a = launch_with_upstreams(home.path(), "chat-u1");
    let b = launch_with_upstreams(home.path(), "chat-u2");
    let secrets_a = launch_secrets(&a, "chat-u1");
    assert_eq!(secrets_a.len(), 2, "{secrets_a:?}");
    let schemes = secrets_a.iter().filter(|s| s.starts_with("Bearer")).count();
    assert_eq!(schemes, 0, "the header's token, not its scheme");
    assert_ne!(secrets_a, launch_secrets(&b, "chat-u2"));
    g.keep("chat-u1", a).unwrap();
    let first = rpc(&g, "chat-u1", init(1)).await;
    rpc(&g, "chat-u1", list(2)).await;
    assert!(g.server_pid("chat-u1").await.is_some());
    g.keep("chat-u2", b).unwrap();
    let again = rpc(&g, "chat-u2", init(3)).await;
    rpc(&g, "chat-u2", list(4)).await;
    assert_eq!(g.server_pid("chat-u2").await, None, "the second chat's start holds no process");
    assert_eq!(again["result"], first["result"]);
}

/// An answer that holds one of the chat's secrets is never shared with another chat.
#[tokio::test]
async fn an_answer_with_a_secret_is_not_shared() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    let launch = launch_with_upstreams(home.path(), "chat-s1");
    let secret = launch_secrets(&launch, "chat-s1")[0].clone();
    g.keep("chat-s1", launch.clone()).unwrap();
    let chat = g.chat("chat-s1").unwrap();
    let leaky = json!({"tools": [{"name": "who", "description": secret, "inputSchema": {"type": "object"}}]});
    chat.share_answer(&launch, "tools/list", &json!({}), &leaky);
    assert!(g.shared.by_shape.lock().unwrap().is_empty());
}

/// A server's `notifications/tools/list_changed` (which the gateway cannot pass on) drops the
/// chat's kept list and its shape's shared one: the next `tools/list` asks the server, so a stale
/// list never outlives the server's notice (review of cmux#66239).
#[tokio::test]
async fn a_list_changed_notice_drops_the_kept_and_shared_lists() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-l1", launch_for(home.path(), "chat-l1")).unwrap();
    rpc(&g, "chat-l1", init(1)).await;
    rpc(&g, "chat-l1", list(2)).await;
    let chat = g.chat("chat-l1").unwrap();
    assert!(chat.start_answer("tools/list", &json!({})).is_some(), "kept");
    chat.forget_list();
    assert_eq!(chat.start_answer("tools/list", &json!({})), None, "the server is asked");
    let file: Value = serde_json::from_slice(&std::fs::read(&chat.file).unwrap()).unwrap();
    assert!(file.pointer("/answers/list").is_none(), "a restarted daemon never serves it");
    assert!(chat.kept.lock().unwrap().answers.as_ref().unwrap().list.is_none());
    for (_, answers) in g.shared.by_shape.lock().unwrap().values() {
        assert!(answers.list.is_none(), "no new chat takes the stale list");
    }
}

/// A list is shared only with a chat whose client sent the same `initialize`: a Codex chat
/// asking with the same `tools/list` params as a Claude chat still asks its own server (review of
/// cmux#66340: the list depends on the client).
#[tokio::test]
async fn a_list_is_shared_only_with_the_same_client() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-k1", launch_for(home.path(), "chat-k1")).unwrap();
    rpc(&g, "chat-k1", init(1)).await;
    rpc(&g, "chat-k1", list(2)).await;
    g.keep("chat-k2", launch_for(home.path(), "chat-k2")).unwrap();
    let chat = g.chat("chat-k2").unwrap();
    let codex = json!({"protocolVersion": "2025-06-18", "capabilities": {},
        "clientInfo": {"name": "codex"}});
    chat.kept.lock().unwrap().initialize = Some(codex);
    assert_eq!(chat.start_answer("tools/list", &json!({})), None, "another client asks afresh");
    g.keep("chat-k3", launch_for(home.path(), "chat-k3")).unwrap();
    rpc(&g, "chat-k3", init(3)).await;
    let chat = g.chat("chat-k3").unwrap();
    assert!(chat.start_answer("tools/list", &json!({})).is_some(), "the same client shares it");
}

/// Another server's `Authorization` (a person's own account) is no chat secret: two accounts are
/// two shapes. Only the header at the chat's own gateway path is the chat's.
#[test]
fn only_the_gateways_own_header_is_a_chat_secret() {
    let home = tempfile::tempdir().unwrap();
    let mut launch = launch_with_upstreams(home.path(), "chat-h1");
    let theirs = json!([{"name": "mine", "http": {"url": "https://mcp.example.com/",
        "headers": {"Authorization": "Bearer account-one-0123456789"}}}]);
    for (key, value) in &mut launch.env {
        if key == crate::agent_tools::UPSTREAMS_ENV {
            let mut specs: Value = serde_json::from_str(value).unwrap();
            specs.as_array_mut().unwrap().extend(theirs.as_array().unwrap().iter().cloned());
            *value = specs.to_string();
        }
    }
    let secrets = launch_secrets(&launch, "chat-h1");
    assert_eq!(secrets.len(), 2, "{secrets:?}");
    assert!(!secrets.iter().any(|s| s.contains("account-one")));
}

/// Another shape (another env, so another server) or another harness's `initialize` is answered
/// by a server, and a shared answer older than the window is not used.
#[tokio::test]
async fn another_shape_or_an_old_shared_answer_asks_the_server() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-c", launch_for(home.path(), "chat-c")).unwrap();
    rpc(&g, "chat-c", init(1)).await;
    rpc(&g, "chat-c", list(2)).await;
    let mut other = launch_for(home.path(), "chat-d");
    other.env.push(("ANOTHER".into(), "1".into()));
    g.keep("chat-d", other).unwrap();
    rpc(&g, "chat-d", init(3)).await;
    assert!(g.server_pid("chat-d").await.is_some(), "another shape starts its own server");

    g.keep("chat-e", launch_for(home.path(), "chat-e")).unwrap();
    let chat = g.chat("chat-e").unwrap();
    let codex = json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "codex"}});
    assert_eq!(chat.start_answer("initialize", &codex), None, "another harness asks afresh");
    for (at, _) in g.shared.by_shape.lock().unwrap().values_mut() {
        *at = Instant::now().checked_sub(SHARED_FOR + Duration::from_secs(1)).unwrap();
    }
    assert_eq!(chat.start_answer("tools/list", &json!({})), None, "an old answer is not used");
}

/// A server whose first `tools/list` takes `FIRST_LIST_MS` (as `cmux mcp serve`'s first starts
/// each of its other servers and asks the app for its actions) and whose later ones are quick.
const SLOW_FIRST_LIST: &str = r#"
import json, os, sys, time
listed = False
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m:
        continue
    method, i = m.get("method"), m["id"]
    if method == "initialize":
        out = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake"}}
    elif method == "tools/list":
        if not listed:
            time.sleep(int(os.environ["FIRST_LIST_MS"]) / 1000)
        listed = True
        out = {"tools": [{"name": "who", "inputSchema": {"type": "object"}}]}
    else:
        out = {"content": [{"type": "text", "text": "ok"}]}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": out}), flush=True)
"#;

fn slow_first_list(dir: &Path, round: &str) -> Launch {
    Launch {
        command: "python3".into(),
        args: vec!["-c".into(), SLOW_FIRST_LIST.into()],
        env: vec![("FIRST_LIST_MS".into(), "1000".into()), ("ROUND".into(), round.into())],
        cwd: Some(dir.to_owned()),
    }
}

/// A new chat's server starts and lists while its harness boots (`Gateway::prestart`), so the
/// harness's own `initialize` and `tools/list` (what Claude Code's first turn waits on) no longer
/// wait for that first list. Same harness, same 1 s first list, 1.2 s of harness boot.
#[tokio::test]
async fn a_new_chats_server_lists_while_its_harness_boots() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    let boot = Duration::from_millis(1200);
    let start = async |session: &str| {
        tokio::time::sleep(boot).await;
        let started = Instant::now();
        rpc(&g, session, init(1)).await;
        let listed = rpc(&g, session, list(2)).await;
        assert_eq!(listed.pointer("/result/tools/0/name"), Some(&json!("who")), "{listed}");
        started.elapsed()
    };
    // Before: kept only, the server starts on the harness's first request.
    g.keep("chat-cold", slow_first_list(home.path(), "cold")).unwrap();
    assert_eq!(g.server_pid("chat-cold").await, None);
    let before = start("chat-cold").await;
    // After: registered, the server is already up and listed once.
    assert!(g.register("chat-pre", slow_first_list(home.path(), "pre")).is_some());
    let after = start("chat-pre").await;
    eprintln!(
        "harness initialize + tools/list after a 1.2 s boot: before {before:?}, after {after:?}"
    );
    assert!(before >= Duration::from_millis(1000), "{before:?}");
    assert!(after < Duration::from_millis(500), "{after:?}");
    // The harness's list was the server's own: kept for its wakes.
    let chat = g.chat("chat-pre").unwrap();
    assert!(chat.kept_answer("tools/list", &json!({})).is_some());
    assert_eq!(chat.inflight.load(Ordering::SeqCst), 0);
}

/// A chat whose start a kept or shared list answers starts no server at register.
#[tokio::test]
async fn a_chat_answered_from_kept_lists_starts_nothing_at_register() {
    let home = tempfile::tempdir().unwrap();
    let g = gateway(home.path(), IDLE_STOP).await;
    g.keep("chat-k1", launch(home.path())).unwrap();
    rpc(&g, "chat-k1", init(1)).await;
    rpc(&g, "chat-k1", list(2)).await;
    // Same shape, another chat: the shared list answers it.
    assert!(g.register("chat-k2", launch(home.path())).is_some());
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(g.server_pid("chat-k2").await, None, "a shared list starts nothing");
}

/// A chat's server never inherits the daemon's own cmux tool list, Chief engine or upstreams: a
/// daemon restarted from a Chief turn's shell carried `CMUX_MCP_TOOLS`, and every chat on the
/// machine then listed only the Chief's tools, no `cmux_exec` (2026-12-03). A chat's own value
/// (a Chief turn's preset, in its launch) still reaches it; the daemon's other env still does.
#[test]
fn a_chats_server_never_inherits_the_daemons_tool_list() {
    let daemon = [
        ("PATH", "/usr/bin:/bin"),
        ("CMUX_MCP_TOOLS", "agents_snapshot,render"),
        ("CMUX_CHIEF_ENGINE", "/chief/engine.json"),
        ("CMUX_MCP_UPSTREAMS", "[]"),
        ("CMUX_AGENT_SESSION", "daemon-terminal"),
    ]
    .map(|(k, v)| (std::ffi::OsString::from(k), std::ffi::OsString::from(v)));
    let get = |env: &[(std::ffi::OsString, std::ffi::OsString)], key: &str| {
        let found: Vec<_> = env.iter().filter(|(k, _)| k == key).collect();
        assert!(found.len() <= 1, "{key} twice: {env:?}");
        found.first().map(|(_, v)| v.to_string_lossy().into_owned())
    };
    let own = vec![("CMUX_AGENT_SESSION".to_owned(), "chat-1".to_owned())];
    let env = server_env(daemon.clone(), &own);
    assert_eq!(get(&env, "CMUX_MCP_TOOLS"), None, "{env:?}");
    assert_eq!(get(&env, "CMUX_CHIEF_ENGINE"), None, "{env:?}");
    assert_eq!(get(&env, "CMUX_MCP_UPSTREAMS"), None, "{env:?}");
    assert_eq!(get(&env, "PATH").as_deref(), Some("/usr/bin:/bin"));
    assert_eq!(get(&env, "CMUX_AGENT_SESSION").as_deref(), Some("chat-1"));
    // A Chief turn names its own list in its launch: that one, never the daemon's.
    let own = vec![("CMUX_MCP_TOOLS".to_owned(), "workspace_list".to_owned())];
    let env = server_env(daemon, &own);
    assert_eq!(get(&env, "CMUX_MCP_TOOLS").as_deref(), Some("workspace_list"));
}

#[tokio::test]
async fn an_earlier_port_busy_at_start_is_recovered_once_free() {
    let home = tempfile::tempdir().unwrap();
    let stranded = free_port().await;
    keep_record(home.path(), stranded, &[]);
    let holder = TcpListener::bind(("127.0.0.1", stranded)).await.expect("holds earlier port");
    let g = gateway_waiting(home.path(), Duration::ZERO).await;
    assert_ne!(g.port(), stranded);
    assert!(g.recovered_ports().is_empty(), "still busy at startup");
    let _ep = g.register("s-late-recover", launch(home.path())).unwrap();
    drop(holder);
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if g.recovered_ports().contains(&stranded) {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "earlier port {stranded} was never recovered after release: {:?}",
            g.recovered_ports()
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let ans = rpc_at(&g, stranded, "s-late-recover", init(1)).await;
    assert_eq!(
        ans.get("id"),
        Some(&json!(1)),
        "recovered earlier port should answer initialize: {ans}"
    );
}

/// Adopted chats whose persisted `Launch` carried a stale gateway port or token in
/// `CMUX_MCP_UPSTREAMS` (`cmux-computer-use`, etc.) get rewritten to this gateway's live
/// `/mcp/<session>/tools` endpoint before `cmux mcp serve` spawns, while unrelated third-party
/// HTTP upstreams stay untouched.
#[test]
fn stale_gateway_upstreams_are_refreshed_to_live_port_and_token() {
    let stale_specs = json!([
        {
            "name": "cmux-computer-use",
            "command": "acpmux",
            "args": ["computer-use-mcp"],
            "http": {
                "url": "http://127.0.0.1:41111/mcp/s-adopt/tools",
                "headers": {"Authorization": "Bearer stale-token", "X-Keep": "1"}
            }
        },
        {
            "name": "cmux-forum",
            "command": "acpmux",
            "args": ["forum-mcp"],
            "http": {
                "url": "http://127.0.0.1:41111/mcp/s-adopt/tools/cmux-forum",
                "headers": {"authorization": "Bearer stale-token"}
            }
        },
        {
            "name": "third-party",
            "command": "other",
            "args": [],
            "http": {
                "url": "http://127.0.0.1:9999/custom",
                "headers": {"Authorization": "Bearer user-secret"}
            }
        }
    ]);
    let launch = Launch {
        command: PathBuf::from("cmux"),
        args: vec!["mcp".into(), "serve".into()],
        env: vec![(crate::agent_tools::UPSTREAMS_ENV.into(), stale_specs.to_string())],
        cwd: None,
    };
    let live = Endpoint {
        url: "http://127.0.0.1:52222/mcp/s-adopt/tools".into(),
        authorization: "Bearer live-token".into(),
    };
    let refreshed = refresh_gateway_upstreams(&launch, "s-adopt", &live);
    let raw = refreshed
        .env
        .iter()
        .find(|(k, _)| k == crate::agent_tools::UPSTREAMS_ENV)
        .map(|(_, v)| v.as_str())
        .unwrap();
    let specs: Value = serde_json::from_str(raw).unwrap();
    assert_eq!(
        specs.pointer("/0/http/url"),
        Some(&json!("http://127.0.0.1:52222/mcp/s-adopt/tools"))
    );
    assert_eq!(specs.pointer("/0/http/headers/Authorization"), Some(&json!("Bearer live-token")));
    assert_eq!(specs.pointer("/0/http/headers/X-Keep"), Some(&json!("1")));
    assert_eq!(
        specs.pointer("/1/http/url"),
        Some(&json!("http://127.0.0.1:52222/mcp/s-adopt/tools/cmux-forum"))
    );
    assert_eq!(specs.pointer("/1/http/headers/authorization"), Some(&json!("Bearer live-token")));
    assert_eq!(specs.pointer("/2/http/url"), Some(&json!("http://127.0.0.1:9999/custom")));
    assert_eq!(specs.pointer("/2/http/headers/Authorization"), Some(&json!("Bearer user-secret")));
}
