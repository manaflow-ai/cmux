use std::io::Read;
use std::net::{TcpListener, TcpStream};
use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::time::Instant;

use crate::server::bounded_outbound::{
    BoundedOutbound, OutboundItem, SynchronizedTcpStream, write_line_outbound_item,
};
use crate::server::render_messages::AttachWireShape;
use crate::server::render_service::RenderService;
use crate::server::terminal_colors::terminal_colors_json;
use crate::surface::snapshot_attach::{
    LocalReadySnapshot, TerminalSnapshotDigest, TerminalSnapshotFrame,
};
use crate::{AttachFrame, Rgb, TerminalColors};
use ghostty_vt::{CursorShape, KittyImageAlias, KittyReplayState, ScreenDigest};
use serde_json::json;

fn populated_colors() -> TerminalColors {
    let mut palette = [None; 256];
    for (idx, slot) in palette.iter_mut().enumerate() {
        *slot = Some(Rgb {
            r: (idx as u8).wrapping_mul(7),
            g: (idx as u8).wrapping_mul(13),
            b: (idx as u8).wrapping_mul(29),
        });
    }
    TerminalColors {
        fg: Some(Rgb { r: 0xe6, g: 0xed, b: 0xf3 }),
        bg: Some(Rgb { r: 0x0d, g: 0x11, b: 0x17 }),
        cursor: Some(Rgb { r: 0x58, g: 0xa6, b: 0xff }),
        selection_bg: Some(Rgb { r: 0x26, g: 0x4f, b: 0x78 }),
        selection_fg: Some(Rgb { r: 0xff, g: 0xff, b: 0xff }),
        palette,
        cursor_style: Some(CursorShape::Bar),
        cursor_blink: Some(true),
        fg_override: Some(Rgb { r: 0xf0, g: 0xf6, b: 0xfc }),
        bg_override: None,
        cursor_override: Some(Rgb { r: 0x79, g: 0xc0, b: 0xff }),
    }
}

fn make_snapshot_frame(payload_len: usize, history_len: usize) -> TerminalSnapshotFrame {
    let data: Vec<u8> = (0..payload_len).map(|i| ((i * 31 + 17) & 0xff) as u8).collect();
    let history: Vec<u8> = b"user@host:~/project$ cargo test --release\r\n   Compiling cmux-tui-core v0.1.0\r\n"
        .iter()
        .copied()
        .cycle()
        .take(history_len)
        .collect();
    TerminalSnapshotFrame {
        generation: 19,
        offset: 1_234_567_890,
        version: 4,
        cols: 200,
        rows: 60,
        colors: populated_colors(),
        marker_epoch: 12,
        active_top_marker: 9876,
        data,
        history,
    }
}

fn make_digest() -> TerminalSnapshotDigest {
    let mut sha256 = [0u8; 32];
    for (i, b) in sha256.iter_mut().enumerate() {
        *b = (i as u8).wrapping_mul(11).wrapping_add(3);
    }
    let row_hashes: Vec<u64> = (0..60u64)
        .map(|r| 0x9e37_79b9_7f4a_7c15_u64.wrapping_mul(r + 1))
        .collect();
    TerminalSnapshotDigest {
        generation: 19,
        offset: 1_234_567_890,
        version: 4,
        sha256,
        screen: Some(ScreenDigest {
            version: 1,
            alternate: false,
            cols: 200,
            rows: 60,
            cursor_x: 12,
            cursor_y: 44,
            row_hashes,
        }),
    }
}

fn run_unix_burst(bursts: usize, items_per_burst: usize) -> (std::time::Duration, usize) {
    let service = RenderService::new();
    let outbound = Arc::new(BoundedOutbound::default());
    let overflow = service.serialize_control(&json!({"event": "overflow"})).unwrap();
    let streams: Vec<_> = (1..=32u64).map(|id| super::OutboundStream::new(id, overflow.clone())).collect();

    let sample_line = service
        .serialize_control(&json!({
            "event": "output",
            "surface": 42,
            "generation": 19,
            "offset": 1234567,
            "data": "aGVsbG8gd29ybGQgZnJvbSBjbXV4IHRlcm1pbmFsIHN0cmVhbQo="
        }))
        .unwrap();
    let sample_payload: Vec<u8> = (0..1024).map(|i| (i & 0xff) as u8).collect();
    let sample_frame = service.output_frame(0, 1024, &sample_payload).unwrap();

    let (mut daemon_side, mut client_side) = UnixStream::pair().unwrap();
    let reader = std::thread::spawn(move || {
        let mut buf = [0u8; 65536];
        let mut total = 0usize;
        loop {
            match client_side.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => total += n,
                Err(_) => break,
            }
        }
        total
    });

    let start = Instant::now();
    for _ in 0..bursts {
        for i in 0..items_per_burst {
            if i % 2 == 0 {
                outbound.push_regular(sample_line.clone(), &streams[i % streams.len()]).unwrap();
            } else {
                outbound.push_frame_backpressured(sample_frame.clone(), &streams[i % streams.len()]).unwrap();
            }
        }
        let mut drained = 0usize;
        while drained < items_per_burst {
            let item = outbound.recv().unwrap();
            write_line_outbound_item(&mut daemon_side, item).unwrap();
            drained += 1;
        }
    }
    let elapsed = start.elapsed();
    drop(daemon_side);
    let bytes = reader.join().unwrap();
    (elapsed, bytes)
}

fn run_ws_burst(bursts: usize, items_per_burst: usize) -> (std::time::Duration, usize) {
    let service = RenderService::new();
    let outbound = Arc::new(BoundedOutbound::default());
    let overflow = service.serialize_control(&json!({"event": "overflow"})).unwrap();
    let stream = super::OutboundStream::new(1, overflow);
    let sample_line = service
        .serialize_control(&json!({
            "event": "output",
            "surface": 42,
            "generation": 19,
            "offset": 1234567,
            "data": "aGVsbG8gd29ybGQgZnJvbSBjbXV4IHRlcm1pbmFsIHN0cmVhbQo="
        }))
        .unwrap();

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let reader = std::thread::spawn(move || {
        let mut client = TcpStream::connect(addr).unwrap();
        let mut buf = [0u8; 65536];
        let mut total = 0usize;
        loop {
            match client.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => total += n,
                Err(_) => break,
            }
        }
        total
    });
    let (server_tcp, _) = listener.accept().unwrap();
    let _ = server_tcp.set_nodelay(true);
    let mut ws = SynchronizedTcpStream::new(server_tcp);

    let start = Instant::now();
    for _ in 0..bursts {
        for _ in 0..items_per_burst {
            outbound.push_regular(sample_line.clone(), &stream).unwrap();
        }
        let mut drained = 0usize;
        while drained < items_per_burst {
            match outbound.recv().unwrap() {
                OutboundItem::Text(text) => {
                    let res = ws.write_websocket_text(&text);
                    text.note_written(res.is_ok());
                    res.unwrap();
                }
                _ => unreachable!(),
            }
            drained += 1;
        }
    }
    let elapsed = start.elapsed();
    drop(ws);
    let bytes = reader.join().unwrap();
    (elapsed, bytes)
}

#[test]
#[ignore = "wave86_bench"]
fn wave86_strace_unix_burst() {
    let (elapsed, bytes) = run_unix_burst(32, 64);
    println!("STRACE_UNIX_BURST us={} bytes={}", elapsed.as_micros(), bytes);
}

#[test]
#[ignore = "wave86_bench"]
fn wave86_strace_ws_burst() {
    let (elapsed, bytes) = run_ws_burst(32, 64);
    println!("STRACE_WS_BURST us={} bytes={}", elapsed.as_micros(), bytes);
}

#[test]
#[ignore = "wave86_bench"]
fn wave86_bench_all() {
    let service = RenderService::new();
    let colors = populated_colors();

    // 1. Unix outbound burst (64 bursts x 64 mixed lines+frames = 4,096 items)
    let (unix_dur, unix_bytes) = run_unix_burst(64, 64);

    // 2. WebSocket outbound burst (32 bursts x 64 lines = 2,048 frames)
    let (ws_dur, ws_bytes) = run_ws_burst(32, 64);

    // 3. serialize_snapshot_output 64 KiB plain (1000 rounds)
    let output_64k: Vec<u8> = (0..64 * 1024).map(|i| (i % 251) as u8).collect();
    let t0 = Instant::now();
    let mut snap_plain_bytes = 0usize;
    for r in 0..1000u64 {
        let txt = service.serialize_snapshot_output(42, &output_64k, 7, r * 65536, None).unwrap();
        snap_plain_bytes += std::hint::black_box(txt.len());
    }
    let snap_plain_dur = t0.elapsed();

    // 4. serialize_snapshot_output 4 KiB + 256-color palette (2000 rounds)
    let output_4k: Vec<u8> = (0..4096).map(|i| (i % 251) as u8).collect();
    let t0 = Instant::now();
    let mut snap_color_bytes = 0usize;
    for r in 0..2000u64 {
        let c = terminal_colors_json(colors, true);
        let txt = service.serialize_snapshot_output(42, &output_4k, 7, r * 4096, Some(&c)).unwrap();
        snap_color_bytes += std::hint::black_box(txt.len());
    }
    let snap_color_dur = t0.elapsed();

    // 5. serialize_attach_frame suite (Output 64K, OutputWithColors 4K, ResizedWithColors 64K, ColorsChanged) x 300
    let shape = AttachWireShape { color_overrides: true, pending_sequence: true, stamp: None };
    let f_out = AttachFrame::Output(output_64k.clone());
    let f_out_c = AttachFrame::OutputWithColors {
        output: output_4k.clone(),
        colors: Box::new(colors),
    };
    let f_res_c = AttachFrame::ResizedWithColors {
        cols: 200,
        rows: 60,
        replay: output_64k.clone().into(),
        kitty_image_aliases: (0..16)
            .map(|i| KittyImageAlias { image_id: i + 1, image_number: i + 100 })
            .collect(),
        kitty_state: KittyReplayState::default(),
        colors: Box::new(colors),
        pending_sequence: b"\x1b[38;2;10;20;30".to_vec().into(),
        history_rows_omitted: Some(420),
    };
    let f_col = AttachFrame::ColorsChanged(Arc::new(colors));
    let t0 = Instant::now();
    let mut attach_bytes = 0usize;
    for _ in 0..300 {
        attach_bytes += std::hint::black_box(service.serialize_attach_frame(42, &f_out, shape).unwrap().len());
        attach_bytes += std::hint::black_box(service.serialize_attach_frame(42, &f_out_c, shape).unwrap().len());
        attach_bytes += std::hint::black_box(service.serialize_attach_frame(42, &f_res_c, shape).unwrap().len());
        attach_bytes += std::hint::black_box(service.serialize_attach_frame(42, &f_col, shape).unwrap().len());
    }
    let attach_dur = t0.elapsed();

    // 6. terminal_snapshot READY (256K x 100) + local_ready (128K x 100) + history chunk (256K x 50) + digest (60 rows x 2000)
    let frame_256k = make_snapshot_frame(256 * 1024, 0);
    let t0 = Instant::now();
    let mut ready_bytes = 0usize;
    for _ in 0..100 {
        let v = super::snapshot_json(42, &frame_256k);
        ready_bytes += std::hint::black_box(service.serialize(&v).unwrap().len());
    }
    let ready_dur = t0.elapsed();

    let local_ready = LocalReadySnapshot {
        frame: make_snapshot_frame(128 * 1024, 0),
        history_rows: 10_000,
        history_digest: [0xab; 32].to_vec(),
    };
    let t0 = Instant::now();
    let mut local_bytes = 0usize;
    for _ in 0..100 {
        let v = super::local_snapshot_json(42, &local_ready);
        local_bytes += std::hint::black_box(service.serialize(&v).unwrap().len());
    }
    let local_dur = t0.elapsed();

    let history_template = make_snapshot_frame(0, 256 * 1024);
    let t0 = Instant::now();
    let mut hist_bytes = 0usize;
    for _ in 0..50 {
        let mut f = TerminalSnapshotFrame {
            history: history_template.history.clone(),
            ..make_snapshot_frame(0, 0)
        };
        let mut tail = super::PendingTail::of(&mut f);
        let (v, _) = tail.next_chunk(42).unwrap().unwrap();
        hist_bytes += std::hint::black_box(service.serialize(&v).unwrap().len());
    }
    let hist_dur = t0.elapsed();

    let digest = make_digest();
    let t0 = Instant::now();
    let mut digest_bytes = 0usize;
    for _ in 0..2000 {
        let v = super::digest_json(42, &digest);
        digest_bytes += std::hint::black_box(service.serialize(&v).unwrap().len());
    }
    let digest_dur = t0.elapsed();

    // 7. Small control replies (20,000 rounds)
    let reply = json!({
        "id": 12345,
        "ok": true,
        "data": {
            "surface": 42,
            "workspace": 7,
            "cols": 200,
            "rows": 60,
            "status": "accepted",
            "revision": 9182
        }
    });
    let t0 = Instant::now();
    let mut ctrl_bytes = 0usize;
    for _ in 0..20_000 {
        ctrl_bytes += std::hint::black_box(service.serialize_control(&reply).unwrap().len());
    }
    let ctrl_dur = t0.elapsed();

    println!("METRIC unix_outbound_burst_us={} bytes={}", unix_dur.as_micros(), unix_bytes);
    println!("METRIC ws_outbound_burst_us={} bytes={}", ws_dur.as_micros(), ws_bytes);
    println!("METRIC snap_output_64k_plain_us={} bytes={}", snap_plain_dur.as_micros(), snap_plain_bytes);
    println!("METRIC snap_output_4k_colors_us={} bytes={}", snap_color_dur.as_micros(), snap_color_bytes);
    println!("METRIC attach_frame_suite_us={} bytes={}", attach_dur.as_micros(), attach_bytes);
    println!("METRIC snapshot_ready_256k_us={} bytes={}", ready_dur.as_micros(), ready_bytes);
    println!("METRIC snapshot_local_128k_us={} bytes={}", local_dur.as_micros(), local_bytes);
    println!("METRIC snapshot_history_256k_us={} bytes={}", hist_dur.as_micros(), hist_bytes);
    println!("METRIC snapshot_digest_60r_us={} bytes={}", digest_dur.as_micros(), digest_bytes);
    println!("METRIC control_reply_small_us={} bytes={}", ctrl_dur.as_micros(), ctrl_bytes);
}
