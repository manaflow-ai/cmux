use super::*;

fn state(wait_us: u64) -> SenderState {
    SenderState {
        target_bps: 1_000_000,
        in_flight_bytes: 0,
        congested: false,
        loss: 0.0,
        feedback_delay_us: 0,
        keyframe_requests: 0,
        packets_sent: 0,
        nacks_received: 0,
        feedback_wait_us: wait_us,
    }
}

struct Fixture {
    table: Table,
    webrtc_health: watch::Sender<bool>,
    webrtc_state: watch::Sender<SenderState>,
    _wg_state: watch::Sender<SenderState>,
    _rx: Vec<mpsc::Receiver<(u64, OutgoingFrame)>>,
    webrtc: u64,
    wg: u64,
}

fn fixture() -> Fixture {
    let mut table = Table::default();
    let (wg_tx, wg_rx) = mpsc::channel(4);
    let (wg_state, wg_state_rx) = watch::channel(state(0));
    let wg = table.add(CarrierKind::WireGuardUdp, wg_tx, wg_state_rx, watch::channel(true).1);
    let (rtc_tx, rtc_rx) = mpsc::channel(4);
    let (webrtc_state, rtc_state_rx) = watch::channel(state(0));
    let (webrtc_health, health) = watch::channel(true);
    let webrtc = table.add(CarrierKind::WebRtcTrack, rtc_tx, rtc_state_rx, health);
    Fixture { table, webrtc_health, webrtc_state, _wg_state: wg_state, _rx: vec![wg_rx, rtc_rx], webrtc, wg }
}

fn sent_on(decision: &Decision) -> Option<u64> {
    match decision {
        Decision::Send { route, .. } => Some(*route),
        _ => None,
    }
}

#[test]
fn the_webrtc_route_wins_and_the_first_frame_needs_no_keyframe() {
    let mut f = fixture();
    let now = Instant::now();
    let (decision, ask, switch) = f.table.decide(false, now);
    assert_eq!(sent_on(&decision), Some(f.webrtc));
    assert!(!ask);
    assert_eq!(switch, Some(Switch { from: None, to: CarrierKind::WebRtcTrack }));
}

#[test]
fn a_dead_route_falls_back_only_at_a_keyframe_and_drops_frames_meanwhile() {
    let mut f = fixture();
    let now = Instant::now();
    f.table.decide(true, now);
    f.webrtc_health.send_replace(false);
    // A P frame cannot start the WireGuard route: dropped, keyframe asked.
    let (decision, ask, _) = f.table.decide(false, now);
    assert!(matches!(decision, Decision::Drop));
    assert!(ask);
    // Asked once per 250 ms.
    assert!(!f.table.decide(false, now + Duration::from_millis(10)).1);
    let (decision, _, switch) = f.table.decide(true, now + Duration::from_millis(20));
    assert_eq!(sent_on(&decision), Some(f.wg));
    assert_eq!(switch, Some(Switch { from: Some(CarrierKind::WebRtcTrack), to: CarrierKind::WireGuardUdp }));
}

/// verify/hybrid-link.md: killing the media session moves video back
/// into the tunnel at once. The switch onto the session asked for a
/// keyframe moments before; losing the session must not wait out that
/// ask's rate limit.
#[test]
fn losing_the_current_route_asks_for_a_keyframe_at_once() {
    let mut f = fixture();
    let now = Instant::now();
    f.webrtc_health.send_replace(false);
    f.table.decide(true, now);
    f.webrtc_health.send_replace(true);
    assert!(f.table.switch_keyframe(now), "the switch onto the session asks");
    f.table.decide(true, now + Duration::from_millis(20));
    assert_eq!(f.table.current, Some(f.webrtc));
    // 30 ms later the session dies: asked again at once, and only once.
    let lost = now + Duration::from_millis(50);
    f.table.remove(f.webrtc);
    assert!(f.table.switch_keyframe(lost));
    assert!(!f.table.switch_keyframe(lost + Duration::from_millis(10)));
    let (decision, _, switch) = f.table.decide(true, lost + Duration::from_millis(40));
    assert_eq!(sent_on(&decision), Some(f.wg));
    assert_eq!(switch.map(|s| s.to), Some(CarrierKind::WireGuardUdp));
}

#[test]
fn a_recovered_route_takes_over_at_a_keyframe_while_the_old_one_keeps_sending() {
    let mut f = fixture();
    let now = Instant::now();
    f.webrtc_health.send_replace(false);
    f.table.decide(true, now);
    assert_eq!(f.table.current, Some(f.wg));
    f.webrtc_health.send_replace(true);
    assert!(f.table.switch_keyframe(now));
    let (decision, _, _) = f.table.decide(false, now);
    assert_eq!(sent_on(&decision), Some(f.wg), "P frames stay on the working route");
    let (decision, _, switch) = f.table.decide(true, now);
    assert_eq!(sent_on(&decision), Some(f.webrtc));
    assert!(switch.is_some());
}

#[test]
fn a_stalled_route_backs_off_and_is_tried_again() {
    let mut f = fixture();
    let start = Instant::now();
    f.table.decide(true, start);
    // Unanswered for 600 ms on a route current for 600 ms: stalled.
    f.webrtc_state.send_replace(state(600_000));
    let t = start + Duration::from_millis(600);
    assert!(f.table.check_stall(t));
    assert_eq!(f.table.target(t), Some(f.wg));
    assert_eq!(f.table.next_retry(t), Some(t + STALL_BACKOFF_MIN));
    f.table.decide(true, t);
    assert_eq!(f.table.current, Some(f.wg));
    // After the backoff it is tried again; a second stall waits twice as long.
    let retry = t + STALL_BACKOFF_MIN;
    assert_eq!(f.table.target(retry), Some(f.webrtc));
    f.table.decide(true, retry);
    let t2 = retry + Duration::from_millis(600);
    assert!(f.table.check_stall(t2));
    assert_eq!(f.table.next_retry(t2), Some(t2 + STALL_BACKOFF_MIN * 2));
}

#[test]
fn the_last_route_never_stalls_away() {
    let mut f = fixture();
    let now = Instant::now();
    f.webrtc_health.send_replace(false);
    f.table.decide(true, now);
    f.table.remove(f.webrtc);
    assert!(!f.table.check_stall(now + Duration::from_secs(5)));
}

#[test]
fn the_floor_never_stalls_away_while_the_preferred_route_backs_off() {
    let mut f = fixture();
    let start = Instant::now();
    f.table.decide(true, start);
    f.webrtc_state.send_replace(state(600_000));
    let t = start + Duration::from_millis(600);
    assert!(f.table.check_stall(t));
    f.table.decide(true, t);
    assert_eq!(f.table.current, Some(f.wg));
    // The tunnel is slow to answer too (a backed-up TURN over TLS stream),
    // but it is the floor: it stays usable.
    f._wg_state.send_replace(state(900_000));
    let later = t + Duration::from_millis(700);
    assert!(!f.table.check_stall(later));
    assert_eq!(f.table.target(later), Some(f.wg));
}

#[test]
fn no_route_left_closes_the_lane() {
    let mut table = Table::default();
    let (tx, rx) = mpsc::channel(1);
    table.add(CarrierKind::WireGuardUdp, tx, watch::channel(state(0)).1, watch::channel(true).1);
    drop(rx);
    assert!(matches!(table.decide(true, Instant::now()).0, Decision::Closed));
}
