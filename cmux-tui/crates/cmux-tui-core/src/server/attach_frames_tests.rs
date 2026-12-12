//! `attach-frames-v1` over the raw v12 command path: the bytes a client reads
//! from its socket, written by the connection's own line writer
//! (`write_line_outbound_item`), with and without the capability.

use std::collections::VecDeque;
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::tests::captured_writer;
use super::{
    BoundedOutbound, ClientTransport, Command, ConnectionSurfaceScheduler, MessageWriter,
    disconnect_client, handle_command, handle_connection_frame, write_line_outbound_item,
};
use crate::panic_free::RecoverPoison;
use crate::server::MuxClientRegistryExt as _;
use crate::{Mux, Surface, SurfaceOptions};
use cmux_link::token::VmKind;

const FRAMES: &str = "attach-frames-v1";

fn command(value: Value) -> Command {
    serde_json::from_value(value).expect("raw command")
}

/// A surface whose program prints nothing: every byte the viewer reads is
/// one the test injected.
fn quiet_surface(name: &str) -> (Arc<Mux>, Arc<Surface>) {
    let options = SurfaceOptions {
        command: Some(vec!["/bin/sh".into(), "-c".into(), "exec sleep 600".into()]),
        ..SurfaceOptions::default()
    };
    let mux = Mux::new_for_test(name, options);
    let surface = mux.new_workspace(None, None).unwrap();
    (mux, surface)
}

/// One message as a client cuts it from the socket.
#[derive(Debug)]
enum Message {
    Json(Value),
    Frame { kind: u8, stream: u16, offset: u64, payload: Vec<u8> },
}

/// The client end of a captured connection: the socket bytes the writer
/// thread would write, cut into JSON lines and `0xFF` frames.
struct Wire {
    outbound: Arc<BoundedOutbound>,
    bytes: Vec<u8>,
    messages: VecDeque<Message>,
}

impl Wire {
    fn new(outbound: Arc<BoundedOutbound>) -> Self {
        Self { outbound, bytes: Vec::new(), messages: VecDeque::new() }
    }

    /// Writes every queued item the way the connection's writer does.
    fn drain(&mut self) {
        loop {
            let item = {
                let mut state = self.outbound.state.lock().recover_poison();
                BoundedOutbound::pop_locked(&mut state)
            };
            // A backpressured sender waits for room in its stream.
            self.outbound.changed.notify_all();
            let Some(item) = item else { break };
            write_line_outbound_item(&mut self.bytes, item).expect("write to the wire");
        }
        self.cut();
    }

    fn cut(&mut self) {
        loop {
            match self.bytes.first() {
                None => return,
                Some(0xFF) => {
                    let Some(header) = self.bytes.get(..16) else { return };
                    let kind = header[1];
                    let stream = u16::from_le_bytes([header[2], header[3]]);
                    let len = u32::from_le_bytes(header[4..8].try_into().unwrap()) as usize;
                    let offset = u64::from_le_bytes(header[8..16].try_into().unwrap());
                    if self.bytes.len() < 16 + len {
                        return;
                    }
                    let payload = self.bytes[16..16 + len].to_vec();
                    self.bytes.drain(..16 + len);
                    self.messages.push_back(Message::Frame { kind, stream, offset, payload });
                }
                Some(_) => {
                    let Some(end) = self.bytes.iter().position(|byte| *byte == b'\n') else {
                        return;
                    };
                    let line: Vec<u8> = self.bytes.drain(..=end).collect();
                    let value: Value = serde_json::from_slice(&line[..end])
                        .unwrap_or_else(|error| panic!("a JSON line: {error}: {line:?}"));
                    self.messages.push_back(Message::Json(value));
                }
            }
        }
    }

    /// The next message other than a notification, within `timeout`.
    fn next(&mut self, timeout: Duration) -> Option<Message> {
        let deadline = Instant::now() + timeout;
        loop {
            self.drain();
            while let Some(message) = self.messages.pop_front() {
                if matches!(&message, Message::Json(value) if value["event"] == "notification") {
                    continue;
                }
                return Some(message);
            }
            if Instant::now() >= deadline {
                return None;
            }
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}

struct Viewer {
    client: u64,
    writer: MessageWriter,
    wire: Wire,
}

fn connect(mux: &Arc<Mux>, transport: ClientTransport, capabilities: &[&str]) -> Viewer {
    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(transport, writer.clone());
    if !capabilities.is_empty() {
        // The registry's filter `set-client-info` applies; the request's other gates (a
        // WebSocket's hello, the remote entry's admission) are not what this tests.
        let capabilities = capabilities.iter().map(|capability| capability.to_string()).collect();
        mux.control_clients()
            .set_info(client, Some("frames test".into()), None, Some(capabilities))
            .unwrap();
    }
    Viewer { client, writer, wire: Wire::new(outbound) }
}

/// Reads until `want` payload bytes arrived in OUTPUT frames, skipping JSON
/// events a quiet terminal may still send (`colors-changed`, history chunks).
/// Panics on an `output` JSON line: a frames client never gets one.
fn read_frames(wire: &mut Wire, want: usize) -> Vec<(u16, u64, Vec<u8>)> {
    let mut frames = Vec::new();
    let mut got = 0;
    while got < want {
        match wire.next(Duration::from_secs(5)).expect("an OUTPUT frame") {
            Message::Frame { kind, stream, offset, payload } => {
                assert_eq!(kind, 1, "OUTPUT");
                got += payload.len();
                frames.push((stream, offset, payload));
            }
            Message::Json(value) => {
                assert_ne!(value["event"], "output", "a frames client got JSON output: {value}");
                assert!(
                    value["event"] == "colors-changed"
                        || value["event"] == "scroll-changed"
                        || (value["event"] == "snapshot" && value["phase"] == "history"),
                    "unexpected event before the output: {value}"
                );
            }
        }
    }
    frames
}

/// Concatenated payloads, checking each frame starts where the last ended.
fn contiguous(frames: &[(u16, u64, Vec<u8>)], start: u64) -> Vec<u8> {
    let mut offset = start;
    let mut bytes = Vec::new();
    for (stream, frame_offset, payload) in frames {
        assert_eq!(*stream, 0, "the connection's only attach");
        assert_eq!(*frame_offset, offset, "offset of the first payload byte, contiguous");
        offset += payload.len() as u64;
        bytes.extend_from_slice(payload);
    }
    bytes
}

#[test]
fn a_frames_snapshot_viewer_gets_output_frames_in_stream_order() {
    let (mux, surface) = quiet_surface("attach-frames-snapshot");
    let mut viewer = connect(&mux, ClientTransport::Unix, &[FRAMES]);
    handle_command(
        &mux,
        viewer.client,
        command(json!({
            "cmd": "attach-surface", "surface": surface.id,
            "snapshot": "ghostsnp", "snapshot_version": ghostty_vt::snapshot_version(),
        })),
        &viewer.writer,
    )
    .unwrap();
    // The READY stays a JSON line; its offset is where the frames start.
    let ready = match viewer.wire.next(Duration::from_secs(5)).expect("READY") {
        Message::Json(value) => value,
        frame => panic!("READY first, got {frame:?}"),
    };
    assert_eq!(ready["event"], "snapshot", "{ready}");
    let start = ready["offset"].as_u64().expect("READY offset");

    let first = b"first frame bytes\r\n";
    surface.inject_output_for_test(first);
    let frames = read_frames(&mut viewer.wire, first.len());
    assert_eq!(contiguous(&frames, start), first);
    let after_first = start + first.len() as u64;

    // A JSON event between two outputs keeps its place in the stream.
    let reply = handle_command(
        &mux,
        viewer.client,
        command(json!({
            "cmd": "snapshot-request", "surface": surface.id,
            "reason": "digest_mismatch", "request_id": "between",
        })),
        &viewer.writer,
    )
    .unwrap();
    // Accepted now, or throttled after the first READY and fired at the interval's end:
    // either way the READY follows on the stream.
    assert!(reply["status"] == "accepted" || reply["status"] == "snapshot_throttled", "{reply}");
    let snapshot = loop {
        match viewer.wire.next(Duration::from_secs(5)).expect("the requested snapshot") {
            Message::Json(value) if value["event"] == "snapshot" && value["phase"] == "ready" => {
                break value;
            }
            Message::Json(value) => {
                assert_ne!(value["event"], "output", "{value}");
            }
            frame => panic!("no output was written, got {frame:?}"),
        }
    };
    assert_eq!(snapshot["offset"].as_u64(), Some(after_first), "{snapshot}");

    let second = b"second \x1b[1mframe\x1b[0m\r\n";
    surface.inject_output_for_test(second);
    let frames = read_frames(&mut viewer.wire, second.len());
    assert_eq!(contiguous(&frames, after_first), second);

    disconnect_client(&mux, viewer.client, false);
    mux.shutdown();
}

#[test]
fn a_frames_byte_viewer_gets_output_frames_at_the_stream_offset() {
    let (mux, surface) = quiet_surface("attach-frames-bytes");
    let mut viewer = connect(&mux, ClientTransport::Unix, &[FRAMES]);
    handle_command(
        &mux,
        viewer.client,
        command(json!({"cmd": "attach-surface", "surface": surface.id})),
        &viewer.writer,
    )
    .unwrap();
    match viewer.wire.next(Duration::from_secs(5)).expect("vt-state") {
        Message::Json(value) => assert_eq!(value["event"], "vt-state", "{value}"),
        frame => panic!("vt-state first, got {frame:?}"),
    }
    let (_, start) = surface.snapshot_stream_position().expect("a PTY");
    let chunks: [&[u8]; 3] = [b"one\r\n", b"two \xe2\x94\x80 and a split \xe2", b"\x94\x80\r\n"];
    for chunk in chunks {
        surface.inject_output_for_test(chunk);
    }
    let want: Vec<u8> = chunks.concat();
    let frames = read_frames(&mut viewer.wire, want.len());
    assert_eq!(contiguous(&frames, start), want, "raw bytes, a split UTF-8 sequence intact");

    disconnect_client(&mux, viewer.client, false);
    mux.shutdown();
}

#[test]
fn a_client_without_the_capability_reads_only_json_lines() {
    let (mux, surface) = quiet_surface("attach-frames-none");
    for snapshot in [true, false] {
        let mut viewer = connect(&mux, ClientTransport::Unix, &[]);
        let mut request = json!({"cmd": "attach-surface", "surface": surface.id});
        if snapshot {
            request["snapshot"] = json!("ghostsnp");
            request["snapshot_version"] = json!(ghostty_vt::snapshot_version());
        }
        handle_command(&mux, viewer.client, command(request), &viewer.writer).unwrap();
        surface.inject_output_for_test(b"json only\r\n");
        let output = loop {
            match viewer.wire.next(Duration::from_secs(5)).expect("an output event") {
                Message::Json(value) if value["event"] == "output" => break value,
                Message::Json(_) => {}
                frame => panic!("a frame without the capability: {frame:?}"),
            }
        };
        assert!(output["data"].is_string(), "{output}");
        disconnect_client(&mux, viewer.client, false);
    }
    mux.shutdown();
}

#[test]
fn only_a_local_unix_connection_negotiates_frames() {
    let (mux, _surface) = quiet_surface("attach-frames-transports");
    for (transport, granted) in [
        (ClientTransport::Unix, true),
        (ClientTransport::WebSocket, false),
        (ClientTransport::Remote, false),
    ] {
        let viewer = connect(&mux, transport, &[FRAMES]);
        assert_eq!(
            mux.control_clients().supports_capability(viewer.client, FRAMES),
            granted,
            "{}",
            transport.as_str()
        );
        disconnect_client(&mux, viewer.client, false);
    }
    mux.shutdown();
}

#[test]
fn carrier_role_and_owner_phone_unix_connections_never_negotiate_frames() {
    let (mux, _surface) = quiet_surface("attach-frames-carrier-stamped");
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    let stamps = [
        cmux_link::carrier_role::line(Some(VmKind::Owner)),
        cmux_link::carrier_role::line(Some(VmKind::Team)),
        cmux_link::carrier_role::line(None),
        cmux_link::owner_phone::line("install-phone"),
    ];
    for stamp in &stamps {
        // Stamped before set-client-info (the real `cmux-remote` MuxControl order).
        let viewer = connect(&mux, ClientTransport::Unix, &[]);
        handle_connection_frame(
            &mux,
            viewer.client,
            ClientTransport::Unix,
            stamp,
            &viewer.writer,
            &scheduler,
        );
        mux.control_clients()
            .set_info(viewer.client, Some("carrier".into()), None, Some(vec![FRAMES.into()]))
            .unwrap();
        assert!(
            !mux.control_clients().supports_capability(viewer.client, FRAMES),
            "stamp before set-client-info must refuse {FRAMES}: {stamp}"
        );
        disconnect_client(&mux, viewer.client, false);

        // Stamped after set-client-info: strips the already-negotiated capability.
        let late = connect(&mux, ClientTransport::Unix, &[FRAMES]);
        assert!(mux.control_clients().supports_capability(late.client, FRAMES));
        handle_connection_frame(
            &mux,
            late.client,
            ClientTransport::Unix,
            stamp,
            &late.writer,
            &scheduler,
        );
        assert!(
            !mux.control_clients().supports_capability(late.client, FRAMES),
            "stamp after set-client-info must strip {FRAMES}: {stamp}"
        );
        disconnect_client(&mux, late.client, false);
    }
    mux.shutdown();
}

#[test]
fn remote_device_unix_connections_never_negotiate_frames() {
    let (mux, surface) = quiet_surface("attach-frames-remote-device");
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));

    // `remote: true` and `attach-frames-v1` in the same `set-client-info`,
    // verified on the wire with a real `attach-surface` + PTY output.
    let mut same_call = connect(&mux, ClientTransport::Unix, &[]);
    handle_command(
        &mux,
        same_call.client,
        command(json!({
            "cmd": "set-client-info",
            "name": "remote-peer",
            "remote": true,
            "capabilities": [FRAMES],
        })),
        &same_call.writer,
    )
    .unwrap();
    assert!(
        !mux.control_clients().supports_capability(same_call.client, FRAMES),
        "remote: true in set-client-info must not grant {FRAMES}"
    );

    // A later `set-client-info` on an already-remote connection still refuses it.
    handle_command(
        &mux,
        same_call.client,
        command(json!({
            "cmd": "set-client-info",
            "capabilities": [FRAMES],
        })),
        &same_call.writer,
    )
    .unwrap();
    assert!(
        !mux.control_clients().supports_capability(same_call.client, FRAMES),
        "already-remote connection must never grant {FRAMES}"
    );
    handle_command(
        &mux,
        same_call.client,
        command(json!({"cmd": "attach-surface", "surface": surface.id})),
        &same_call.writer,
    )
    .unwrap();
    surface.inject_output_for_test(b"remote json only\r\n");
    let output = loop {
        match same_call.wire.next(Duration::from_secs(5)).expect("an output event") {
            Message::Json(value) if value["event"] == "output" => break value,
            Message::Json(_) => {}
            frame => panic!("remote Unix connection received binary frame: {frame:?}"),
        }
    };
    assert!(output["data"].is_string(), "{output}");
    disconnect_client(&mux, same_call.client, false);

    // Marking `remote: true` after `attach-frames-v1` was negotiated strips it.
    let late = connect(&mux, ClientTransport::Unix, &[FRAMES]);
    assert!(mux.control_clients().supports_capability(late.client, FRAMES));
    handle_command(
        &mux,
        late.client,
        command(json!({
            "cmd": "set-client-info",
            "remote": true,
        })),
        &late.writer,
    )
    .unwrap();
    assert!(
        !mux.control_clients().supports_capability(late.client, FRAMES),
        "late remote: true must strip {FRAMES}"
    );
    disconnect_client(&mux, late.client, false);

    // A phone-carrier connection (`cloud-mobile-chat-v1`) declared via either
    // v1 `set-client-info` or v2 `client.metadata.update` is marked remote on
    // Unix and must never negotiate `attach-frames-v1`.
    let phone = connect(&mux, ClientTransport::Unix, &[]);
    handle_command(
        &mux,
        phone.client,
        command(json!({
            "cmd": "set-client-info",
            "kind": "ios",
            "capabilities": ["cloud-mobile-chat-v1", FRAMES],
        })),
        &phone.writer,
    )
    .unwrap();
    assert!(
        !mux.control_clients().supports_capability(phone.client, FRAMES),
        "cloud-mobile-chat-v1 phone carrier must never negotiate {FRAMES}"
    );
    disconnect_client(&mux, phone.client, false);

    let v2_phone = connect(&mux, ClientTransport::Unix, &[]);
    let v2_update = json!({
        "protocol": "cmux.protocol/2",
        "type": "request",
        "id": "v2-phone-caps",
        "operation": "client.metadata.update",
        "params": {
            "machine": "current",
            "session": "current",
            "client": "current",
            "capabilities": ["cloud-mobile-chat-v1", FRAMES],
        },
    })
    .to_string();
    handle_connection_frame(
        &mux,
        v2_phone.client,
        ClientTransport::Unix,
        &v2_update,
        &v2_phone.writer,
        &scheduler,
    );
    assert!(
        super::incognito_remote::is_remote_device(&mux, v2_phone.client),
        "v2 client.metadata.update with cloud-mobile-chat-v1 must mark remote_device"
    );
    assert!(
        !mux.control_clients().supports_capability(v2_phone.client, FRAMES),
        "v2 client.metadata.update with cloud-mobile-chat-v1 must never negotiate {FRAMES}"
    );
    disconnect_client(&mux, v2_phone.client, false);
    mux.shutdown();
}
