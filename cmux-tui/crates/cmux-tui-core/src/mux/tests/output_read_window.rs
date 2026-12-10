//! `terminal.output_read` windows of any size (FEEDBACK 9a), `after: "end"`
//! and `end_offset` (9b), and what `complete` says (7).
//!
//! 9a: a full-screen program redraws the same rows with line feeds, and the
//! projection compared its line feeds with its rows, so every window of an
//! agent's terminal above a few KiB failed with operation.failed (12000
//! bytes failed where 8192 read). Many short lines filled the projection's
//! byte budget the same way. Both now read; a window too large to project
//! whole answers a shorter page.

use super::*;
use serde_json::{Value, json};

fn seeded(mux: &Arc<Mux>, terminal: &str, incarnation: &str) -> TerminalPublicId {
    let workspace = mux.create_empty_workspace(None, None, None).unwrap();
    mux.seed_running_terminal_for_test(terminal, incarnation, &workspace.key).unwrap();
    mux.workspace_registry.lock().unwrap().terminal_resource_id(terminal).unwrap().unwrap()
}

fn offset(read: &Value, field: &str) -> u64 {
    read[field].as_str().unwrap_or_else(|| panic!("{field} missing: {read}")).parse().unwrap()
}

/// Reads from 0 until caught up, joining the windows' text.
fn read_all(mux: &Arc<Mux>, terminal: &TerminalPublicId, max_bytes: u64) -> (String, usize) {
    let mut joined = String::new();
    let mut after = Some(0);
    let mut reads = 0;
    loop {
        let read = mux
            .terminal_output_read(terminal, after, max_bytes)
            .unwrap_or_else(|error| panic!("read {reads} after {after:?} failed: {error:#}"));
        reads += 1;
        joined.push_str(read["text"].as_str().unwrap());
        let next = offset(&read, "next_offset");
        assert!(read["end_offset"].is_string(), "end_offset missing: {read}");
        if read["complete"] == true {
            assert_eq!(next, offset(&read, "end_offset"), "complete before the end: {read}");
            return (joined, reads);
        }
        assert!(Some(next) > after, "a read made no progress: {read}");
        after = Some(next);
        assert!(reads < 1000, "never caught up");
    }
}

#[cfg(unix)]
#[test]
fn full_screen_redraws_read_at_any_window_size() {
    const TERMINAL: &str = "00000000000040008000000000009a01";
    const INCARNATION: &str = "10000000000040008000000000009a01";
    let mux = test_mux();
    let terminal = seeded(&mux, TERMINAL, INCARNATION);
    // A TUI's frame: three rows, then the cursor back up over them. 6000
    // line feeds, never more than a screenful of rows.
    let mut bytes = Vec::new();
    for frame in 0..2000 {
        bytes.extend_from_slice(
            format!("\x1b[3A\rframe {frame}\x1b[K\r\nstatus\r\n> \r\n").as_bytes(),
        );
    }
    mux.output_store.append(&terminal, &Arc::from(INCARNATION), &bytes, None);
    let total = bytes.len() as u64;
    for max_bytes in [8192, 12_000, 65_536, 1 << 20] {
        let read = mux
            .terminal_output_read(&terminal, Some(0), max_bytes)
            .unwrap_or_else(|error| panic!("max_bytes {max_bytes} failed: {error:#}"));
        assert_eq!(offset(&read, "start_offset"), 0, "{max_bytes}");
        assert_eq!(read["complete"], max_bytes >= total, "{max_bytes}: {read}");
    }
    let whole = mux.terminal_output_read(&terminal, Some(0), 1 << 20).unwrap();
    assert!(whole["text"].as_str().unwrap().contains("frame 1999"), "{whole}");
    mux.shutdown();
}

#[cfg(unix)]
#[test]
fn many_short_lines_read_whole_in_windows() {
    const TERMINAL: &str = "00000000000040008000000000009a02";
    const INCARNATION: &str = "10000000000040008000000000009a02";
    let mux = test_mux();
    let terminal = seeded(&mux, TERMINAL, INCARNATION);
    // `seq 1 20000`: far more resident rows than replay bytes. The test
    // store keeps the in-memory tail, so the windows join to a suffix.
    let mut bytes = Vec::new();
    let mut expected = String::new();
    for line in 1..=20_000 {
        bytes.extend_from_slice(format!("{line}\r\n").as_bytes());
        expected.push_str(&format!("{line}\n"));
    }
    mux.output_store.append(&terminal, &Arc::from(INCARNATION), &bytes, None);
    let (joined, _) = read_all(&mux, &terminal, 4 * 1024 * 1024);
    assert!(joined.len() > 40_000, "too little retained: {}", joined.len());
    assert!(joined.ends_with("19999\n20000\n"), "lost the last lines");
    assert!(expected.ends_with(&joined), "the joined windows lost or changed lines");
    // A 12000-byte window (FEEDBACK 9a's failing size) reads too.
    let read = mux.terminal_output_read(&terminal, Some(0), 12_000).unwrap();
    assert_eq!(read["complete"], false, "{read}");
    assert!(expected.contains(read["text"].as_str().unwrap()), "{read}");
    mux.shutdown();
}

/// The projection refuses a window whose rows reach its budget's eviction
/// zone (the reader then halves the window), instead of returning text that
/// silently lost its oldest rows.
#[cfg(unix)]
#[test]
fn projection_over_its_budget_is_too_large_not_truncated() {
    let lines = "x\r\n".repeat(20_000);
    let error = terminal_exit_snapshot::render_terminal_output_plain_with_scrollback(
        std::iter::once(lines.as_bytes()),
        80,
        24,
        1 << 20,
    )
    .unwrap_err();
    assert!(error.downcast_ref::<ProjectionTooLarge>().is_some(), "{error:#}");
    // The same bytes with the budget the renderer derives read whole.
    let text = render_terminal_output_plain(std::iter::once(lines.as_bytes()), 80, 24).unwrap();
    assert_eq!(text.len(), "x\n".len() * 20_000);
}

#[cfg(unix)]
#[test]
fn after_end_starts_at_the_end_and_reads_only_new_output() {
    const TERMINAL: &str = "00000000000040008000000000009a03";
    const INCARNATION: &str = "10000000000040008000000000009a03";
    let mux = test_mux();
    let terminal = seeded(&mux, TERMINAL, INCARNATION);
    let old = b"old line\r\n";
    mux.output_store.append(&terminal, &Arc::from(INCARNATION), old, None);
    let end = old.len() as u64;

    let at_end = mux.terminal_output_read_from_end(&terminal).unwrap();
    assert_eq!(at_end["text"], "", "{at_end}");
    assert_eq!(offset(&at_end, "start_offset"), end, "{at_end}");
    assert_eq!(offset(&at_end, "next_offset"), end, "{at_end}");
    assert_eq!(offset(&at_end, "end_offset"), end, "{at_end}");
    assert_eq!(at_end["complete"], true, "{at_end}");
    assert_eq!(mux.terminal_output_end(&terminal).unwrap(), end);

    mux.output_store.append(&terminal, &Arc::from(INCARNATION), b"new line\r\n", None);
    let new = mux.terminal_output_read(&terminal, Some(end), 1 << 20).unwrap();
    assert_eq!(new["text"], "new line\n", "{new}");
    assert_eq!(new["complete"], true, "{new}");
    assert_eq!(offset(&new, "end_offset"), offset(&new, "next_offset"), "{new}");
    mux.shutdown();
}

/// Through the router: the catalog takes `after: "end"`, refuses it with
/// recovery, and `terminal.get` reports the end it starts from.
#[cfg(unix)]
#[test]
fn router_takes_after_end_and_terminal_get_reports_the_end() {
    const TERMINAL: &str = "00000000000040008000000000009a04";
    const INCARNATION: &str = "10000000000040008000000000009a04";
    let mux = test_mux();
    let terminal = seeded(&mux, TERMINAL, INCARNATION);
    let printed = b"printed\r\n";
    mux.output_store.append(&terminal, &Arc::from(INCARNATION), printed, None);
    let request = |operation: &str, fields: Value| {
        let mut params =
            json!({"machine":"current","session":"current","terminal":terminal.as_str()});
        params.as_object_mut().unwrap().extend(fields.as_object().unwrap().clone());
        let envelope = json!({
            "protocol":"cmux.protocol/2",
            "type":"request",
            "id":"output-read-window",
            "operation":operation,
            "params":params,
        });
        crate::resource_router::handle_resource_message(&mux, &envelope.to_string())
    };
    let end = printed.len().to_string();

    let read = request("terminal.output_read", json!({"after":"end"})).unwrap();
    assert_eq!(read["ok"], true, "{read}");
    assert_eq!(read["result"]["start_offset"], end, "{read}");
    assert_eq!(read["result"]["end_offset"], end, "{read}");
    assert_eq!(read["result"]["text"], "", "{read}");

    let refused = request("terminal.output_read", json!({"after":"end","recovery":""})).unwrap();
    assert_eq!(refused["ok"], false, "{refused}");
    assert_eq!(refused["error"]["code"], "validation.invalid", "{refused}");

    // Neither an offset nor "end": the catalog refuses it before the handler.
    let wrong = request("terminal.output_read", json!({"after":"tail"}));
    assert_eq!(wrong.unwrap_err().code, "validation.invalid");

    let got = request("terminal.get", json!({})).unwrap();
    assert_eq!(got["ok"], true, "{got}");
    assert_eq!(got["result"]["output_end_offset"], end, "{got}");
    mux.shutdown();
}

/// A halved window ends just after a line feed when its first half holds
/// one, so the next window never starts inside an escape sequence.
#[test]
fn a_halved_window_ends_on_a_line_feed() {
    let mut bytes = b"line one\r\n".repeat(1000);
    bytes.extend_from_slice(b"\x1b[38;2;10;20;30mtail");
    let cut = usize::try_from(terminal_exit_wait::halved_window(&bytes)).unwrap();
    assert_eq!(bytes[cut - 1], b'\n');
    assert!(cut <= bytes.len() / 2);
    // No line feed in the first half: plain half, never below the floor.
    assert_eq!(terminal_exit_wait::halved_window(&[b'x'; 20_000]), 10_000);
    assert_eq!(terminal_exit_wait::halved_window(&[b'x'; 5_000]), 4096);
}
