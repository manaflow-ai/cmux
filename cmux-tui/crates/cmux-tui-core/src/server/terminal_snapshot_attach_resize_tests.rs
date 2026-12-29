use super::*;
use crate::resource::TerminalPublicId;
use crate::terminal_host_protocol::{
    FLAG_COLORS_FOLLOW, Frame, MAX_FRAME_PAYLOAD, MessageKind, read_frame, write_frame,
};
use crate::terminal_host_runtime::encode_terminal_color_overrides;
use ghostty_vt::TerminalColorOverrides;
use std::sync::Arc;

#[test]
fn snapshot_attach_with_initial_size_waits_for_hosted_pty_resize() {
    const TERMINAL: &str = "term_0123456789abcdef0123456789abcdef";
    const TARGET_COLS: u16 = 132;
    const TARGET_ROWS: u16 = 41;

    let mux = Mux::new_for_test("snapshot-attach-settle-hosted", SurfaceOptions::default());
    let terminal = TerminalPublicId::parse(TERMINAL.to_string()).unwrap();
    let (surface, mut host) =
        crate::surface::hosted_surface_for_clipboard_test(&mux, terminal.clone());
    mux.install_live_terminal_runtime_for_test(&terminal, surface.clone()).unwrap();
    let placed = surface.id;

    host.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    host.set_write_timeout(Some(Duration::from_secs(5))).unwrap();

    let (viewer_size_seen_tx, viewer_size_seen_rx) = std::sync::mpsc::channel();
    let (release_resize_tx, release_resize_rx) = std::sync::mpsc::channel();

    let host_thread = std::thread::spawn(move || {
        while let Some(frame) = read_frame(&mut host, MAX_FRAME_PAYLOAD).expect("host read") {
            if frame.kind == MessageKind::ViewerSize && frame.payload.len() >= 4 {
                let cols = u16::from_le_bytes([frame.payload[0], frame.payload[1]]);
                let rows = u16::from_le_bytes([frame.payload[2], frame.payload[3]]);
                if (cols, rows) == (TARGET_COLS, TARGET_ROWS) {
                    viewer_size_seen_tx.send(()).expect("signal viewer size");
                    release_resize_rx.recv().expect("wait to release host resize");
                    let mut payload = Vec::new();
                    payload.extend_from_slice(&cols.to_le_bytes());
                    payload.extend_from_slice(&rows.to_le_bytes());
                    payload.extend_from_slice(&0u32.to_le_bytes()); // empty replay
                    payload.extend_from_slice(&0u16.to_le_bytes()); // kitty aliases
                    payload.extend_from_slice(&8u16.to_le_bytes()); // cell_w
                    payload.extend_from_slice(&16u16.to_le_bytes()); // cell_h
                    for _ in 0..4 {
                        payload.extend_from_slice(&0u64.to_le_bytes());
                    }
                    payload.extend_from_slice(&0u32.to_le_bytes());
                    for _ in 0..4 {
                        payload.extend_from_slice(
                            &ghostty_vt::KittyImageIdCursors::DEFAULT_NEXT_IMAGE_ID.to_le_bytes(),
                        );
                    }
                    let mut resize = Frame::new(MessageKind::Resized, payload);
                    resize.flags = FLAG_COLORS_FOLLOW;
                    resize.sequence = 1;
                    write_frame(&mut host, &resize).expect("host write resized");
                    let mut colors = Frame::new(
                        MessageKind::Colors,
                        encode_terminal_color_overrides(&TerminalColorOverrides::default()),
                    );
                    colors.sequence = 2;
                    write_frame(&mut host, &colors).expect("host write colors");
                    break;
                }
            }
        }
        host
    });

    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let version = ghostty_vt::snapshot_version();
    let (reply_tx, reply_rx) = std::sync::mpsc::channel();
    let mux_for_attach = Arc::clone(&mux);
    let attach_thread = std::thread::spawn(move || {
        let reply = handle_command(
            &mux_for_attach,
            client,
            command(json!({
                "cmd": "attach-surface",
                "surface": placed,
                "cols": TARGET_COLS,
                "rows": TARGET_ROWS,
                "snapshot": "ghostsnp",
                "snapshot_version": version,
            })),
            &writer,
        )
        .unwrap();
        reply_tx.send(reply).expect("send attach reply");
    });

    viewer_size_seen_rx.recv_timeout(Duration::from_secs(5)).expect("host received ViewerSize");
    assert!(
        reply_rx.try_recv().is_err(),
        "attach-surface must wait for hosted resize before returning"
    );
    release_resize_tx.send(()).expect("release host resize");
    let reply = reply_rx.recv_timeout(Duration::from_secs(5)).expect("attach reply");
    attach_thread.join().expect("attach thread");
    assert!(reply.is_object());

    let first = next_event(&outbound, Duration::from_secs(5)).expect("first snapshot");
    assert_eq!(first["event"], "snapshot", "{first}");
    assert_eq!(first["phase"], "ready", "{first}");
    assert_eq!(
        (first["cols"].as_u64(), first["rows"].as_u64()),
        (Some(u64::from(TARGET_COLS)), Some(u64::from(TARGET_ROWS))),
        "first READY snapshot must wait for hosted PTY initial resize to settle"
    );

    let _host = host_thread.join().expect("host thread");
    disconnect_client(&mux, client, false);
    mux.shutdown();
}

/// A Mac viewer can attach before its first backing cell measurement.
#[test]
fn cell_pixel_update_reaches_a_live_kitty_viewer_without_a_grid_resize() {
    let (mux, surface) = quiet_surface_with_image("snapshot-cell-pixels-live", 24, 12, false);
    let (writer, outbound, client) = attach_local_history_viewer(&mux, &surface);
    let first = drain_ready_and_history(&outbound);
    let update = handle_command(
        &mux,
        client,
        command(json!({"cmd": "set-cell-pixels", "width_px": 17, "height_px": 37})),
        &writer,
    )
    .unwrap();
    assert_eq!(update["failures"], json!([]));
    let ready = next_event(&outbound, Duration::from_secs(5)).expect("updated cell geometry");
    assert_eq!(ready["phase"], "ready");
    assert_eq!(ready["history"], "local");
    assert_eq!(ready["generation"], first["generation"].as_u64().unwrap() + 1);
    for key in ["cols", "rows", "offset"] {
        assert_eq!(ready[key], first[key], "{key}");
    }
    let host = surface.encode_terminal_snapshot(ghostty_vt::SnapshotPhase::Ready).unwrap();
    assert!(data(&ready) == host, "the viewer gets the new backing dimensions");
    surface
        .with_terminal(|term| {
            let scene = term.kitty_graphics_snapshot().unwrap();
            let image = scene.placements.first().expect("4 by 2 cell placement");
            assert_eq!((image.pixel_width, image.pixel_height), (4 * 17, 2 * 37));
        })
        .unwrap();
    disconnect_client(&mux, client, false);
    mux.shutdown();
}
