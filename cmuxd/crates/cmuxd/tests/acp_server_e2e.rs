//! End-to-end tests for `cmuxd`'s built-in ACP + `_acpmux/*` Unix socket + RFC 6455 WebSocket server.

use cmuxd::acp_server::{AcpServer, AcpServerConfig};
use cmuxd_net::connect_local_raw;
use serde_json::{Value, json};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpStream;
use tokio::sync::watch;

async fn ws_connect(addr: &str, token: &str, origin: &str) -> TcpStream {
    let mut stream = TcpStream::connect(addr).await.unwrap();
    let req = format!(
        "GET / HTTP/1.1\r\n\
         Host: {addr}\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
         Sec-WebSocket-Version: 13\r\n\
         Authorization: Bearer {token}\r\n\
         Origin: {origin}\r\n\r\n"
    );
    stream.write_all(req.as_bytes()).await.unwrap();
    stream.flush().await.unwrap();
    let mut buf = vec![0u8; 512];
    let n = stream.read(&mut buf).await.unwrap();
    let head = String::from_utf8_lossy(&buf[..n]);
    assert!(
        head.contains("101 Switching Protocols"),
        "upgrade failed: {head}"
    );
    assert!(
        head.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="),
        "RFC 6455 Sec-WebSocket-Accept mismatch: {head}"
    );
    stream
}

async fn ws_send_masked_text(stream: &mut TcpStream, text: &str) {
    let payload = text.as_bytes();
    let mask = [0x37u8, 0xfa, 0x21, 0x3d];
    let mut frame = Vec::with_capacity(payload.len() + 14);
    frame.push(0x81);
    if payload.len() < 126 {
        frame.push(0x80 | (payload.len() as u8));
    } else {
        frame.push(0x80 | 126);
        frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    }
    frame.extend_from_slice(&mask);
    for (i, &b) in payload.iter().enumerate() {
        frame.push(b ^ mask[i & 3]);
    }
    stream.write_all(&frame).await.unwrap();
    stream.flush().await.unwrap();
}

async fn ws_recv_text(stream: &mut TcpStream) -> Value {
    let mut hdr = [0u8; 2];
    tokio::time::timeout(Duration::from_secs(4), stream.read_exact(&mut hdr))
        .await
        .expect("ws read timeout")
        .unwrap();
    assert_eq!(hdr[0] & 0x0F, 0x1, "expected text frame");
    let mut len = (hdr[1] & 0x7F) as usize;
    if len == 126 {
        let mut ext = [0u8; 2];
        stream.read_exact(&mut ext).await.unwrap();
        len = u16::from_be_bytes(ext) as usize;
    }
    let mut payload = vec![0u8; len];
    stream.read_exact(&mut payload).await.unwrap();
    serde_json::from_slice(&payload).unwrap()
}

#[tokio::test]
async fn acp_server_websocket_auth_and_multiclient_fanout_e2e() {
    let dir = std::env::temp_dir().join(format!(
        "cmuxd_acp_srv_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    let sock = dir.join("acpmux.sock");

    let server = AcpServer::bind(&AcpServerConfig {
        home_dir: dir.clone(),
        socket_path: sock.clone(),
        listen_addr: "127.0.0.1:0".to_string(),
        ready_fd: None,
        person_key_fd: None,
        owner_app_pid: None,
    })
    .await
    .expect("bind AcpServer");

    let ready: Value = serde_json::from_str(&server.ready_line_json()).unwrap();
    assert_eq!(ready["ready"], true);
    let web_url = ready["webUrl"].as_str().unwrap().to_string();
    assert!(
        web_url.starts_with("http://127.0.0.1:"),
        "bad webUrl: {web_url}"
    );
    assert!(web_url.contains("/#token="));

    // Verify localapp.token file (64 lowercase hex chars) was written cleanly
    let local_tok = std::fs::read_to_string(dir.join("run/localapp.token"))
        .unwrap()
        .trim()
        .to_string();
    assert_eq!(local_tok.len(), 64);
    assert!(
        local_tok
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
    );

    let dash_tok = server.dashboard_token().to_string();
    let addr = web_url
        .trim_start_matches("http://")
        .split('/')
        .next()
        .unwrap()
        .to_string();
    let bound_sock = server.socket_path().to_path_buf();

    let (tx, rx) = watch::channel(false);
    let srv_handle = tokio::spawn(server.run_until_shutdown(rx));

    // 1. Unauthorized WebSocket connection MUST be rejected with 401
    {
        let mut bad = TcpStream::connect(&addr).await.unwrap();
        bad.write_all(
            b"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nAuthorization: Bearer wrong\r\nOrigin: cmux-agent://pane\r\n\r\n",
        )
        .await
        .unwrap();
        let mut resp = [0u8; 64];
        let n = bad.read(&mut resp).await.unwrap();
        assert!(String::from_utf8_lossy(&resp[..n]).contains("401 Unauthorized"));
    }

    // 2. Authenticated WebSocket client (`cmux-agent://pane`) initializes with `localAppToken`
    let mut ws = ws_connect(&addr, &dash_tok, "cmux-agent://pane").await;
    ws_send_masked_text(
        &mut ws,
        &json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": { "_meta": { "acpmux": { "localAppToken": local_tok } } }
        })
        .to_string(),
    )
    .await;
    let init_rep = ws_recv_text(&mut ws).await;
    assert_eq!(init_rep["result"]["_meta"]["acpmux"]["localApp"], true);
    assert_eq!(init_rep["result"]["serverInfo"]["name"], "cmuxd");

    // 3. Create session via WebSocket
    ws_send_masked_text(
        &mut ws,
        &json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/new",
            "params": { "harness": "mock", "title": "WS Chat", "cwd": "/tmp" }
        })
        .to_string(),
    )
    .await;
    let new_rep = ws_recv_text(&mut ws).await;
    let sid = new_rep["result"]["sessionId"].as_str().unwrap().to_string();

    // 4. Second client connects over Unix socket (`ChatsFeed` + live attach fan-out!)
    let unix = connect_local_raw(&bound_sock).await.unwrap();
    let (ur, mut uw) = tokio::io::split(unix);
    let mut ubr = BufReader::new(ur);
    uw.write_all(
        format!(
            "{}\n{}\n",
            json!({"jsonrpc":"2.0","id":10,"method":"_acpmux/chats_watch","params":{}}),
            json!({"jsonrpc":"2.0","id":11,"method":"_acpmux/attach","params":{"sessionId":sid}})
        )
        .as_bytes(),
    )
    .await
    .unwrap();
    uw.flush().await.unwrap();

    let mut uline = String::new();
    ubr.read_line(&mut uline).await.unwrap();
    let watch_rep: Value = serde_json::from_str(&uline).unwrap();
    assert_eq!(watch_rep["result"]["watching"], true);
    assert_eq!(watch_rep["result"]["chats"].as_array().unwrap().len(), 1);

    uline.clear();
    ubr.read_line(&mut uline).await.unwrap();
    let attach_rep: Value = serde_json::from_str(&uline).unwrap();
    assert_eq!(attach_rep["id"], 11);

    // 5. Send prompt over WebSocket -> BOTH WebSocket and Unix socket receive live `session/update`!
    ws_send_masked_text(
        &mut ws,
        &json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "session/prompt",
            "params": { "sessionId": sid, "prompt": [{ "type": "text", "text": "fanout-check" }] }
        })
        .to_string(),
    )
    .await;

    let mut ws_saw_text = false;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        let m = ws_recv_text(&mut ws).await;
        if m.get("method").and_then(Value::as_str) == Some("session/update")
            && m.pointer("/params/update/content/text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .contains("fanout-check")
        {
            ws_saw_text = true;
            break;
        }
    }
    assert!(
        ws_saw_text,
        "WebSocket client did not receive live session/update"
    );

    let mut unix_saw_text = false;
    let deadline2 = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline2 {
        uline.clear();
        let n = tokio::time::timeout(Duration::from_secs(2), ubr.read_line(&mut uline))
            .await
            .unwrap()
            .unwrap();
        if n == 0 {
            break;
        }
        let m: Value = serde_json::from_str(&uline).unwrap();
        if m.get("method").and_then(Value::as_str) == Some("session/update")
            && m.pointer("/params/update/content/text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .contains("fanout-check")
        {
            unix_saw_text = true;
            break;
        }
    }
    assert!(
        unix_saw_text,
        "Unix socket subscriber did not receive live fan-out"
    );

    let _ = tx.send(true);
    drop(ws);
    drop(uw);
    srv_handle.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}
