use super::super::tests::{free_port, gateway_waiting, keep_record, launch, rpc_at};
use serde_json::json;
use std::time::{Duration, Instant};
use tokio::net::TcpListener;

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
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if tokio::net::TcpStream::connect(("127.0.0.1", stranded)).await.is_ok() {
            let answer = rpc_at(&g, stranded, "chat-h", init).await;
            assert_eq!(answer.pointer("/result/serverInfo/name"), Some(&json!("fake")));
            return;
        }
        assert!(Instant::now() < deadline, "the old port never answered: ECONNREFUSED");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}
