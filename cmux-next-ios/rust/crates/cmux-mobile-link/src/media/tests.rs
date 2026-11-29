use super::*;

/// verify/hybrid-link.md: the phone's gate between the tunnel and the
/// media session.
#[test]
fn a_late_older_keyframe_of_the_left_route_never_takes_the_gate_back() {
    let t0 = std::time::Instant::now();
    let ms = |n| t0 + std::time::Duration::from_millis(n);
    let (tunnel, session) = (1, 2);
    let mut gate = Gate::default();
    assert_eq!(gate.admit(tunnel, true, None, 1000, ms(0)), Admit::Pass);
    assert_eq!(gate.admit(tunnel, false, None, 2500, ms(16)), Admit::Pass);
    // The Mac switches at keyframe K (ts 4000) on the session...
    assert_eq!(gate.admit(session, true, None, 4000, ms(30)), Admit::Pass);
    // ...and an older keyframe K' (ts 3000) it sent on the tunnel just
    // before arrives late over TURN over TLS: it does not pass.
    assert_eq!(gate.admit(tunnel, true, None, 3000, ms(40)), Admit::Reject);
    assert_eq!(gate.admit(tunnel, false, None, 3500, ms(45)), Admit::Reject);
    assert_eq!(gate.admit(session, false, None, 5500, ms(46)), Admit::Pass);
    // Falling back: a newer keyframe from the tunnel takes it.
    assert_eq!(gate.admit(tunnel, true, None, 9000, ms(300)), Admit::Pass);
    assert_eq!(gate.admit(session, false, None, 8000, ms(301)), Admit::Reject);
}

/// Each tab's browser host has its own capture clock (its process start),
/// so a tab opened later has RTP timestamps minutes behind the tab before.
/// After it takes the lane, a route switch at its keyframe must pass: it
/// is not a late keyframe of the route the Mac left (2026-10-24 freeze:
/// the phone rejected every keyframe and asked again 4 times a second).
#[test]
fn a_later_tabs_keyframe_on_the_next_route_passes_although_its_clock_is_behind() {
    let t0 = std::time::Instant::now();
    let ms = |n| t0 + std::time::Duration::from_millis(n);
    let (tunnel, session) = (1, 2);
    let (old_tab, new_tab) = (Some(0xa), Some(0xb));
    let minutes = 3 * 60 * 90_000u32;
    let mut gate = Gate::default();
    assert_eq!(gate.admit(session, true, old_tab, minutes, ms(0)), Admit::Pass);
    assert_eq!(gate.admit(session, false, old_tab, minutes + 1500, ms(16)), Admit::Pass);
    // The new tab takes the lane on the same route.
    assert_eq!(gate.admit(session, true, new_tab, 1000, ms(30)), Admit::Pass);
    assert_eq!(gate.admit(session, false, new_tab, 2500, ms(46)), Admit::Pass);
    // The media session fails: the Mac moves to the tunnel at a keyframe.
    assert_eq!(gate.admit(tunnel, true, new_tab, 4000, ms(300)), Admit::Pass);
    assert_eq!(gate.admit(tunnel, false, new_tab, 5500, ms(316)), Admit::Pass);
    // A late keyframe of the same tab on the route it left still does not pass.
    assert_eq!(gate.admit(session, true, new_tab, 3000, ms(320)), Admit::Reject);
}

/// The single-tab freeze (verify/browser-freeze/results-2.md): on a still
/// page the host paints nothing new, so every keyframe a request gets is
/// a re-encode with the same capture time. The first went out on the
/// route the Mac left; the copies on the new route have the same
/// timestamp, and the gate rejected them all and asked again forever.
#[test]
fn a_still_pages_keyframe_with_the_same_timestamp_on_the_next_route_passes() {
    let t0 = std::time::Instant::now();
    let ms = |n| t0 + std::time::Duration::from_millis(n);
    let (tunnel, track) = (1, 2);
    let tab = Some(0x7a3d_70b3);
    let mut gate = Gate::default();
    assert_eq!(gate.admit(tunnel, true, tab, 58_241_389, ms(0)), Admit::Pass);
    // The Mac switches at a keyframe of the same still picture.
    assert_eq!(gate.admit(track, true, tab, 58_241_389, ms(10)), Admit::Reject);
    // Asked again: another copy, same timestamp, once the tunnel went quiet.
    assert_eq!(gate.admit(track, true, tab, 58_241_389, ms(270)), Admit::Pass);
    assert_eq!(gate.admit(track, false, tab, 58_241_400, ms(290)), Admit::Pass);
    // A late copy on the route it left, right after, does not take it back.
    assert_eq!(gate.admit(tunnel, true, tab, 58_241_400, ms(300)), Admit::Reject);
}

#[test]
fn a_source_stuck_behind_the_gate_asks_for_a_keyframe() {
    let t0 = std::time::Instant::now();
    let ms = |n| t0 + std::time::Duration::from_millis(n);
    let mut gate = Gate::default();
    assert_eq!(gate.admit(2, true, None, 1000, ms(0)), Admit::Pass);
    // The session went quiet; only the tunnel's P frames come.
    assert_eq!(gate.admit(1, false, None, 2000, ms(100)), Admit::Reject);
    assert_eq!(gate.admit(1, false, None, 3000, ms(260)), Admit::RejectAndAsk);
    assert_eq!(gate.admit(1, false, None, 3500, ms(300)), Admit::Reject, "asked at most every 250 ms");
    assert_eq!(gate.admit(1, false, None, 4000, ms(520)), Admit::RejectAndAsk);
    assert_eq!(gate.admit(1, true, None, 4500, ms(540)), Admit::Pass);
}

#[test]
fn a_timestamp_slightly_ahead_of_the_clock_estimate_is_now() {
    let now = 50_000_000;
    assert_eq!(capture_us_from_rtp(rtp_timestamp(now + 2_000), now), now);
    assert_eq!(capture_us_from_rtp(rtp_timestamp(now), now), now);
}

#[test]
fn rtp_timestamps_round_trip_to_the_capture_time() {
    for capture in [0u64, 1_234_567, 47_721_858_833, 900_000_000_000] {
        for lag in [0u64, 16_000, 900_000] {
            let back = capture_us_from_rtp(rtp_timestamp(capture), capture + lag);
            assert!(back.abs_diff(capture) <= 12, "capture {capture} lag {lag} back {back}");
        }
    }
}

/// A carrier that takes every packet and never answers.
struct Sink;

impl MediaCarrier for Sink {
    fn kind(&self) -> CarrierKind {
        CarrierKind::WireGuardUdp
    }
    fn twcc_ext_id(&self) -> u8 {
        1
    }
    fn send_rtp<'a>(&'a self, _: &'a rtp::packet::Packet) -> BoxFuture<'a, Result<(), MediaError>> {
        Box::pin(async { Ok(()) })
    }
    fn send_rtcp(&self, _: RtcpPackets) -> BoxFuture<'_, Result<(), MediaError>> {
        Box::pin(async { Ok(()) })
    }
    fn recv_rtp(&self) -> BoxFuture<'_, Option<rtp::packet::Packet>> {
        Box::pin(std::future::pending())
    }
    fn recv_rtcp(&self) -> BoxFuture<'_, Option<RtcpPackets>> {
        Box::pin(std::future::pending())
    }
}

/// `cmux device traffic` (cmux-mobile-host traffic.rs): a claim's meter
/// counts a frame only once the lane hands it to a route. A frame the
/// lane refuses (here: a preempted claim's) counts nothing.
#[tokio::test]
async fn a_claims_meter_counts_frames_handed_to_a_route_only() {
    let out = VideoOut::start(Arc::new(Sink), SenderConfig::default(), None);
    let meter = Arc::new(crate::link::ByteMeter::default());
    let mut first = out.claim();
    first.count_into(Arc::clone(&meter));
    let keyframe = h264::tests::access_unit(true, 3000, 7);
    let size = keyframe.len() as u64;
    first.send(OutgoingFrame { access_unit: keyframe, capture_us: 1 }).await.unwrap();
    assert_eq!(meter.sent(), size);
    let delta = h264::tests::access_unit(false, 500, 9);
    let delta_size = delta.len() as u64;
    first.send(OutgoingFrame { access_unit: delta, capture_us: 2 }).await.unwrap();
    assert_eq!(meter.sent(), size + delta_size);
    // A newer claim takes the lane: the old one's frames are refused, uncounted.
    let _second = out.claim();
    let refused = h264::tests::access_unit(false, 800, 5);
    assert!(first.send(OutgoingFrame { access_unit: refused, capture_us: 3 }).await.is_err());
    assert_eq!(meter.sent(), size + delta_size);
    assert_eq!(meter.received(), 0);
}
