//! The earlier ports (`mcp_gateway_earlier_ports.rs`): a chat configured at a port an earlier
//! daemon run advertised is served there again, also when the daemon it took over from let that
//! port go only after this one started.

use super::*;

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
    served_again(&g, stranded).await;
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
    // The port the chat's own config names is served, though no record named it.
    served_again(&g, forgotten).await;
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

/// The handover case: the daemon this one replaces still holds the ports it recovered for earlier
/// chats (only the main listener is handed over) and lets them go a moment after the successor
/// starts. A chat configured at one of them must be answered once the predecessor is gone, not
/// get `ECONNREFUSED` for the rest of its life (06:01Z 2026-12-16: every second
/// handover left the earlier ports unbound).
#[tokio::test]
async fn an_earlier_port_the_predecessor_still_holds_is_served_once_it_lets_go() {
    let home = tempfile::tempdir().unwrap();
    let stranded = free_port().await;
    let now = free_port().await;
    keep_record(home.path(), now, &[stranded]);
    let predecessor = TcpListener::bind(("127.0.0.1", stranded)).await.expect("holds the port");
    let g = gateway_waiting(home.path(), Duration::ZERO).await;
    assert_eq!(g.recovered_ports(), Vec::<u16>::new(), "held at start, so not bound yet");
    drop(predecessor);
    g.keep("chat-h", launch(home.path())).unwrap();
    let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "harness"}}});
    served_again(&g, stranded).await;
    let answer = rpc_at(&g, stranded, "chat-h", init).await;
    assert_eq!(
        answer.pointer("/result/serverInfo/name"),
        Some(&json!("fake")),
        "the old port answers once it is let go, instead of ECONNREFUSED"
    );
}

/// Waits until the gateway serves `port` again, on its own record of the port rather than a probe
/// connection of the test's own. Also when the port was free at start: a parallel test's momentary
/// bind may take it between `free_port` and the gateway's start, and the rebind then picks it up.
async fn served_again(g: &Gateway, port: u16) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while g.recovered_ports() != vec![port] {
        assert!(Instant::now() < deadline, "the old port was never bound again: ECONNREFUSED");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}
