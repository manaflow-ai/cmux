//! cmux#64680: `Service::MuxControl` reads the daemon Unix socket with
//! `read_until(b'\n')`. Every client and server boundary strips non-line-framed
//! capabilities (`attach-frames-v1`) from v1 `set-client-info` and v2
//! `client.metadata.update`, handles embedded `\n` segments, and rejects split
//! `CMXL` lines so binary `0xFF` OUTPUT frames can never stall single-keystroke
//! echo.

use std::sync::Arc;
use std::time::Duration;
#[cfg(unix)]
use tempfile::tempdir;
#[cfg(unix)]
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
#[cfg(unix)]
use tokio::sync::{mpsc, oneshot};

use super::tests::endpoint_pair;
use super::*;
use crate::service::{EndpointRole, ServiceMultiplexer};

/// `Service::MuxControl` server half strips `attach-frames-v1` (literal and
/// unicode-escaped) on unstamped sessions (`mux_role: None`) so a single
/// keystroke echo arrives immediately without waiting for a second keystroke.
#[tokio::test]
#[cfg(unix)]
async fn mux_control_server_strips_attach_frames_so_single_keystroke_echo_does_not_stall() {
    let directory = tempdir().unwrap();
    let path = directory.path().join("mux.sock");
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    let (seen_caps_tx, seen_caps_rx) = oneshot::channel::<Vec<String>>();
    let fake = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let (read_half, mut write_half) = socket.into_split();
        let mut reader = BufReader::new(read_half);
        let mut frames_enabled = false;
        let mut seen_caps_tx = Some(seen_caps_tx);
        let mut line = String::new();
        loop {
            line.clear();
            let count = reader.read_line(&mut line).await.unwrap();
            if count == 0 {
                break;
            }
            let request: serde_json::Value = serde_json::from_str(&line).unwrap();
            let id = request["id"].clone();
            match request["cmd"].as_str() {
                Some("set-client-info") => {
                    let caps: Vec<String> = request["capabilities"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|cap| cap.as_str().map(str::to_owned))
                        .collect();
                    frames_enabled = caps.iter().any(|cap| cap == "attach-frames-v1");
                    if let Some(tx) = seen_caps_tx.take() {
                        let _ = tx.send(caps);
                    }
                    let mut reply =
                        serde_json::to_vec(&serde_json::json!({"id": id, "ok": true, "data": {}}))
                            .unwrap();
                    reply.push(b'\n');
                    write_half.write_all(&reply).await.unwrap();
                }
                Some("send") => {
                    let mut reply =
                        serde_json::to_vec(&serde_json::json!({"id": id, "ok": true, "data": {}}))
                            .unwrap();
                    reply.push(b'\n');
                    write_half.write_all(&reply).await.unwrap();
                    if frames_enabled {
                        // Exact `attach-frames-v1` OUTPUT frame for `b"a"`: 16-byte header + payload, no `\n`.
                        let mut frame = Vec::with_capacity(17);
                        frame.push(0xFF);
                        frame.push(1);
                        frame.extend_from_slice(&0_u16.to_le_bytes());
                        frame.extend_from_slice(&1_u32.to_le_bytes());
                        frame.extend_from_slice(&0_u64.to_le_bytes());
                        frame.push(b'a');
                        write_half.write_all(&frame).await.unwrap();
                    } else {
                        let mut output = serde_json::to_vec(&serde_json::json!({
                            "event": "output",
                            "surface": 1,
                            "data": "YQ==",
                        }))
                        .unwrap();
                        output.push(b'\n');
                        write_half.write_all(&output).await.unwrap();
                    }
                }
                other => panic!("unexpected daemon command: {other:?}"),
            }
        }
    });

    let (client_endpoint, daemon_endpoint) = endpoint_pair();
    let client_mux = ServiceMultiplexer::new(client_endpoint, EndpointRole::Client);
    let daemon_mux = ServiceMultiplexer::new(daemon_endpoint, EndpointRole::Daemon);
    let stream = client_mux.open(Service::MuxControl, BTreeMap::new()).await.unwrap();
    let incoming = daemon_mux.accept().await.unwrap().unwrap();
    let serve = tokio::spawn(DaemonServices::serve_mux_control_with_budget(
        Some(path),
        // Unstamped session (e.g. enrolled device or trusted-network peer): no carrier-role stamp.
        None,
        incoming.stream,
        MuxUploadBudget::new(),
        false,
    ));

    // Wait for all three lane `opened` markers before sending commands.
    let mut opened = 0_u8;
    while opened != 0b111 {
        let chunk = tokio::time::timeout(Duration::from_secs(2), stream.receive())
            .await
            .expect("opened marker")
            .unwrap()
            .unwrap();
        if serde_json::from_slice::<serde_json::Value>(&chunk.payload)
            .is_ok_and(|answer| answer["type"] == "opened")
        {
            opened |= match chunk.lane {
                Lane::Interactive => 0b001,
                Lane::Control => 0b010,
                Lane::Bulk => 0b100,
                Lane::Tunnel => panic!("unexpected tunnel open"),
            };
        }
    }

    // Raw client (simulating a pre-#71945 app or external peer) advertises `attach-frames-v1`
    // both literally and with a JSON unicode escape, waits for its `set-client-info` reply on
    // `Lane::Control` (so ordering never relies on cross-lane FIFO), then sends one keystroke.
    let set_info = concat!(
        r#"{"id":1,"cmd":"set-client-info","name":"old-client","capabilities":"#,
        r#"["view-attachment-lease-v1","attach-frames-v1","\u0061ttach-frames-v1"]}"#,
        "\n",
    );
    for packet in crate::mux_codec::encode_line(1, set_info.as_bytes()).unwrap() {
        stream.send_on(Lane::Control, packet).await.unwrap();
    }

    let mut assembler = crate::mux_codec::MuxLineAssembler::<()>::default();
    let info_reply = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let chunk = stream.receive().await.unwrap().expect("stream ended early");
            if chunk.payload.is_empty() {
                continue;
            }
            if let Some(assembled) =
                assembler.push_retaining(chunk.lane, chunk.payload, ()).unwrap()
            {
                let value: serde_json::Value = serde_json::from_slice(assembled.payload()).unwrap();
                return (assembled.lane(), value);
            }
        }
    })
    .await
    .expect("set-client-info reply timed out");
    assert_eq!(info_reply.0, Lane::Control);
    assert_eq!(info_reply.1["id"], 1);
    assert_eq!(info_reply.1["ok"], true);

    let send_key = b"{\"id\":2,\"cmd\":\"send\",\"surface\":1,\"bytes\":\"YQ==\"}\n";
    for packet in crate::mux_codec::encode_line(2, send_key).unwrap() {
        stream.send_on(Lane::Interactive, packet).await.unwrap();
    }

    // Both the `send` reply (`Lane::Interactive`) and the single keystroke's echo (`Lane::Bulk`)
    // must arrive without a second keystroke to flush them.
    let (send_reply, echo) = tokio::time::timeout(Duration::from_secs(2), async {
        let mut send_reply = None;
        let mut echo = None;
        while send_reply.is_none() || echo.is_none() {
            let chunk = stream.receive().await.unwrap().expect("stream ended early");
            if chunk.payload.is_empty() {
                continue;
            }
            if let Some(assembled) =
                assembler.push_retaining(chunk.lane, chunk.payload, ()).unwrap()
            {
                let value: serde_json::Value = serde_json::from_slice(assembled.payload()).unwrap();
                if value["id"] == 2 {
                    send_reply = Some((assembled.lane(), value));
                } else if value["event"] == "output" {
                    echo = Some((assembled.lane(), value));
                }
            }
        }
        (send_reply.unwrap(), echo.unwrap())
    })
    .await
    .expect("single keystroke echo stalled on Service::MuxControl");
    assert_eq!(send_reply.0, Lane::Interactive);
    assert_eq!(send_reply.1["ok"], true);
    assert_eq!(echo.0, Lane::Bulk);
    assert_eq!(echo.1["data"], "YQ==");

    let seen_caps = tokio::time::timeout(Duration::from_secs(2), seen_caps_rx)
        .await
        .expect("daemon did not receive set-client-info")
        .unwrap();
    assert_eq!(seen_caps, vec!["view-attachment-lease-v1".to_owned()]);

    serve.abort();
    fake.abort();
    let _ = serve.await;
    let _ = fake.await;
    client_mux.shutdown().await;
    daemon_mux.shutdown().await;
}

/// v2 `cmux.protocol/2` `client.metadata.update` and crafted multi-line or
/// split `CMXL` uploads cannot smuggle `attach-frames-v1` past
/// `Service::MuxControl`.
#[tokio::test]
#[cfg(unix)]
async fn mux_control_strips_attach_frames_from_v2_metadata_and_rejects_split_cmxl() {
    let directory = tempdir().unwrap();
    let path = directory.path().join("mux.sock");
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    let (lines_tx, mut lines_rx) = mpsc::unbounded_channel::<serde_json::Value>();
    let fake = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut reader = BufReader::new(socket);
        let mut line = String::new();
        loop {
            line.clear();
            let count = reader.read_line(&mut line).await.unwrap();
            if count == 0 {
                break;
            }
            if let Ok(value) = serde_json::from_str::<serde_json::Value>(&line) {
                let _ = lines_tx.send(value);
            }
        }
    });

    let (client_endpoint, daemon_endpoint) = endpoint_pair();
    let client_mux = ServiceMultiplexer::new(client_endpoint, EndpointRole::Client);
    let daemon_mux = ServiceMultiplexer::new(daemon_endpoint, EndpointRole::Daemon);
    let stream = client_mux.open(Service::MuxControl, BTreeMap::new()).await.unwrap();
    let incoming = daemon_mux.accept().await.unwrap().unwrap();
    let serve = tokio::spawn(DaemonServices::serve_mux_control_with_budget(
        Some(path),
        None,
        incoming.stream,
        MuxUploadBudget::new(),
        false,
    ));

    let mut opened = 0_u8;
    while opened != 0b111 {
        let chunk = tokio::time::timeout(Duration::from_secs(2), stream.receive())
            .await
            .expect("opened marker")
            .unwrap()
            .unwrap();
        if serde_json::from_slice::<serde_json::Value>(&chunk.payload)
            .is_ok_and(|answer| answer["type"] == "opened")
        {
            opened |= match chunk.lane {
                Lane::Interactive => 0b001,
                Lane::Control => 0b010,
                Lane::Bulk => 0b100,
                Lane::Tunnel => panic!("unexpected tunnel open"),
            };
        }
    }

    // 1. Multi-line `CMXL` payload packing `ping` + v2 `client.metadata.update` (with non-string
    //    `cmd` so a strict parser would fail) must still strip `attach-frames-v1`.
    let packed = concat!(
        r#"{"id":1,"cmd":"ping"}"#,
        "\n",
        r#"{"protocol":"cmux.protocol/2","type":"request","id":"v2-1","cmd":123,"#,
        r#""operation":"client.metadata.update","params":{"machine":"current","session":"current","#,
        r#""client":"current","capabilities":["conversation-tabs-v1","attach-frames-v1"]}}"#,
        "\n",
    );
    for packet in crate::mux_codec::encode_line(1, packed.as_bytes()).unwrap() {
        stream.send_on(Lane::Control, packet).await.unwrap();
    }

    let first = tokio::time::timeout(Duration::from_secs(2), lines_rx.recv())
        .await
        .expect("first line")
        .unwrap();
    assert_eq!(first["cmd"], "ping");
    let second = tokio::time::timeout(Duration::from_secs(2), lines_rx.recv())
        .await
        .expect("v2 line")
        .unwrap();
    assert_eq!(second["operation"], "client.metadata.update");
    assert_eq!(second["params"]["capabilities"], serde_json::json!(["conversation-tabs-v1"]));

    // 2. Splitting one `set-client-info` line across two `CMXL` messages (first lacking `\n`)
    //    must be rejected before the second fragment can complete it on the daemon socket.
    let part1 = br#"{"id":2,"cmd":"set-client-info","#;
    let part2 = b"\"capabilities\":[\"attach-frames-v1\"]}\n";
    for packet in crate::mux_codec::encode_line(2, part1).unwrap() {
        stream.send_on(Lane::Control, packet).await.unwrap();
    }
    for packet in crate::mux_codec::encode_line(3, part2).unwrap() {
        stream.send_on(Lane::Control, packet).await.unwrap();
    }
    let serve_result = tokio::time::timeout(Duration::from_secs(2), serve)
        .await
        .expect("server did not reject split CMXL line")
        .unwrap();
    assert!(
        matches!(
            serve_result,
            Err(ServicesError::MuxCodec(crate::mux_codec::MuxCodecError::InvalidPacket))
        ),
        "expected InvalidPacket on split CMXL line, got {serve_result:?}"
    );

    fake.abort();
    let _ = fake.await;
    client_mux.shutdown().await;
    daemon_mux.shutdown().await;
}

/// The client bridge (`OpenedMuxControl::bridge`) also strips `attach-frames-v1`
/// before crossing the link, protecting an older remote daemon from any local
/// client connecting to `cmux remote connect`'s socket.
#[tokio::test]
#[cfg(unix)]
async fn mux_control_client_bridge_strips_attach_frames_before_crossing_link() {
    let (client_endpoint, daemon_endpoint) = endpoint_pair();
    let client_mux = ServiceMultiplexer::new(client_endpoint, EndpointRole::Client);
    let daemon_mux = ServiceMultiplexer::new(daemon_endpoint, EndpointRole::Daemon);

    let remote = tokio::spawn(async move {
        let incoming = daemon_mux.accept().await.unwrap().unwrap();
        let stream = Arc::new(incoming.stream);
        send_opened_with(&stream, Lane::Interactive, false).await.unwrap();
        let mut assembler = crate::mux_codec::MuxLineAssembler::<()>::with_maximum(
            crate::mux_codec::MAX_MUX_UPLOAD_LINE_BYTES,
        );
        let mut received = Vec::new();
        while received.len() < 2 {
            let chunk = stream.receive().await.unwrap().expect("stream closed");
            if chunk.payload.is_empty() {
                continue;
            }
            if let Some(assembled) =
                assembler.push_retaining(chunk.lane, chunk.payload, ()).unwrap()
            {
                let value: serde_json::Value = serde_json::from_slice(assembled.payload()).unwrap();
                received.push(value);
            }
        }
        (received, stream, daemon_mux)
    });

    let opened = crate::bridge::OpenedMuxControl::open(&client_mux).await.unwrap();
    let (mut app, bridge_side) = tokio::io::duplex(64 * 1024);
    let (bridge_reader, bridge_writer) = tokio::io::split(bridge_side);
    let bridge = tokio::spawn(opened.bridge(bridge_reader, bridge_writer));

    let v1_line = concat!(
        r#"{"id":7,"cmd":"set-client-info","name":"local-cli","capabilities":"#,
        r#"["view-attachment-lease-v1","attach-frames-v1","\u0061ttach-frames-v1"]}"#,
        "\n",
    );
    let v2_line = concat!(
        r#"{"protocol":"cmux.protocol/2","type":"request","id":"v2-bridge","cmd":123,"#,
        r#""operation":"client.metadata.update","params":{"machine":"current","session":"current","#,
        r#""client":"current","capabilities":["conversation-tabs-v1","attach-frames-v1"]}}"#,
        "\n",
    );
    app.write_all(v1_line.as_bytes()).await.unwrap();
    app.write_all(v2_line.as_bytes()).await.unwrap();

    let (forwarded, _remote_stream, daemon_mux) =
        tokio::time::timeout(Duration::from_secs(2), remote)
            .await
            .expect("remote never received lines")
            .unwrap();
    assert_eq!(forwarded[0]["id"], 7);
    assert_eq!(forwarded[0]["name"], "local-cli");
    assert_eq!(forwarded[0]["capabilities"], serde_json::json!(["view-attachment-lease-v1"]));
    assert_eq!(forwarded[1]["operation"], "client.metadata.update");
    assert_eq!(forwarded[1]["params"]["capabilities"], serde_json::json!(["conversation-tabs-v1"]));

    bridge.abort();
    let _ = bridge.await;
    drop(_remote_stream);
    client_mux.shutdown().await;
    daemon_mux.shutdown().await;
}

/// The embedded `MuxLineClient` also strips `attach-frames-v1` before crossing
/// `Service::MuxControl`.
#[tokio::test]
async fn mux_line_client_strips_attach_frames_before_crossing_link() {
    let (client_endpoint, daemon_endpoint) = endpoint_pair();
    let client_mux = ServiceMultiplexer::new(client_endpoint, EndpointRole::Client);
    let daemon_mux = ServiceMultiplexer::new(daemon_endpoint, EndpointRole::Daemon);

    let remote = tokio::spawn(async move {
        let incoming = daemon_mux.accept().await.unwrap().unwrap();
        let stream = Arc::new(incoming.stream);
        send_opened_with(&stream, Lane::Interactive, false).await.unwrap();
        let mut assembler = crate::mux_codec::MuxLineAssembler::<()>::with_maximum(
            crate::mux_codec::MAX_MUX_UPLOAD_LINE_BYTES,
        );
        loop {
            let chunk = stream.receive().await.unwrap().expect("stream closed");
            if chunk.payload.is_empty() {
                continue;
            }
            if let Some(assembled) =
                assembler.push_retaining(chunk.lane, chunk.payload, ()).unwrap()
            {
                let value: serde_json::Value = serde_json::from_slice(assembled.payload()).unwrap();
                let reply = b"{\"id\":9,\"ok\":true,\"data\":{}}\n";
                for packet in crate::mux_codec::encode_line(1, reply).unwrap() {
                    stream.send_on(Lane::Control, packet).await.unwrap();
                }
                return (value, stream, daemon_mux);
            }
        }
    });

    let client = crate::MuxLineClient::open(&client_mux).await.unwrap();
    let reply = tokio::time::timeout(
        Duration::from_secs(2),
        client.request(&serde_json::json!({
            "id": 9,
            "cmd": "set-client-info",
            "name": "embedded",
            "capabilities": ["view-attachment-lease-v1", "attach-frames-v1"],
        })),
    )
    .await
    .expect("embedded client did not receive reply")
    .unwrap();
    assert_eq!(reply["ok"], true);

    let (forwarded, _remote_stream, daemon_mux) =
        tokio::time::timeout(Duration::from_secs(2), remote)
            .await
            .expect("remote never received set-client-info")
            .unwrap();
    assert_eq!(forwarded["id"], 9);
    assert_eq!(forwarded["name"], "embedded");
    assert_eq!(forwarded["capabilities"], serde_json::json!(["view-attachment-lease-v1"]));

    client.close().await.unwrap();
    drop(_remote_stream);
    client_mux.shutdown().await;
    daemon_mux.shutdown().await;
}
