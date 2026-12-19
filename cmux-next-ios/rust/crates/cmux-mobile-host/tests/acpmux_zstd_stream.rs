//! A chat's history through this host's `acpmux` splice, on a real link: a phone that asks for
//! the zstd stream (`zstd-stream-v2`) reads every acpmux message back from one stream, and a
//! page the Mac already sent costs almost nothing again; a phone before it (`compression:
//! "deflate"` only) gets deflate envelopes and text exactly as before.
//!
//! The bytes one phone read here are the Swift transport test's fixture
//! (`CmuxMobileKit/Tests/CmuxMobileLiveTests/AcpmuxZstdStreamFixture.swift`): the Mac's real
//! frames, read by the phone's Rust reader and its Swift joiner. `CMUX_UPDATE_LINK_FIXTURES=1`
//! rewrites it.

use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use bytes::Bytes;
use cmux_mobile_host::config::{AcpmuxTarget, ServiceConfig};
use cmux_mobile_host::host::{AnswerContext, IceSource, serve_signaling};
use cmux_mobile_link::stream_zstd::{MARKER, StreamReader};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{
    Channel, ChannelEvent, DialOptions, Link, LinkConfig, SignalingClient, TransportKind,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::time::timeout;
use tokio_tungstenite::tungstenite::Message;

/// A chat's events `from..to`, with what a long chat repeats: the same files read, the same
/// output.
fn events(from: usize, to: usize) -> Vec<Value> {
    (from..to)
        .map(|i| {
            let file = ["src/link.rs", "src/services.rs", "Sources/App/ChatView.swift", "tests/host.rs"][i % 4];
            json!({"at": 1_797_566_388_833u64 + i as u64 * 977, "dir": "mux", "kind": "tool_call_update", "seq": i,
                "msg": {"toolCallId": format!("toolu_{:024x}", i * 7919), "status": "completed", "title": format!("Read {file}"),
                    "content": [{"type": "text", "text": (0..24).map(|line| format!("{line:>5}\tlet step_{} = read(\"{file}\");\n", (line * 31 + i / 4) % 89)).collect::<String>()}]}})
        })
        .collect()
}

/// acpmux as far as this test needs: a request with `params.page = [from, to]` is answered with
/// those events, anything else with `{}`.
async fn stand_in_acpmux() -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("ws://{}/", listener.local_addr().unwrap());
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let Ok(socket) = tokio_tungstenite::accept_async(stream).await else { return };
                let (mut sink, mut source) = socket.split();
                while let Some(Ok(Message::Text(text))) = source.next().await {
                    let Ok(request) = serde_json::from_str::<Value>(&text) else { continue };
                    let result = match request["params"]["page"]
                        .as_array()
                        .map(|page| (page[0].as_u64().unwrap() as usize, page[1].as_u64().unwrap() as usize))
                    {
                        Some((from, to)) => json!({"events": events(from, to)}),
                        None => json!({}),
                    };
                    let answer = json!({"jsonrpc": "2.0", "id": request["id"], "result": result});
                    let _ = sink.send(Message::Text(answer.to_string().into())).await;
                }
            });
        }
    });
    url
}

struct Rig {
    _server: FakeSignaling,
    _dirs: tempfile::TempDir,
    link: Link,
}

async fn rig() -> Rig {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let dirs = tempfile::tempdir().unwrap();
    let services = ServiceConfig {
        chief_socket: None,
        tui_socket_dir: dirs.path().to_path_buf(),
        default_session: "main".into(),
        default_socket: None,
        file_roots: Vec::new(),
        acpmux: AcpmuxTarget::Fixed { url: stand_in_acpmux().await, token: None },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: dirs.path().join("uploads"),
        browser: cmux_mobile_host::browser::BrowserConfig::default(),
        surface: cmux_mobile_host::surface::SurfaceConfig::default(),
    };
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
    tokio::spawn(serve_signaling(
        mac,
        AnswerContext {
            owner_user_id: "alice".into(),
            services: Arc::new(services),
            ice: IceSource::Fixed(Vec::new()),
            include_loopback: true,
            exclude_cgnat: false,
            mailbox: None,
            session_exposure: None,
        },
    ));
    let phone_id = uuid::Uuid::new_v4().to_string();
    let phone = SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
    let connected = cmux_mobile_link::dial::connect(
        &phone,
        &mac_id,
        TransportKind::WireGuard,
        &DialOptions { include_loopback: true, timeout: Duration::from_secs(20), ..DialOptions::default() },
        LinkConfig::default(),
    )
    .await
    .expect("dial");
    Rig { _server: server, _dirs: dirs, link: connected.link }
}

fn ask(id: u64, page: Option<(usize, usize)>) -> Bytes {
    let params = page.map_or_else(|| json!({}), |(from, to)| json!({"page": [from, to]}));
    Bytes::from(json!({"jsonrpc": "2.0", "id": id, "method": "initialize", "params": params}).to_string())
}

/// The next message through `reader`, and the link bytes it took (all its frames).
async fn next_message(channel: &mut Channel, reader: &mut StreamReader) -> (Vec<u8>, Vec<u8>) {
    let mut wire = Vec::new();
    let mut out = Vec::new();
    while out.is_empty() {
        match timeout(Duration::from_secs(20), channel.recv()).await.expect("in time") {
            Some(ChannelEvent::Data(bytes)) => {
                wire.extend_from_slice(&bytes);
                reader.feed(&bytes, &mut out).expect("the stream reads");
            }
            other => panic!("unexpected channel event: {other:?}"),
        }
    }
    assert_eq!(out.len(), 1, "one message at a time");
    (out.remove(0), wire)
}

const NEW_PHONE: &str = r#"{"compression": "deflate", "compressions": "zstd-stream-v2,deflate"}"#;

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_phone_that_asks_reads_the_chat_through_one_zstd_stream_and_a_repeat_is_nearly_free() {
    let rig = rig().await;
    let mut channel = rig.link.open("acpmux", serde_json::from_str(NEW_PHONE).unwrap()).await.unwrap();
    let mut reader = StreamReader::new();
    // A small answer, a page of about 1.6 MB (several blocking-thread envelopes' worth), a
    // second page, and the first page again (a chat opened a second time).
    let asks = [(1, None), (2, Some((0, 1200))), (3, Some((1200, 1500))), (4, Some((0, 1200)))];
    let mut wire_sizes = Vec::new();
    for (id, page) in asks {
        channel.send(ask(id, page)).await.unwrap();
        let (text, wire) = next_message(&mut channel, &mut reader).await;
        assert_eq!(wire[0], MARKER, "every message goes in the stream");
        let value: Value = serde_json::from_slice(&text).expect("JSON");
        assert_eq!(value["id"], id);
        let want = page.map_or(0, |(from, to)| to - from);
        assert_eq!(value["result"]["events"].as_array().map_or(0, Vec::len), want);
        if let Some((from, to)) = page {
            assert_eq!(value["result"]["events"], Value::Array(events(from, to)));
        }
        wire_sizes.push((text.len(), wire.len()));
    }
    assert_eq!(reader.chose_stream(), Some(true));
    let (page_text, page_wire) = wire_sizes[1];
    assert!(page_wire * 8 < page_text, "the page: {page_wire} bytes on the link for {page_text}");
    let (again_text, again_wire) = wire_sizes[3];
    assert!(again_wire * 200 < again_text, "the page again: {again_wire} bytes for {again_text}");
}

/// The phone before the stream: deflate envelopes for long messages, text for short ones,
/// byte for byte what the host sent before the stream existed.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_phone_that_asks_only_for_deflate_gets_it_as_before() {
    let rig = rig().await;
    let mut channel = rig.link.open("acpmux", json!({"compression": "deflate"})).await.unwrap();
    channel.send(ask(1, None)).await.unwrap();
    let small = match timeout(Duration::from_secs(20), channel.recv()).await.expect("in time") {
        Some(ChannelEvent::Data(bytes)) => bytes,
        other => panic!("unexpected {other:?}"),
    };
    assert_eq!(serde_json::from_slice::<Value>(&small).unwrap()["id"], 1, "a short answer is text");
    channel.send(ask(2, Some((0, 100)))).await.unwrap();
    let mut envelope = Vec::new();
    loop {
        match timeout(Duration::from_secs(20), channel.recv()).await.expect("in time") {
            Some(ChannelEvent::Data(bytes)) => envelope.extend_from_slice(&bytes),
            other => panic!("unexpected {other:?}"),
        }
        if envelope.len() >= 9
            && envelope.len() >= 9 + u32::from_be_bytes(envelope[5..9].try_into().unwrap()) as usize
        {
            break;
        }
    }
    assert_eq!(envelope[0], cmux_mobile_host::link_deflate::MARKER);
    let text_len = u32::from_be_bytes(envelope[1..5].try_into().unwrap()) as usize;
    let mut text = Vec::new();
    std::io::Read::read_to_end(&mut flate2::read::DeflateDecoder::new(&envelope[9..]), &mut text).unwrap();
    assert_eq!(text.len(), text_len);
    assert_eq!(
        serde_json::from_slice::<Value>(&text).unwrap()["result"]["events"],
        Value::Array(events(0, 100))
    );
}

/// The Swift transport test's fixture is the bytes a phone read from this host.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_swift_fixture_is_what_this_host_sends() {
    let rig = rig().await;
    let mut channel = rig.link.open("acpmux", serde_json::from_str(NEW_PHONE).unwrap()).await.unwrap();
    let mut reader = StreamReader::new();
    let mut messages = Vec::new();
    for (id, page) in [(1, Some((0, 60))), (2, None), (3, Some((0, 60))), (4, Some((60, 80)))] {
        channel.send(ask(id, page)).await.unwrap();
        messages.push(next_message(&mut channel, &mut reader).await);
    }
    let mut swift = String::from(
        "// Generated by cmux-next-ios/rust/crates/cmux-mobile-host/tests/acpmux_zstd_stream.rs\n\
         // (CMUX_UPDATE_LINK_FIXTURES=1 rewrites it); do not edit.\n\n\
         /// Four acpmux answers as the Mac's mobile host sent them on a channel opened with\n\
         /// `AcpmuxConnection.channelArgs`: one zstd stream, each message one envelope.\n\
         enum AcpmuxZstdStreamFixture {\n    \
         /// Each message's link bytes (all its frames), base64, in the order sent.\n    \
         static let wire: [String] = [\n",
    );
    for (_, wire) in &messages {
        swift.push_str(&format!("        \"{}\",\n", base64::engine::general_purpose::STANDARD.encode(wire)));
    }
    swift.push_str("    ]\n    /// Each message's JSON text: its length, SHA-256 (hex) and request id.\n    static let texts: [(bytes: Int, sha256: String, id: Int)] = [\n");
    for (index, (text, _)) in messages.iter().enumerate() {
        let sha: String = Sha256::digest(text).iter().map(|byte| format!("{byte:02x}")).collect();
        swift.push_str(&format!("        ({}, \"{sha}\", {}),\n", text.len(), index + 1));
    }
    swift.push_str("    ]\n}\n");
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../CmuxMobileKit/Tests/CmuxMobileLiveTests/AcpmuxZstdStreamFixture.swift"
    );
    if std::env::var_os("CMUX_UPDATE_LINK_FIXTURES").is_some() {
        std::fs::write(path, &swift).unwrap();
    }
    let checked_in = std::fs::read_to_string(path).unwrap_or_default();
    assert!(checked_in == swift, "the fixture is stale: CMUX_UPDATE_LINK_FIXTURES=1 rewrites it");
}
