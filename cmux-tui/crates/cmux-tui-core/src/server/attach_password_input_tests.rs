//! `password-input-v1`: a terminal's attach stream says when its program reads a password (canonical
//! mode, echo off) and when it stops, so the app can turn on secure keyboard entry and its badge.

use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::super::tests::captured_writer;
use super::super::{BoundedOutbound, ClientTransport, Command, disconnect_client, handle_command};
use crate::{Mux, SurfaceOptions};

/// The `active` of the next `password-input` line on the stream, within 10 s.
fn next_password_input(outbound: &BoundedOutbound) -> Option<bool> {
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        let Some(message) = outbound.try_pop() else {
            std::thread::sleep(Duration::from_millis(5));
            continue;
        };
        let value: Value = serde_json::from_str(&message).unwrap_or(Value::Null);
        if value["event"] == "password-input" {
            return value["active"].as_bool();
        }
    }
    None
}

#[test]
fn an_attached_terminal_hears_its_password_prompt_start_and_end() {
    // Attached first, then the program turns echo off: the change reaches the attach stream.
    let options = SurfaceOptions {
        command: Some(vec![
            "/bin/sh".into(),
            "-c".into(),
            "sleep 1; stty -echo; printf 'Password:'; sleep 1; stty echo; printf '\\r\\n'; exec sleep 600"
                .into(),
        ]),
        ..SurfaceOptions::default()
    };
    let mux = Mux::new("attach-password-input", options);
    let surface = mux.new_workspace(None, Some((40, 4))).expect("terminal");
    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let command: Command =
        serde_json::from_value(json!({"cmd": "attach-surface", "surface": surface.id}))
            .expect("raw command");
    handle_command(&mux, client, command, &writer).expect("attach");
    assert_eq!(next_password_input(&outbound), Some(true), "the prompt never reached the stream");
    assert_eq!(next_password_input(&outbound), Some(false), "the prompt's end never reached it");
    disconnect_client(&mux, client, false);
    mux.shutdown();
}

#[test]
fn an_attach_made_at_a_password_prompt_starts_with_it() {
    let options = SurfaceOptions {
        command: Some(vec![
            "/bin/sh".into(),
            "-c".into(),
            "stty -echo; printf 'Password:'; exec sleep 600".into(),
        ]),
        ..SurfaceOptions::default()
    };
    let mux = Mux::new("attach-password-input-late", options);
    let surface = mux.new_workspace(None, Some((40, 4))).expect("terminal");
    let deadline = Instant::now() + Duration::from_secs(10);
    while !mux.password_input_for_attach(surface.id) {
        assert!(Instant::now() < deadline, "the prompt never showed in the PTY");
        std::thread::sleep(Duration::from_millis(20));
    }
    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let command: Command =
        serde_json::from_value(json!({"cmd": "attach-surface", "surface": surface.id}))
            .expect("raw command");
    handle_command(&mux, client, command, &writer).expect("attach");
    assert_eq!(next_password_input(&outbound), Some(true));
    disconnect_client(&mux, client, false);
    mux.shutdown();
}
