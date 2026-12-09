#[test]
fn decoded_string_ids_and_negative_ids_match_their_replies() {
    let tracker = MuxLaneTracker::default();
    tracker.observe_request(br#"{"id":"chaos-\u0037","cmd":"agent-session-attach"}"#, Lane::Bulk);
    assert_eq!(tracker.classify_server_line(br#"{"id":"chaos-7","ok":true}"#), Some(Lane::Bulk));
    tracker.observe_request(br#"{"id":-7,"cmd":"agent-session-events"}"#, Lane::Bulk);
    assert_eq!(tracker.classify_server_line(br#"{"id":-7,"ok":true}"#), Some(Lane::Bulk));
}

#[test]
fn string_ids_keep_attach_replies_with_live_records() {
    let tracker = MuxLaneTracker::default();
    for command in
        ["agent-session-attach", "agent-session-events", "attach-surface", "loopback-open"]
    {
        let request = format!(r#"{{"id":"chaos-7","cmd":"{command}"}}"#);
        let lane = classify_client_line(request.as_bytes());
        assert_eq!(lane, Lane::Bulk, "{command}");
        tracker.observe_request(request.as_bytes(), lane);
        assert_eq!(
            tracker.classify_server_line(br#"{"id":"chaos-7","ok":true}"#),
            Some(Lane::Bulk),
            "{command} reply must precede its live records"
        );
    }
}

#[test]
fn string_and_numeric_ids_have_separate_reply_slots() {
    let tracker = MuxLaneTracker::default();
    tracker.observe_request(br#"{"id":"7","cmd":"agent-session-attach"}"#, Lane::Bulk);
    tracker.observe_request(br#"{"id":7,"cmd":"send"}"#, Lane::Interactive);
    assert_eq!(tracker.classify_server_line(br#"{"id":7,"ok":true}"#), Some(Lane::Interactive));
    assert_eq!(tracker.classify_server_line(br#"{"id":"7","ok":true}"#), Some(Lane::Bulk));
    tracker.suppress_response(7);
    tracker.observe_request(br#"{"id":"7","cmd":"agent-session-events"}"#, Lane::Bulk);
    assert_eq!(tracker.classify_server_line(br#"{"id":"7","ok":true}"#), Some(Lane::Bulk));
    assert_eq!(tracker.classify_server_line(br#"{"id":7,"ok":true}"#), None);
}

#[test]
fn loopback_forward_lines_use_the_bulk_lane_in_both_directions() {
    for line in [
        &br#"{"id":1,"cmd":"loopback-open","stream":1,"host":"localhost","port":3000}"#[..],
        br#"{"cmd":"loopback-data","stream":1,"data":"eA=="}"#,
        br#"{"cmd":"loopback-credit","stream":1,"bytes":65536}"#,
        br#"{"cmd":"loopback-shutdown","stream":1}"#,
        br#"{"cmd":"loopback-close","stream":1}"#,
    ] {
        assert_eq!(classify_client_line(line), Lane::Bulk);
    }
    let tracker = MuxLaneTracker::default();
    for line in [
        &br#"{"event":"loopback-data","stream":1,"data":"eA=="}"#[..],
        br#"{"event":"loopback-credit","stream":1,"bytes":65536}"#,
        br#"{"event":"loopback-eof","stream":1}"#,
        br#"{"event":"loopback-closed","stream":1}"#,
    ] {
        assert_eq!(tracker.classify_server_line(line), Some(Lane::Bulk));
    }
    tracker.observe_request(br#"{"id":7,"cmd":"loopback-open"}"#, Lane::Bulk);
    assert_eq!(tracker.classify_server_line(br#"{"id":7,"ok":true}"#), Some(Lane::Bulk));
}

#[test]
fn agent_transfer_pages_use_the_bulk_lane() {
    for line in [
        &br#"{"id":1,"cmd":"agent-transfer-write","receive_id":"r","path":"a","offset":0,"data":""}"#[..],
        br#"{"id":2,"cmd":"agent-transfer-read","transfer_id":"t","path":"a","offset":0}"#,
    ] {
        assert_eq!(classify_client_line(line), Lane::Bulk);
    }
}

#[test]
fn agent_session_attach_lines_use_the_bulk_lane_in_both_directions() {
    for line in [
        &br#"{"id":1,"cmd":"agent-session-attach","surface":3}"#[..],
        br#"{"id":2,"cmd":"agent-session-events","surface":3,"after_seq":9}"#,
        br#"{"id":3,"cmd":"agent-session-prompt","surface":3,"prompt_id":"p","text":"hi"}"#,
        br#"{"id":4,"cmd":"agent-session-detach","surface":3}"#,
    ] {
        assert_eq!(classify_client_line(line), Lane::Bulk);
    }
    let tracker = MuxLaneTracker::default();
    for line in [
        &br#"{"event":"agent-session-record","surface":3,"record":{"seq":2}}"#[..],
        br#"{"event":"agent-session-permission","surface":3,"request":{}}"#,
        br#"{"event":"agent-session-closed","surface":3,"reason":"lagged"}"#,
    ] {
        assert_eq!(tracker.classify_server_line(line), Some(Lane::Bulk));
    }
    tracker.observe_request(br#"{"id":1,"cmd":"agent-session-attach"}"#, Lane::Bulk);
    assert_eq!(tracker.classify_server_line(br#"{"id":1,"ok":true}"#), Some(Lane::Bulk));
}

#[test]
fn keystrokes_resize_focus_and_layout_use_the_interactive_lane() {
    for command in [
        "send",
        "send-key",
        "terminal-clipboard-reply",
        "browser-key",
        "browser-mouse",
        "browser-wheel",
        "resize-surface",
        "resize-attached-view",
        "set-client-sizing",
        "scroll-surface",
        "client-focus",
        "focus-pane",
        "focus-direction",
        "select-tab",
        "select-workspace",
        "zoom-pane",
        "split",
        "set-split-ratio",
        "close-surface",
        "close-pane",
    ] {
        let request = format!(r#"{{"id":1,"cmd":"{command}","surface":3}}"#);
        assert_eq!(classify_client_line(request.as_bytes()), Lane::Interactive, "{command}");
    }
    assert_eq!(
        classify_client_line(br#"{"id":1,"cmd":"paste-image","op":"commit"}"#),
        Lane::Interactive
    );
}

#[test]
fn unknown_and_large_commands_wait_behind_keystrokes_on_control() {
    for command in [
        "a-command-added-next-year",
        "put-blob",
        "put-session",
        "put-frontend-projection",
        "conversation-import",
        "rename-surface",
        "create-workspace",
        "reload-config",
        "notify",
    ] {
        let request = format!(r#"{{"id":1,"cmd":"{command}"}}"#);
        assert_eq!(classify_client_line(request.as_bytes()), Lane::Control, "{command}");
    }
    let tracker = MuxLaneTracker::default();
    let request = br#"{"id":9,"cmd":"put-blob","data":"eA=="}"#;
    tracker.observe_request(request, classify_client_line(request));
    assert_eq!(tracker.classify_server_line(br#"{"id":9,"ok":true}"#), Some(Lane::Control));
}

#[test]
fn resize_ack_follows_its_request_and_the_resized_replay_stays_with_output() {
    let tracker = MuxLaneTracker::default();
    let request = br#"{"id":4,"cmd":"resize-surface","surface":3,"cols":80,"rows":24}"#;
    tracker.observe_request(request, classify_client_line(request));
    assert_eq!(tracker.classify_server_line(br#"{"id":4,"ok":true}"#), Some(Lane::Interactive));
    // `resized` carries a replay cut of the output stream, and `detached`
    // ends it: both keep output's lane so neither overtakes its bytes.
    for line in [
        &br#"{"event":"resized","surface":3,"cols":80,"rows":24,"replay":""}"#[..],
        br#"{"event":"output","surface":3,"data":"eA=="}"#,
        br#"{"event":"detached","surface":3,"reason":"kicked"}"#,
    ] {
        assert_eq!(tracker.classify_server_line(line), Some(Lane::Bulk));
    }
}

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

use super::*;

struct CountingAllocator;

std::thread_local! {
    static COUNT_ALLOCATIONS: Cell<bool> = const { Cell::new(false) };
    static ALLOCATION_COUNT: Cell<usize> = const { Cell::new(0) };
}

// Rust installs this allocator for the whole cmux-remote unit-test binary;
// thread-local counting keeps unrelated test threads out of each sample.
#[global_allocator]
static TEST_ALLOCATOR: CountingAllocator = CountingAllocator;

unsafe impl GlobalAlloc for CountingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        COUNT_ALLOCATIONS
            .try_with(|enabled| {
                if enabled.get() {
                    ALLOCATION_COUNT.with(|count| count.set(count.get().saturating_add(1)));
                }
            })
            .ok();
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        COUNT_ALLOCATIONS
            .try_with(|enabled| {
                if enabled.get() {
                    ALLOCATION_COUNT.with(|count| count.set(count.get().saturating_add(1)));
                }
            })
            .ok();
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
        unsafe { System.dealloc(pointer, layout) };
    }

    unsafe fn realloc(&self, pointer: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        COUNT_ALLOCATIONS
            .try_with(|enabled| {
                if enabled.get() {
                    ALLOCATION_COUNT.with(|count| count.set(count.get().saturating_add(1)));
                }
            })
            .ok();
        unsafe { System.realloc(pointer, layout, new_size) }
    }
}

#[test]
fn keystrokes_and_terminal_output_use_distinct_lanes() {
    let tracker = MuxLaneTracker::default();
    let request = br#"{"id":7,"cmd":"send","surface":1,"bytes":"YQ=="}"#;
    let lane = classify_client_line(request);
    assert_eq!(lane, Lane::Interactive);
    tracker.observe_request(request, lane);
    assert_eq!(tracker.classify_server_line(br#"{"id":7,"ok":true}"#), Some(Lane::Interactive));
    assert_eq!(
        tracker.classify_server_line(br#"{"event":"output","surface":1,"data":"Yg=="}"#),
        Some(Lane::Bulk)
    );
}

#[test]
fn snapshot_and_digest_share_the_output_lane() {
    let tracker = MuxLaneTracker::default();
    let output = br#"{"event":"output","surface":1,"data":"Yg==","generation":2,"offset":9}"#;
    let output = tracker.classify_server_line(output);
    assert_eq!(output, Some(Lane::Bulk));
    for line in [
        &br#"{"event":"snapshot","surface":1,"phase":"ready","generation":2,"offset":9,"version":1,"cols":80,"rows":24,"data":""}"#[..],
        br#"{"event":"snapshot","surface":1,"phase":"history","generation":2,"offset":9,"version":1,"compression":"deflate","raw_bytes":0,"data":"","done":true}"#,
        br#"{"event":"digest","surface":1,"generation":2,"offset":9,"version":1,"sha256":"00"}"#,
    ] {
        let lane = tracker.classify_server_line(line);
        assert_eq!(lane, output, "{}", String::from_utf8_lossy(line));
    }
    // The attach reply that starts the stream rides the same lane too.
    let attach = br#"{"id":3,"cmd":"attach-surface","surface":1}"#;
    let lane = classify_client_line(attach);
    tracker.observe_request(attach, lane);
    assert_eq!(tracker.classify_server_line(br#"{"id":3,"ok":true}"#), output);
}

fn measure_allocations<T>(f: impl FnOnce() -> T) -> (T, usize) {
    ALLOCATION_COUNT.with(|count| count.set(0));
    COUNT_ALLOCATIONS.with(|enabled| enabled.set(true));
    let value = f();
    COUNT_ALLOCATIONS.with(|enabled| enabled.set(false));
    let count = ALLOCATION_COUNT.with(Cell::get);
    (value, count)
}

#[test]
fn prepare_client_line_strips_non_line_capabilities_without_allocating_on_hot_path() {
    // Hot-path non-`set-client-info` line: single parse, zero heap allocations, borrowed output.
    let send = br#"{"id":7,"cmd":"send","surface":1,"bytes":"YQ=="}"#;
    let ((prepared, lane), allocs) = measure_allocations(|| prepare_client_line(send));
    assert_eq!(lane, Lane::Interactive);
    assert!(matches!(prepared, Cow::Borrowed(_)));
    assert_eq!(allocs, 0, "hot-path send must not allocate");

    // `set-client-info` without `attach-frames-v1` is returned borrowed unchanged.
    let clean_info =
        b"{\"id\":1,\"cmd\":\"set-client-info\",\"capabilities\":[\"view-attachment-lease-v1\"]}\n";
    let (prepared, lane) = prepare_client_line(clean_info);
    assert_eq!(lane, Lane::Control);
    assert!(matches!(prepared, Cow::Borrowed(_)));

    // Only `attach-frames-v1` -> becomes `[]`, preserves fields, handles escaped cmd/capability,
    // non-string `id`, `\r\n`, and EOF-terminated lines.
    let escaped = concat!(
        r#"{"id":true,"cmd":"\u0073et-client-info","kind":"frontend","remote":true,"#,
        r#""api_revision":9,"capabilities":["attach-frames-v1","\u0061ttach-frames-v1"]}"#,
        "\r\n",
    );
    let (prepared, lane) = prepare_client_line(escaped.as_bytes());
    assert_eq!(lane, Lane::Control);
    assert!(prepared.ends_with(b"\n"));
    let parsed: serde_json::Value = serde_json::from_slice(&prepared).unwrap();
    assert_eq!(parsed["id"], true);
    assert_eq!(parsed["kind"], "frontend");
    assert_eq!(parsed["remote"], true);
    assert_eq!(parsed["api_revision"], 9);
    assert_eq!(parsed["capabilities"], serde_json::json!([]));

    let eof_line = br#"{"id":2,"cmd":"set-client-info","capabilities":["attach-frames-v1"]}"#;
    let (prepared, _) = prepare_client_line(eof_line);
    assert!(!prepared.ends_with(b"\n"));
    let parsed: serde_json::Value = serde_json::from_slice(&prepared).unwrap();
    assert_eq!(parsed["capabilities"], serde_json::json!([]));

    // Empty, null, non-array, or non-string capability entries are left untouched safely.
    for untouched in [
        &br#"{"id":3,"cmd":"set-client-info","capabilities":[]}"#[..],
        br#"{"id":3,"cmd":"set-client-info","capabilities":null}"#,
        br#"{"id":3,"cmd":"set-client-info","capabilities":"attach-frames-v1"}"#,
        br#"{"id":3,"cmd":"set-client-info","capabilities":[42,"view-attachment-lease-v1"]}"#,
    ] {
        let (prepared, _) = prepare_client_line(untouched);
        assert!(matches!(prepared, Cow::Borrowed(_)), "{}", String::from_utf8_lossy(untouched));
    }

    // v2 `cmux.protocol/2` `client.metadata.update` strips `params.capabilities` even when
    // `"cmd"` is non-string or names another command.
    for v2 in [
        r#"{"protocol":"cmux.protocol/2","type":"request","id":"r1","cmd":123,"operation":"client.metadata.update","params":{"machine":"current","session":"current","client":"current","capabilities":["conversation-tabs-v1","attach-frames-v1"]}}"#,
        r#"{"protocol":"cmux.protocol/2","type":"request","id":"r2","cmd":"ping","operation":"client.metadata.update","params":{"machine":"current","session":"current","client":"current","capabilities":["conversation-tabs-v1","\u0061ttach-frames-v1"]}}"#,
    ] {
        let (prepared, _) = prepare_client_line(v2.as_bytes());
        let parsed: serde_json::Value = serde_json::from_slice(&prepared).unwrap();
        assert_eq!(
            parsed["params"]["capabilities"],
            serde_json::json!(["conversation-tabs-v1"]),
            "{v2}"
        );
    }

    // Embedded `\n` in a single `CMXL` server payload strips the second line and tracks both ids.
    let tracker = MuxLaneTracker::default();
    let multi = concat!(
        r#"{"id":10,"cmd":"ping"}"#,
        "\n",
        r#"{"id":11,"cmd":"set-client-info","capabilities":["attach-frames-v1","view-attachment-lease-v1"]}"#,
        "\n",
    );
    let prepared = tracker.prepare_and_observe_request(multi.as_bytes(), Lane::Control);
    let lines: Vec<serde_json::Value> = std::str::from_utf8(&prepared)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[0]["cmd"], "ping");
    assert_eq!(lines[1]["capabilities"], serde_json::json!(["view-attachment-lease-v1"]));
    assert_eq!(tracker.classify_server_line(br#"{"id":10,"ok":true}"#), Some(Lane::Control));
    assert_eq!(tracker.classify_server_line(br#"{"id":11,"ok":true}"#), Some(Lane::Control));
}
