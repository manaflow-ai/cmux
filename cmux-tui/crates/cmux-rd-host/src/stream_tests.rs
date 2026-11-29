use super::{
    idr_reason, stats_due, stats_held, viewer_silent_too_long, wants_ladder, REATTACH_GRACE_NS,
    STILL_STATS_EVERY_NS,
};
use cmux_rd_core::flow::Rect;
use cmux_rd_engine::{EncodeRequest, IdrReason};

#[test]
fn a_still_screen_still_sends_stats_at_the_heartbeat() {
    let t = 10_000_000_000;
    // New frames: every period.
    assert!(stats_due(5, 4, t + 1, t));
    // Still screen: nothing until the heartbeat, then one line.
    assert!(!stats_due(5, 5, t + STILL_STATS_EVERY_NS - 1, t));
    assert!(stats_due(5, 5, t + STILL_STATS_EVERY_NS, t));
    // The first line goes out even before a frame.
    assert!(stats_due(0, 0, t, 0));
}

#[test]
fn viewer_silence_outlasts_a_five_minute_drop() {
    // The netem probe's drop-300s row: 5 min of nothing, then the link is back.
    assert!(!viewer_silent_too_long(90_000_001));
    assert!(!viewer_silent_too_long(300_000_000 + 30_000_000));
    // Still bounded: 10 min of silence ends the session.
    assert!(!viewer_silent_too_long(600_000_000));
    assert!(viewer_silent_too_long(600_000_001));
}

#[test]
fn a_silent_viewer_gets_no_stats_so_a_long_drop_cannot_fill_the_control_window() {
    assert!(!stats_held(0));
    assert!(!stats_held(4_999_999));
    assert!(stats_held(5_000_000));
    assert!(stats_held(300_000_000));
    // At most one line per 100 ms (`send_stats`' floor) before the hold: under the window.
    const _: () = assert!(super::STATS_HOLD_AFTER_US / 100_000 < 128);
}

#[cfg(feature = "link")]
#[test]
fn host_grace_matches_the_viewer_links_peer_lost_bound() {
    // Either side ending first loses the session, so the two bounds move together.
    assert_eq!(super::REATTACH_GRACE_NS, cmux_rd_link::PEER_LOST_US * 1_000);
}

#[test]
fn the_ladder_runs_only_for_a_viewer_that_scales_a_smaller_picture() {
    let scaled = vec!["cursor".to_string(), "video.scaled".to_string()];
    let old = vec!["cursor".to_string()];
    assert!(wants_ladder(true, &scaled));
    assert!(!wants_ladder(true, &old), "an old viewer's clicks would move");
    assert!(!wants_ladder(false, &scaled), "off unless the host asks for it");
}

#[test]
fn an_idr_names_the_engines_ask_then_the_encoders_cause() {
    let req = |reason: Option<IdrReason>| EncodeRequest {
        stream: 0,
        frame: 9,
        damage: Rect { x: 0, y: 0, width: 16, height: 16 },
        force_idr: reason.is_some(),
        force_ltr_refresh: false,
        acknowledged_ltr_tokens: Vec::new(),
        idr_reason: reason,
        target_kbps: 8_000,
        picture: None,
        profile: Default::default(),
        refine: false,
    };
    assert_eq!(idr_reason(&req(Some(IdrReason::Recovery)), None), "recovery");
    assert_eq!(idr_reason(&req(Some(IdrReason::Start)), Some("resize")), "start");
    assert_eq!(idr_reason(&req(None), Some("scene_change")), "scene_change");
    assert_eq!(idr_reason(&req(None), None), "encoder");
}
