//! A Chief phone call end to end on this Mac's side, with everything else faked locally: the
//! call room (a WebSocket that plays the carrier), the Chief conversation owner (a Unix socket),
//! the transcription server and the mobile API (one local HTTP server), and `say` (a script
//! that writes a fixed WAV). Nothing leaves the machine.

use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use cmux_mobile_host::auth::{TokenSource, Tokens};
use cmux_mobile_host::chief_phone::{self, HostContext, media, wav};
use cmux_mobile_link::signaling::ChiefCall;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio_tungstenite::tungstenite::Message;

/// What the fakes saw.
#[derive(Default)]
struct Seen {
    /// Every `conversation-op` the Chief owner got.
    ops: Vec<Value>,
    /// Paths the HTTP server answered.
    http: Vec<String>,
    deleted: Vec<String>,
    uploads: usize,
}

type Shared = Arc<Mutex<Seen>>;

fn tone(amplitude: f64, frames: usize) -> Vec<i16> {
    (0..160 * frames)
        .map(|i| (amplitude * (i as f64 * 2.0 * std::f64::consts::PI * 300.0 / 8000.0).sin()) as i16)
        .collect()
}

/// The Chief owner: one Chief conversation; a caller line gets a reply turn as events.
async fn chief_owner(path: PathBuf, seen: Shared) {
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    loop {
        let Ok((socket, _)) = listener.accept().await else { return };
        let seen = Arc::clone(&seen);
        tokio::spawn(async move {
            let (read, mut write) = socket.into_split();
            let mut lines = BufReader::new(read).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let request: Value = serde_json::from_str(&line).unwrap();
                let id = request["id"].clone();
                let mut out = Vec::new();
                match request["cmd"].as_str().unwrap() {
                    "subscribe" => out.push(json!({"id": id, "ok": true, "data": {}})),
                    "conversation-list" => out.push(json!({"id": id, "ok": true, "data": {"conversations": [
                        {"id": "conv_CHIEF", "created_at": "2026-12-01T00:00:00.000Z",
                         "participants": [{"id": "user_local"}, {"id": "agent_mux"}]}]}})),
                    "conversation-attachment-upload" => {
                        seen.lock().unwrap().uploads += 1;
                        out.push(json!({"id": id, "ok": true, "data": {"upload": "u1", "received": 0, "stored": null}}));
                    }
                    "conversation-op" => {
                        seen.lock().unwrap().ops.push(request.clone());
                        out.push(json!({"id": id, "ok": true, "data": {"rev": 10, "seq": 10, "replayed": false,
                            "change": {"kind": "message", "message": {"id": "msg_10", "seq": 10, "author": "user_local"}}}}));
                        let text =
                            request.pointer("/op/parts/0/text").and_then(Value::as_str).unwrap_or_default();
                        if !text.starts_with("Voicemail") {
                            out.push(json!({"event": "conversation-typing", "conversation": "conv_CHIEF", "participant": "agent_mux", "on": true}));
                            out.push(json!({"event": "conversation-changed", "conversation": "conv_CHIEF", "rev": 11, "transaction": null,
                                "change": {"kind": "message", "message": {"id": "msg_11", "seq": 11, "author": "agent_mux",
                                    "answers": ["msg_10"], "parts": [{"type": "text", "text": "**Yes.** All checks passed."}]}}}));
                            out.push(json!({"event": "conversation-typing", "conversation": "conv_CHIEF", "participant": "agent_mux", "on": false}));
                        }
                    }
                    other => panic!("unexpected owner command {other}"),
                }
                for value in out {
                    let mut bytes = serde_json::to_vec(&value).unwrap();
                    bytes.push(b'\n');
                    write.write_all(&bytes).await.unwrap();
                }
            }
        });
    }
}

/// The transcription server and the mobile API's voicemail routes.
async fn http_server(listener: tokio::net::TcpListener, seen: Shared, heard: Arc<Mutex<VecDeque<String>>>) {
    let voicemail = wav::encode(&tone(4000.0, 150), 8000);
    loop {
        let Ok((mut socket, _)) = listener.accept().await else { return };
        let (seen, heard, voicemail) = (Arc::clone(&seen), Arc::clone(&heard), voicemail.clone());
        tokio::spawn(async move {
            let mut buffer = Vec::new();
            let mut chunk = [0u8; 8192];
            let head_end = loop {
                let n = socket.read(&mut chunk).await.unwrap();
                if n == 0 {
                    return;
                }
                buffer.extend_from_slice(&chunk[..n]);
                if let Some(at) = buffer.windows(4).position(|w| w == b"\r\n\r\n") {
                    break at + 4;
                }
            };
            let head = String::from_utf8_lossy(&buffer[..head_end]).to_string();
            let length: usize = head
                .lines()
                .find_map(|l| {
                    l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse().unwrap())
                })
                .unwrap_or(0);
            while buffer.len() < head_end + length {
                let n = socket.read(&mut chunk).await.unwrap();
                buffer.extend_from_slice(&chunk[..n]);
            }
            let body = &buffer[head_end..];
            let mut request_line = head.lines().next().unwrap().split(' ');
            let (method, path) =
                (request_line.next().unwrap().to_owned(), request_line.next().unwrap().to_owned());
            seen.lock().unwrap().http.push(format!("{method} {path}"));
            let (status, content_type, reply): (&str, &str, Vec<u8>) = match (method.as_str(), path.as_str())
            {
                ("POST", "/v1/audio/transcriptions") => {
                    assert!(body.windows(4).any(|w| w == b"RIFF"), "a WAV is uploaded");
                    let text = heard.lock().unwrap().pop_front().unwrap_or_default();
                    ("200 OK", "application/json", json!({"text": text}).to_string().into_bytes())
                }
                ("GET", "/v1/me/chief-phone/voicemails") => {
                    let gone = seen.lock().unwrap().deleted.contains(&"vm1".to_owned());
                    let list = if gone {
                        json!([])
                    } else {
                        json!([{"id": "vm1", "at": 1, "seconds": 3, "from_masked": "+1•••1234"}])
                    };
                    ("200 OK", "application/json", list.to_string().into_bytes())
                }
                ("GET", "/v1/me/chief-phone/voicemails/vm1/audio") => ("200 OK", "audio/wav", voicemail),
                ("DELETE", "/v1/me/chief-phone/voicemails/vm1") => {
                    seen.lock().unwrap().deleted.push("vm1".into());
                    ("200 OK", "application/json", b"{}".to_vec())
                }
                _ => ("404 Not Found", "application/json", b"{}".to_vec()),
            };
            let head = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                reply.len()
            );
            let _ = socket.write_all(head.as_bytes()).await;
            let _ = socket.write_all(&reply).await;
        });
    }
}

type Room = tokio_tungstenite::WebSocketStream<tokio::net::TcpStream>;

async fn accept_room(listener: &tokio::net::TcpListener) -> (Room, String) {
    let (tcp, _) = listener.accept().await.unwrap();
    let uri = Arc::new(Mutex::new(String::new()));
    let seen_uri = Arc::clone(&uri);
    #[allow(clippy::result_large_err)] // tungstenite's callback signature
    let callback =
        move |request: &tokio_tungstenite::tungstenite::handshake::server::Request,
              response: tokio_tungstenite::tungstenite::handshake::server::Response| {
            *seen_uri.lock().unwrap() = request.uri().to_string();
            Ok(response)
        };
    let ws = tokio_tungstenite::accept_hdr_async(tcp, callback).await.unwrap();
    let uri = uri.lock().unwrap().clone();
    (ws, uri)
}

async fn send_audio(room: &mut Room, pcm: &[i16]) {
    for frame in media::frames(pcm) {
        room.send(Message::text(media::media(Some("MZ1"), &frame))).await.unwrap();
    }
}

/// The bridge's frames until a `mark` that follows media, or the end.
async fn until_spoken(room: &mut Room) -> Vec<Value> {
    let mut frames = Vec::new();
    loop {
        let message =
            tokio::time::timeout(Duration::from_secs(20), room.next()).await.expect("the bridge went quiet");
        let Some(Ok(Message::Text(text))) = message else { panic!("the room closed: {message:?}") };
        let value: Value = serde_json::from_str(&text).unwrap();
        let done = value["event"] == "mark";
        frames.push(value);
        if done {
            return frames;
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_call_reaches_the_chief_and_back_a_second_is_declined_and_voicemail_drains() {
    let dir = tempfile::tempdir().unwrap();
    let seen: Shared = Arc::default();

    // `say`: a script that writes a 200 ms WAV wherever `-o` points.
    let speech = dir.path().join("speech.wav");
    std::fs::write(&speech, wav::encode(&tone(3000.0, 10), 8000)).unwrap();
    let say = dir.path().join("say");
    std::fs::write(
        &say,
        format!(
            "#!/bin/sh\nout=\"\"\nwhile [ $# -gt 0 ]; do case \"$1\" in -o) out=\"$2\"; shift 2;; *) shift;; esac; done\ncp '{}' \"$out\"\n",
            speech.display()
        ),
    )
    .unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&say, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    let http = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let http_url = format!("http://{}", http.local_addr().unwrap());
    let heard = Arc::new(Mutex::new(VecDeque::from([
        "is the build green".to_owned(),
        "call me back about the deploy".to_owned(),
    ])));
    tokio::spawn(http_server(http, Arc::clone(&seen), Arc::clone(&heard)));
    // SAFETY: set once, before this test starts anything that reads the environment; the only
    // test in this binary.
    unsafe {
        std::env::set_var("CMUX_CHIEF_PHONE_STT_URL", format!("{http_url}/v1"));
        std::env::set_var("CMUX_CHIEF_PHONE_SAY", &say);
        std::env::remove_var("CMUX_CHIEF_PHONE_ENGINE");
        std::env::remove_var("CMUX_CHIEF_PHONE");
    }

    let owner = dir.path().join("chief.sock");
    tokio::spawn(chief_owner(owner.clone(), Arc::clone(&seen)));
    for _ in 0..100 {
        if owner.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    chief_phone::install(HostContext {
        chief_socket: Some(owner.clone()),
        base_url: http_url.clone(),
        build_space: None,
        tokens: Arc::new(Tokens::new(TokenSource::Access("test-token".into()))),
    });

    let rooms = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let room_base = format!("ws://{}", rooms.local_addr().unwrap());
    let call = |id: &str| ChiefCall {
        call_id: id.into(),
        ticket: format!("ticket-{id}"),
        room_url: format!("{room_base}/v1/chief-phone/calls/{id}/mac"),
        from_masked: "+1•••1234".into(),
        started_at: None,
    };
    let first = tokio::spawn(chief_phone::answer(call("c1")));
    let (mut room, uri) = accept_room(&rooms).await;
    assert_eq!(uri, "/v1/chief-phone/calls/c1/mac?ticket=ticket-c1");

    // The carrier: connected, start, and the greeting comes back.
    room.send(Message::text(r#"{"event":"connected"}"#)).await.unwrap();
    room.send(Message::text(r#"{"event":"start","streamSid":"MZ1","start":{"streamSid":"MZ1"}}"#))
        .await
        .unwrap();
    let greeting = until_spoken(&mut room).await;
    assert_eq!(greeting.iter().filter(|f| f["event"] == "media").count(), 10);
    assert!(greeting.iter().all(|f| f["streamSid"] == "MZ1"));

    // A second call while this one is on: joined and left at once, with no audio.
    let second = tokio::spawn(chief_phone::answer(call("c2")));
    let (mut busy, uri) = accept_room(&rooms).await;
    assert_eq!(uri, "/v1/chief-phone/calls/c2/mac?ticket=ticket-c2");
    let left = tokio::time::timeout(Duration::from_secs(5), busy.next()).await.unwrap();
    assert!(matches!(left, Some(Ok(Message::Close(_))) | None | Some(Err(_))), "{left:?}");
    second.await.unwrap();

    // The caller asks; 600 ms of quiet settles the line.
    let line_at = std::time::Instant::now();
    send_audio(&mut room, &tone(6000.0, 25)).await;
    send_audio(&mut room, &vec![0i16; 160 * 35]).await;
    let mut reply = until_spoken(&mut room).await;
    let first_media = line_at.elapsed();
    reply.extend(until_spoken(&mut room).await);
    assert_eq!(reply.iter().filter(|f| f["event"] == "media").count(), 20, "two sentences, 200 ms each");
    assert!(first_media < Duration::from_secs(5), "first reply audio after {first_media:?}");
    {
        let seen = seen.lock().unwrap();
        let op = &seen.ops[0];
        assert_eq!(op["conversation"], "conv_CHIEF");
        assert_eq!(op["op"]["kind"], "message.send");
        assert_eq!(
            op["op"]["parts"][0],
            json!({"type": "text", "text": "is the build green", "via": "call"})
        );
        assert!(seen.http.contains(&"POST /v1/audio/transcriptions".to_owned()));
    }

    // The caller hangs up.
    room.send(Message::text(r#"{"event":"stop"}"#)).await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), first).await.unwrap().unwrap();

    // Voicemail left while the Mac was away: transcribed, posted with its audio, deleted.
    chief_phone::drain_voicemail(1).await;
    let seen = seen.lock().unwrap();
    let posted = seen.ops.last().unwrap();
    assert_eq!(posted["op"]["parts"][0]["type"], "attachment");
    assert_eq!(posted["op"]["parts"][0]["mime_type"], "audio/wav");
    assert_eq!(
        posted["op"]["parts"][1],
        json!({"type": "text", "text": "Voicemail from your phone, 0:03: call me back about the deploy", "via": "voicemail"})
    );
    assert_eq!(seen.deleted, ["vm1"]);
    assert!(seen.uploads >= 3, "begin, chunk, commit");
    assert!(heard.lock().unwrap().is_empty());
}
