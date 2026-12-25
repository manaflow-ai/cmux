use super::SnapshotResumeOrder;
use crate::mux_lanes::MuxLaneTracker;
use base64::Engine as _;
use cmux_remote_protocol::Lane;

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn output(generation: u64, offset: u64, bytes: &[u8]) -> Vec<u8> {
    format!(
        "{{\"data\":\"{}\",\"event\":\"output\",\"generation\":{generation},\"offset\":{offset},\"surface\":3}}\n",
        b64(bytes)
    )
    .into_bytes()
}

fn ready(generation: u64, offset: u64) -> Vec<u8> {
    format!(
        "{{\"event\":\"snapshot\",\"surface\":3,\"phase\":\"ready\",\"generation\":{generation},\"offset\":{offset},\"data\":\"\"}}\n"
    )
    .into_bytes()
}

fn history(generation: u64, page: u32) -> Vec<u8> {
    format!(
        "{{\"event\":\"snapshot\",\"surface\":3,\"phase\":\"history\",\"generation\":{generation},\"offset\":0,\"data\":\"{page}\"}}\n"
    )
    .into_bytes()
}

#[test]
fn ready_rides_control_only_with_the_flag() {
    let off = MuxLaneTracker::default();
    let on = MuxLaneTracker::with_snapshot_resume(true);
    assert_eq!(off.classify_server_line(&ready(1, 10)), Some(Lane::Bulk));
    assert_eq!(on.classify_server_line(&ready(1, 10)), Some(Lane::Control));
    // History pages, digests and output stay on bulk either way.
    for tracker in [&off, &on] {
        assert_eq!(tracker.classify_server_line(&history(1, 0)), Some(Lane::Bulk));
        assert_eq!(tracker.classify_server_line(&output(1, 0, b"x")), Some(Lane::Bulk));
        assert_eq!(
            tracker.classify_server_line(br#"{"event":"digest","surface":3,"generation":1}"#),
            Some(Lane::Bulk)
        );
    }
}

#[test]
fn replayed_output_the_ready_holds_is_dropped_or_trimmed() {
    let mut order = SnapshotResumeOrder::default();
    assert_eq!(order.admit(&ready(2, 100)), vec![ready(2, 100)]);
    // Wholly before the cut: already on the READY's screen.
    assert!(order.admit(&output(2, 90, b"0123456789")).is_empty());
    // Straddles the cut: only the bytes after it.
    assert_eq!(order.admit(&output(2, 95, b"abcdefghij")), vec![output(2, 100, b"fghij")]);
    // After the cut, or another generation: unchanged.
    assert_eq!(order.admit(&output(2, 105, b"zz")), vec![output(2, 105, b"zz")]);
    assert_eq!(order.admit(&output(1, 0, b"old")), vec![output(1, 0, b"old")]);
}

#[test]
fn history_waits_for_its_ready() {
    let mut order = SnapshotResumeOrder::default();
    assert!(order.admit(&history(4, 0)).is_empty());
    assert!(order.admit(&history(4, 1)).is_empty());
    assert_eq!(order.admit(&ready(4, 7)), vec![ready(4, 7), history(4, 0), history(4, 1)]);
    assert_eq!(order.admit(&history(4, 2)), vec![history(4, 2)]);
}

#[test]
fn in_order_stream_passes_unchanged() {
    // Flag off: READY on bulk, in host order. Nothing is dropped or reordered.
    let mut order = SnapshotResumeOrder::default();
    let lines = [ready(1, 0), history(1, 0), output(1, 0, b"hi"), output(1, 2, b"there")];
    let out: Vec<Vec<u8>> = lines.iter().flat_map(|line| order.admit(line)).collect();
    assert_eq!(out, lines.to_vec());
    let other = br#"{"id":9,"ok":true,"data":{}}"#.to_vec();
    assert_eq!(order.admit(&other), vec![other]);
}

/// A large READY rides its own lane and can arrive after output printed behind it. The app replaces
/// its screen with the READY, so that output has to come again after it.
#[test]
fn output_that_beats_its_ready_comes_again_after_it() {
    let mut order = SnapshotResumeOrder::default();
    assert_eq!(order.admit(&output(2, 9, b"hi")), vec![output(2, 9, b"hi")]);
    assert_eq!(order.admit(&ready(2, 9)), vec![ready(2, 9), output(2, 9, b"hi")]);
    // A second READY of the same grid, cut inside output the app has already shown.
    assert_eq!(order.admit(&output(2, 11, b"there")), vec![output(2, 11, b"there")]);
    assert_eq!(order.admit(&ready(2, 13)), vec![ready(2, 13), output(2, 13, b"ere")]);
    // A READY that holds everything sent so far, or starts a new grid, repeats nothing.
    assert_eq!(order.admit(&ready(2, 16)), vec![ready(2, 16)]);
    assert_eq!(order.admit(&output(2, 16, b"x")), vec![output(2, 16, b"x")]);
    assert_eq!(order.admit(&ready(3, 17)), vec![ready(3, 17)]);
}

/// A cursor move or a screen switch the READY's screen already went through must not run twice: a
/// second one would draw a full-screen program in the wrong place.
#[test]
fn nothing_the_ready_holds_is_sent_again() {
    let mut order = SnapshotResumeOrder::default();
    let (enter, up, text) = (b"\x1b[?1049h\x1b[2J", b"\x1b[3A\rmenu", b"\x1b[1Bitem");
    let (second, third) = (enter.len() as u64, (enter.len() + up.len()) as u64);
    order.admit(&output(5, 0, enter));
    order.admit(&output(5, second, up));
    order.admit(&output(5, third, text));
    let end = third + text.len() as u64;
    // Cut between two moves: only the one after the cut. Cut after both: nothing.
    assert_eq!(order.admit(&ready(5, third)), vec![ready(5, third), output(5, third, text)]);
    assert_eq!(order.admit(&ready(5, end)), vec![ready(5, end)]);
    // The replay the link still holds from before the cut stays dropped, and is not kept for later.
    assert!(order.admit(&output(5, second, up)).is_empty());
    assert_eq!(order.admit(&ready(5, second)), vec![ready(5, second)]);
    // Output of the screen before a grid change is not sent after the new grid's READY.
    order.admit(&output(5, end, up));
    assert_eq!(order.admit(&ready(6, end)), vec![ready(6, end)]);
}

/// Past the bound the first bytes after the READY are gone, and the rest alone would be wrong text.
#[test]
fn output_with_a_gap_after_the_ready_is_not_repeated() {
    let mut order = SnapshotResumeOrder::default();
    let sent = super::MAX_SENT_LINES as u64 + 1;
    for offset in 0..sent {
        assert_eq!(order.admit(&output(2, offset, b"a")).len(), 1);
    }
    assert_eq!(order.admit(&ready(2, 0)), vec![ready(2, 0)]);
    // From a cut the kept lines still reach, they are repeated.
    assert_eq!(
        order.admit(&ready(2, sent - 1)),
        vec![ready(2, sent - 1), output(2, sent - 1, b"a")]
    );
}
