//! An app's `terminal.attach` on a real terminal (FEEDBACK 5): the snapshot, then a patch with
//! the cursor after the terminal prints, at the app's pace; read-only (never sizes the terminal,
//! no lease); closing it stops the worker.

use std::sync::mpsc::{Receiver, channel};

use super::*;
use cmux_tui_core::apps::AppStreamSink;
use crate::server::resource_attach::app_terminal_attach::open_app_terminal_attach;

fn terminal(mux: &Arc<Mux>) -> String {
    let created = cmux_tui_core::resource_router::handle_resource_message(
        mux,
        &resource_request(
            "app-attach-create",
            "workspace.create",
            json!({ "machine":"current", "session":"current", "name":"app attach", "initial_content":"terminal" }),
            Some("app-attach-create"),
        ),
    )
    .unwrap();
    assert_eq!(created["ok"], true, "{created}");
    let snapshot = cmux_tui_core::resource_api::public_session_snapshot(mux).unwrap();
    snapshot["terminals"][0]["id"].as_str().expect("terminal id").to_string()
}

/// A sink whose bodies arrive on a channel, started as the supervisor starts it after the open.
fn sink() -> (AppStreamSink, Receiver<Value>) {
    let (tx, rx) = channel();
    let tx = Mutex::new(tx);
    let sink = AppStreamSink::new(move |body| {
        let _ = tx.lock().unwrap().send(body);
    });
    (sink, rx)
}

fn next(rx: &Receiver<Value>, what: &str) -> Value {
    rx.recv_timeout(Duration::from_secs(10)).unwrap_or_else(|_| panic!("no {what}"))
}

#[test]
fn an_app_reads_its_terminal_attach_snapshot_then_cursor_patches() {
    let mux = test_mux();
    let terminal_id = terminal(&mux);
    let before =
        cmux_tui_core::resource_api::public_session_snapshot(&mux).unwrap()["terminals"][0].clone();
    let (sink, rx) = sink();
    let opened = open_app_terminal_attach(
        &mux,
        "local/power-mode",
        json!({ "machine":"current", "session":"current", "terminal": terminal_id, "cols": 33, "rows": 9 }),
        sink.clone(),
    )
    .expect("open");
    let stream_id = opened["value"]["stream_id"].as_str().expect("a minted stream id");
    assert!(stream_id.starts_with("stream_"), "{opened}");
    assert!(opened["value"].get("attachment_lease").is_none(), "an app gets no lease: {opened}");
    // Nothing before the open's answer.
    assert!(rx.recv_timeout(Duration::from_millis(50)).is_err(), "an item before start");
    sink.start();

    let snapshot = next(&rx, "snapshot");
    assert_eq!(snapshot["item"]["kind"], "snapshot", "{snapshot}");
    assert_eq!(snapshot["item"]["terminal_id"], terminal_id);
    assert!(snapshot["item"]["render"]["cursor"]["x"].is_u64(), "{snapshot}");
    sink.consumed();

    // The terminal prints three lines: its cursor moves down, and a patch says where.
    let terminal = TerminalPublicId::parse(terminal_id.as_str()).unwrap();
    let surface = mux
        .resource_surface_for_terminal(&terminal)
        .and_then(|surface| mux.surface(surface))
        .expect("the terminal's surface");
    surface.inject_output_with_frame_for_test(b"one\r\ntwo\r\nthree\r\n");
    let start_y = snapshot["item"]["render"]["cursor"]["y"].as_u64().unwrap();
    let mut seen = Vec::new();
    let patch = loop {
        let Ok(body) = rx.recv_timeout(Duration::from_secs(10)) else {
            panic!("no patch with the cursor at row {}; items: {seen:#?}", start_y + 3)
        };
        sink.consumed();
        let cursor = &body["item"]["render"]["cursor"];
        if body["item"]["kind"] == "patch" && cursor["y"].as_u64() == Some(start_y + 3) {
            break body;
        }
        seen.push(json!({ "kind": body["item"]["kind"], "cursor": cursor }));
    };
    assert_eq!(patch["item"]["render"]["cursor"]["x"], 0, "{patch}");

    // Read-only: the app's 33x9 never reached the terminal.
    let after = cmux_tui_core::resource_api::public_session_snapshot(&mux).unwrap()["terminals"][0].clone();
    assert_eq!(
        (after["cols"].clone(), after["rows"].clone()),
        (before["cols"].clone(), before["rows"].clone())
    );

    // Closing ends the worker: no end is sent for a close the app asked for.
    assert!(sink.close());
    while let Ok(body) = rx.recv_timeout(Duration::from_millis(200)) {
        assert!(body.get("end").is_none(), "a close sent an end: {body}");
    }
}

#[test]
fn an_app_attach_to_an_unknown_terminal_is_refused() {
    let mux = test_mux();
    let (sink, _rx) = sink();
    let refused = open_app_terminal_attach(
        &mux,
        "local/power-mode",
        json!({ "machine":"current", "session":"current", "terminal": "term_00000000000000000000000000000000" }),
        sink,
    )
    .unwrap_err();
    assert_eq!(refused["code"], "selector.not_found", "{refused}");
}
