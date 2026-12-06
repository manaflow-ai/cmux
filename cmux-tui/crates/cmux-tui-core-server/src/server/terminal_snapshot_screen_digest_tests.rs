//! T7 (digest self-repair): the idle `digest` carries the policy-free screen digest, over the raw v12 command
//! path with a captured connection writer (the stream a client reads).

use crate::server::MuxControlClientsExt as _;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::super::tests::captured_writer;
use super::super::{BoundedOutbound, ClientTransport, Command, disconnect_client, handle_command};
use cmux_tui_core::{Mux, SurfaceOptions};

fn command(value: Value) -> Command {
    Command::from_wire_value(value).expect("raw command")
}

/// The next stream event other than notifications, within `timeout`.
fn next_event(outbound: &BoundedOutbound, timeout: Duration) -> Option<Value> {
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(message) = outbound.try_pop() {
            let value: Value = serde_json::from_str(&message).expect("outbound JSON");
            if value["event"] != "notification" {
                return Some(value);
            }
            continue;
        }
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// The next idle `digest` on the stream, skipping output and the READY's history.
fn next_digest(outbound: &BoundedOutbound) -> Value {
    loop {
        let event = next_event(outbound, Duration::from_secs(6)).expect("output or digest");
        match event["event"].as_str() {
            Some("digest") => return event,
            Some("output" | "colors-changed" | "scroll-changed") => {}
            Some("snapshot") if event["phase"] == "history" => {}
            other => panic!("unexpected event {other:?}: {event}"),
        }
    }
}

/// T7 (digest self-repair): the idle digest carries the policy-free screen digest of the same terminal state
/// as its sha256, so a mirror that applies its own colors and cursor can compare it, and a one-cell change
/// changes exactly that row's hash.
#[test]
fn the_idle_digest_carries_the_screen_digest_and_names_a_changed_row() {
    // A program that prints nothing: every byte on the screen is one the test injected.
    let options = SurfaceOptions {
        command: Some(vec!["/bin/sh".into(), "-c".into(), "exec sleep 600".into()]),
        ..SurfaceOptions::default()
    };
    let mux = Mux::new_for_test("snapshot-screen-digest", options);
    let surface = mux.new_workspace(None, None).unwrap();
    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let version = ghostty_vt::snapshot_version();
    handle_command(
        &mux,
        client,
        command(json!({
            "cmd": "attach-surface", "surface": surface.id,
            "snapshot": "ghostsnp", "snapshot_version": version,
        })),
        &writer,
    )
    .unwrap();
    let first = next_event(&outbound, Duration::from_secs(5)).expect("snapshot");
    assert_eq!(first["event"], "snapshot", "{first}");

    surface.inject_output_for_test(b"\x1b[2J\x1b[H\x1b[31mfirst row\x1b[m\r\nsecond row");
    let digest = next_digest(&outbound);
    let screen = &digest["screen"];
    assert_eq!(
        screen["version"].as_u64(),
        Some(u64::from(ghostty_vt::SCREEN_DIGEST_VERSION)),
        "{digest}"
    );
    assert_eq!(screen["alt"], false);
    let rows = screen["rows"].as_u64().expect("rows");
    assert!(screen["cols"].as_u64().is_some_and(|cols| cols > 0), "{screen}");
    assert_eq!(screen["cursor"], json!([10, 1]), "{screen}");
    let hashes: Vec<String> = screen["row_hashes"]
        .as_array()
        .expect("row_hashes")
        .iter()
        .map(|hash| hash.as_str().expect("hex").to_owned())
        .collect();
    assert_eq!(hashes.len() as u64, rows);
    assert!(
        hashes.iter().all(|hash| hash.len() == 16 && hash.chars().all(|c| c.is_ascii_hexdigit()))
    );
    // The same values the host computes now, at the same position.
    let host = mux.surface(surface.id).expect("surface").snapshot_digest().expect("host digest");
    let host_screen = host.screen.expect("host screen digest");
    assert_eq!(host.offset, digest["offset"].as_u64().unwrap());
    assert_eq!(
        host_screen.row_hashes.iter().map(|h| format!("{h:016x}")).collect::<Vec<_>>(),
        hashes
    );

    // One cell of the first row changes (the cursor goes back where it was): only row 0's hash changes.
    surface.inject_output_for_test(b"\x1b[1;1HF\x1b[2;11H");
    let after = next_digest(&outbound);
    let changed: Vec<String> = after["screen"]["row_hashes"]
        .as_array()
        .expect("row_hashes")
        .iter()
        .map(|hash| hash.as_str().expect("hex").to_owned())
        .collect();
    let differing: Vec<usize> = (0..hashes.len()).filter(|&i| hashes[i] != changed[i]).collect();
    assert_eq!(differing, vec![0], "{after}");
    assert_eq!(after["screen"]["cursor"], json!([10, 1]));
    assert_ne!(after["sha256"], digest["sha256"]);

    disconnect_client(&mux, client, false);
    mux.shutdown();
}
