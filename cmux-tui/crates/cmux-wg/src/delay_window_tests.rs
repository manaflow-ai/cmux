use super::*;

/// A bulk sender held to a [`DelayWindow`] into one FIFO bottleneck of
/// `rate` bytes a second and `base` round trip, with an ACK per segment,
/// paced as the pacer paces bulk (twice the window a smoothed round trip,
/// unpaced before the first sample).
/// Returns the window and, over the last half of `run`, the bytes acked a
/// second and the largest queueing delay a segment met.
fn bottleneck(rate: f64, base: Duration, run: Duration) -> (u32, f64, Duration) {
    let (window, goodput, worst, _) = bottleneck_from_start(rate, base, run);
    (window, goodput, worst)
}

/// [`bottleneck`], and the largest queueing delay over the whole run, slow
/// start included.
fn bottleneck_from_start(
    rate: f64,
    base: Duration,
    run: Duration,
) -> (u32, f64, Duration, Duration) {
    bottleneck_jittered(rate, base, Duration::ZERO, false, run)
}

/// [`bottleneck_from_start`] on a path whose ACKs come back up to `jitter`
/// late (Wi-Fi's airtime contention and frame aggregation), still in order,
/// with the window told whether the route is a direct LAN one.
fn bottleneck_jittered(
    rate: f64,
    base: Duration,
    jitter: Duration,
    lan: bool,
    run: Duration,
) -> (u32, f64, Duration, Duration) {
    let start = Instant::now();
    let mut delay = DelayWindow::default();
    delay.set_lan(lan);
    // A fixed xorshift, so every run sees the same jitter.
    let mut seed = 0x9E37_79B9_7F4A_7C15u64;
    let mut late = move || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        jitter.mul_f64((seed % 1000) as f64 / 1000.0)
    };
    let mut last_ack = start;
    let mut now = start;
    let mut link_free = start;
    let (mut snd_max, mut snd_una) = (0u32, 0u32);
    // (ack time, ack number), in ack order (a FIFO keeps it).
    let mut acks: VecDeque<(Instant, u32)> = VecDeque::new();
    let half = start + run / 2;
    let (mut acked_after_half, mut worst_queue) = (0u64, Duration::ZERO);
    let mut worst_ever = Duration::ZERO;
    let (mut srtt, mut next_send): (Option<Duration>, Instant) = (None, start);
    let mut departed: VecDeque<(u32, Instant)> = VecDeque::new();
    while now < start + run {
        // Send what the window and the pacing allow.
        while next_send <= now
            && snd_max.wrapping_sub(snd_una) + SEGMENT <= delay.window.max(SEGMENT)
        {
            let begin = link_free.max(now);
            let queued = begin - now;
            if now >= half {
                worst_queue = worst_queue.max(queued);
            }
            worst_ever = worst_ever.max(queued);
            link_free = begin + Duration::from_secs_f64(f64::from(SEGMENT) / rate);
            snd_max = snd_max.wrapping_add(SEGMENT);
            delay.departed(snd_max, snd_max.wrapping_sub(snd_una), now);
            departed.push_back((snd_max, now));
            last_ack = last_ack.max(link_free + base + late());
            acks.push_back((last_ack, snd_max));
            if let Some(srtt) = srtt {
                let pace = 2.0 * f64::from(delay.window) / srtt.as_secs_f64();
                next_send = now + Duration::from_secs_f64(f64::from(SEGMENT) / pace);
            }
        }
        // The next event: an ACK, or the pacer's next send.
        let Some(&(at, ack)) = acks.front() else { break };
        if next_send > now && next_send < at {
            now = next_send;
            continue;
        }
        acks.pop_front();
        now = at;
        if let Some((_, sent)) = departed.pop_front() {
            let sample = now - sent;
            srtt = Some(srtt.map_or(sample, |srtt| (srtt * 7 + sample) / 8));
        }
        if now >= half {
            acked_after_half += u64::from(ack.wrapping_sub(snd_una));
        }
        snd_una = ack;
        delay.acked(ack, snd_max, now);
    }
    (delay.window, acked_after_half as f64 / (run / 2).as_secs_f64(), worst_queue, worst_ever)
}

#[test]
fn bulk_keeps_the_queue_near_the_target_at_full_rate_on_lte() {
    // lte: 12 Mbit/s, 70 ms.
    let rate = 12e6 / 8.0;
    let (window, goodput, worst) =
        bottleneck(rate, Duration::from_millis(70), Duration::from_secs(8));
    assert!(goodput > 0.95 * rate, "goodput {goodput:.0} of {rate:.0} B/s");
    assert!(worst <= TARGET * 3, "queue reached {worst:?}");
    let bdp = rate * 0.070;
    assert!(f64::from(window) < bdp * 1.3, "window {window} for a {bdp:.0} B product");
}

#[test]
fn slow_start_stops_near_the_product_on_lte() {
    // Doubling blind from half the product to past it queued a whole
    // round's extra (40 ms here, 60 to 110 ms behind the real stack's
    // jitter): every keystroke echo behind it waited that long.
    let rate = 12e6 / 8.0;
    let (_, goodput, _, worst) =
        bottleneck_from_start(rate, Duration::from_millis(70), Duration::from_secs(8));
    assert!(goodput > 0.95 * rate, "goodput {goodput:.0} of {rate:.0} B/s");
    // The first window leaves unpaced (no round trip yet): its own burst
    // is the largest queue left, 32 segments at 12 Mbit/s, about 25 ms.
    let first_burst = Duration::from_secs_f64(f64::from(INITIAL_WINDOW) / rate);
    assert!(worst <= first_burst + TARGET, "queue reached {worst:?}");
}

#[test]
fn a_fast_short_path_is_not_slowed() {
    // A LAN: 300 Mbit/s, 2 ms.
    let rate = 300e6 / 8.0;
    let (_, goodput, worst) = bottleneck(rate, Duration::from_millis(2), Duration::from_secs(2));
    assert!(goodput > 0.95 * rate, "goodput {goodput:.0} of {rate:.0} B/s");
    assert!(worst <= TARGET * 3, "queue reached {worst:?}");
}

#[test]
fn a_slow_long_path_keeps_a_short_queue() {
    // 1 Mbit/s, 600 ms.
    let rate = 1e6 / 8.0;
    let (_, goodput, worst) = bottleneck(rate, Duration::from_millis(600), Duration::from_secs(30));
    assert!(goodput > 0.9 * rate, "goodput {goodput:.0} of {rate:.0} B/s");
    // A segment alone takes 9.6 ms here: the target is two of them.
    let segment = Duration::from_secs_f64(f64::from(SEGMENT) / rate);
    assert!(worst <= segment * 3, "queue reached {worst:?}");
}

#[test]
fn a_standing_queue_shrinks_the_window() {
    let start = Instant::now();
    let mut delay = DelayWindow { window: 400_000, slow_start: false, ..DelayWindow::default() };
    delay.note_base(Duration::from_millis(70), start);
    delay.round_flight = 400_000;
    delay.adjust(Duration::from_millis(320));
    assert_eq!(delay.window, 200_000, "at most halved in one step");
    delay.round_flight = 200_000;
    delay.adjust(Duration::from_millis(100));
    // 200 000 x 75 / 100.
    assert_eq!(delay.window, 150_000);
}

#[test]
fn an_application_limited_round_does_not_grow_the_window() {
    let start = Instant::now();
    let mut delay = DelayWindow::default();
    delay.note_base(Duration::from_millis(70), start);
    delay.round_flight = INITIAL_WINDOW / 4;
    delay.adjust(Duration::from_millis(70));
    assert_eq!(delay.window, INITIAL_WINDOW);
    delay.round_flight = INITIAL_WINDOW;
    delay.adjust(Duration::from_millis(70));
    assert_eq!(delay.window, 2 * INITIAL_WINDOW, "slow start doubles a used window");
}

/// A window-limited sender on a route of round trip `rtt` with no queue:
/// each round, a window of segments leaves at once and is acknowledged one
/// round trip later.
fn rounds(delay: &mut DelayWindow, now: &mut Instant, seq: &mut u32, rtt: Duration, count: usize) {
    for _ in 0..count {
        let sent = *now;
        let window = delay.window.max(SEGMENT);
        let first = *seq;
        while seq.wrapping_sub(first) + SEGMENT <= window {
            *seq = seq.wrapping_add(SEGMENT);
            delay.departed(*seq, seq.wrapping_sub(first), sent);
        }
        *now = sent + rtt;
        let last = *seq;
        let mut ack = first;
        while ack != last {
            ack = ack.wrapping_add(SEGMENT);
            delay.acked(ack, last, *now);
        }
    }
}

#[test]
fn a_reported_path_change_starts_the_window_over() {
    let (lan, relay) = (Duration::from_millis(2), Duration::from_millis(40));
    let mut now = Instant::now();
    let mut seq = 0u32;
    let mut delay = DelayWindow::default();
    rounds(&mut delay, &mut now, &mut seq, lan, 12);
    assert_eq!(delay.base(), Some(lan));
    assert!(delay.window > INITIAL_WINDOW, "the LAN grew the window: {}", delay.window);
    // Told of the change, the window measures the relay as a new route.
    delay.path_changed();
    assert_eq!(delay.base(), None);
    assert_eq!(delay.window, INITIAL_WINDOW);
    rounds(&mut delay, &mut now, &mut seq, relay, 12);
    assert_eq!(delay.base(), Some(relay));
    assert!(delay.window > 8 * INITIAL_WINDOW, "the relay's window grows: {}", delay.window);
}

/// The path's round trip grows and nobody reports a route change (a phone that moves from Wi-Fi
/// to cellular on one tunnel, a pipe shaped after the link came up). Against the old base every
/// sample reads as a standing queue, and the window sat at its floor until the 10-minute history
/// forgot the short path: a 2.9 MB upload took 352 s on a 450 ms path with an empty queue
/// (bench, 2026-12-13), the real pair 249 s. A queue that does not drain while the window
/// shrinks is not this connection's queue.
#[test]
fn a_longer_path_nobody_reports_is_learned_within_a_few_rounds() {
    let (short, long) = (Duration::from_millis(300), Duration::from_millis(450));
    let mut now = Instant::now();
    let mut seq = 0u32;
    let mut delay = DelayWindow::default();
    rounds(&mut delay, &mut now, &mut seq, short, 12);
    assert_eq!(delay.base(), Some(short));
    let grown = delay.window;
    assert!(grown > INITIAL_WINDOW, "the short path grew the window: {grown}");
    // Each round's first segment left with nothing else on the wire, so its round trip is the
    // path's: learned from the first, with no cut (a sender that never has the wire empty
    // waits the rounds out: `a_few_samples_far_under_the_path_do_not_pin_the_window`).
    rounds(&mut delay, &mut now, &mut seq, long, 3);
    assert_eq!(delay.base(), Some(long), "the longer path is the base now");
    assert!(delay.window >= grown, "150 ms of path cuts no window: {}", delay.window);
    rounds(&mut delay, &mut now, &mut seq, long, 4);
    assert!(
        delay.window > 8 * INITIAL_WINDOW,
        "the window grows on the longer path: {}",
        delay.window
    );
}

/// A keystroke, or a transfer's first segment, leaves with nothing else on the wire: a round
/// trip far over the base is the path's, and the base moves before a round cuts the window.
#[test]
fn a_lone_segment_far_over_the_base_moves_the_base_and_cuts_nothing() {
    let (near, far) = (Duration::from_millis(4), Duration::from_millis(300));
    let mut now = Instant::now();
    let mut seq = 0u32;
    let mut delay = DelayWindow::default();
    rounds(&mut delay, &mut now, &mut seq, near, 2);
    assert_eq!(delay.base(), Some(near));
    let window = delay.window;
    seq = seq.wrapping_add(SEGMENT);
    delay.departed(seq, SEGMENT, now);
    now += far;
    delay.acked(seq, seq, now);
    assert_eq!(delay.base(), Some(far));
    assert_eq!(delay.window, window);
}

/// A few samples far under the path's round trip on a live connection, then the path as it was:
/// the real pair's trigger (2026-12-13). Its shaper was reloaded before each upload, which left
/// the link unshaped for about half a second (2 ms instead of 300 ms); too short for a path
/// change to be reported, long enough for one sample. That one sample was the base for ten
/// minutes and the next photo upload took 232 to 251 s. A moment on Wi-Fi or one segment that
/// beat a queue does the same. However few the low samples, the path is learned again.
#[test]
fn a_few_samples_far_under_the_path_do_not_pin_the_window() {
    let (path, dip) = (Duration::from_millis(300), Duration::from_millis(2));
    for low_samples in [1usize, 3, 10] {
        let mut now = Instant::now();
        let mut seq = 0u32;
        let mut delay = DelayWindow::default();
        rounds(&mut delay, &mut now, &mut seq, path, 12);
        for _ in 0..low_samples {
            seq = seq.wrapping_add(SEGMENT);
            delay.departed(seq, SEGMENT, now);
            now += dip;
            delay.acked(seq, seq, now);
        }
        assert_eq!(delay.base(), Some(dip), "{low_samples} low samples set the base");
        let since = now;
        let mut learned = None;
        for round in 1..=40usize {
            rounds(&mut delay, &mut now, &mut seq, path, 1);
            if learned.is_none() && delay.base() == Some(path) {
                learned = Some((round, now - since));
            }
            // A few rounds past it: this sender meets no bottleneck, and its window doubles.
            if learned.is_some_and(|(at, _)| round >= at + 4) {
                break;
            }
        }
        let Some((round, took)) = learned else {
            panic!(
                "after {low_samples} low samples the path is never learned again: base {:?}, window {}",
                delay.base(),
                delay.window
            );
        };
        assert!(
            took <= Duration::from_secs(5),
            "after {low_samples} low samples the path took {round} rounds, {took:?}, to learn"
        );
        assert!(
            delay.window > 8 * INITIAL_WINDOW,
            "after {low_samples} low samples the window grows again: {}",
            delay.window
        );
    }
}

/// A queue this connection built does drain when its window is cut: the base stays.
#[test]
fn a_queue_that_drains_keeps_the_base() {
    let base = Duration::from_millis(70);
    let mut now = Instant::now();
    let mut seq = 0u32;
    let mut delay = DelayWindow::default();
    rounds(&mut delay, &mut now, &mut seq, base, 12);
    for _ in 0..4 {
        // A few rounds of queue, then it is gone, again and again.
        rounds(
            &mut delay,
            &mut now,
            &mut seq,
            base + Duration::from_millis(60),
            REBASE_ROUNDS as usize - 2,
        );
        rounds(&mut delay, &mut now, &mut seq, base, 2);
    }
    assert_eq!(delay.base(), Some(base));
}

#[test]
fn a_path_change_starts_every_connection_window_over() {
    if !enabled() {
        return;
    }
    let mut now = Instant::now();
    let mut pacer = crate::pacing::Pacer::default();
    let (local, remote) = (1000, 2000);
    // One segment out and acknowledged 2 ms later: the LAN's base delay.
    pacer.push(tcp(local, remote, 0, Some(1), SEGMENT as usize), now);
    pacer.received(&tcp(remote, local, 1, Some(0), 0), now);
    assert!(matches!(pacer.pop(now), Ok(Some(_))));
    now += Duration::from_millis(2);
    pacer.received(&tcp(remote, local, 1, Some(SEGMENT), 0), now);
    assert_eq!(pacer.delay_base(local, remote), Some(Duration::from_millis(2)));
    // A silence that ended on the same route keeps what the route taught.
    pacer.path_changed(false, now);
    pacer.path_settled();
    assert_eq!(pacer.delay_base(local, remote), Some(Duration::from_millis(2)));
    pacer.path_changed(true, now);
    pacer.path_settled();
    assert_eq!(pacer.delay_base(local, remote), None, "the old route's base is forgotten");
    // The next segment's round trip on the relay is the new base.
    pacer.push(tcp(local, remote, SEGMENT, Some(1), SEGMENT as usize), now);
    let mut at = now;
    let sent = loop {
        match pacer.pop(at) {
            Ok(Some(_)) => break at,
            Ok(None) => panic!("the segment is held"),
            Err(later) => at = later,
        }
    };
    pacer.received(&tcp(remote, local, 1, Some(2 * SEGMENT), 0), sent + Duration::from_millis(40));
    assert_eq!(pacer.delay_base(local, remote), Some(Duration::from_millis(40)));
}

#[test]
fn a_resend_clears_the_samples() {
    let start = Instant::now();
    let mut delay = DelayWindow::default();
    delay.departed(1200, 1200, start);
    delay.departed(2400, 2400, start);
    delay.resent();
    assert!(delay.departures.is_empty(), "no sample after a resend (Karn)");
    delay.acked(2400, 2400, start + Duration::from_millis(500));
    assert_eq!(delay.base(), None);
}

#[test]
fn sequence_numbers_wrap() {
    let start = Instant::now();
    let mut delay = DelayWindow::default();
    let first = u32::MAX - 600;
    delay.departed(first, 1200, start);
    delay.departed(first.wrapping_add(1200), 2400, start);
    delay.acked(
        first.wrapping_add(1200),
        first.wrapping_add(1200),
        start + Duration::from_millis(70),
    );
    assert!(delay.departures.is_empty());
    assert_eq!(delay.base(), Some(Duration::from_millis(70)));
}

/// An IPv4 TCP segment from port `from` to port `to` (checksums left zero:
/// the pacer does not read them).
fn tcp(from: u16, to: u16, seq: u32, ack: Option<u32>, payload: usize) -> Vec<u8> {
    let total = u16::try_from(40 + payload).unwrap();
    let mut packet = vec![0x45, 0, 0, 0, 0, 0, 0, 0, 64, 6, 0, 0, 10, 0, 0, 1, 10, 0, 0, 2];
    packet[2..4].copy_from_slice(&total.to_be_bytes());
    if from > to {
        packet[12..20].rotate_left(4);
    }
    packet.extend(from.to_be_bytes());
    packet.extend(to.to_be_bytes());
    packet.extend(seq.to_be_bytes());
    packet.extend(ack.unwrap_or(0).to_be_bytes());
    packet.extend([0x50, if ack.is_some() { 0x10 } else { 0 }, 0xFF, 0xFF, 0, 0, 0, 0]);
    packet.resize(40 + payload, 0);
    packet
}

#[test]
fn a_resend_leaves_ahead_of_the_fresh_data_the_window_holds() {
    if !enabled() {
        return;
    }
    let now = Instant::now();
    let mut pacer = crate::pacing::Pacer::default();
    let (local, remote) = (1000, 2000);
    for index in 0..48 {
        pacer.push(tcp(local, remote, index * SEGMENT, Some(1), SEGMENT as usize), now);
    }
    // The handshake's ACK: none of the data acknowledged yet.
    pacer.received(&tcp(remote, local, 1, Some(0), 0), now);
    let mut sent = 0;
    while let Ok(Some(_)) = pacer.pop(now) {
        sent += 1;
    }
    assert_eq!(sent * SEGMENT, INITIAL_WINDOW, "the window holds the rest");
    assert!(matches!(pacer.pop(now), Ok(None)), "held for an ACK, not a time");
    // No ACK comes; TCP sends the first segment again.
    pacer.push(tcp(local, remote, 0, Some(1), SEGMENT as usize), now);
    let resent = pacer.pop(now).ok().flatten().expect("the resend leaves");
    assert_eq!(crate::pacing::segment(&resent).map(|segment| segment.seq), Some(0));
}

#[test]
fn acks_and_resends_leave_ahead_of_the_fresh_data_the_window_holds() {
    if !enabled() {
        return;
    }
    let now = Instant::now();
    let mut pacer = crate::pacing::Pacer::default();
    let (local, remote) = (1000, 2000);
    for index in 0..48 {
        pacer.push(tcp(local, remote, index * SEGMENT, Some(1), SEGMENT as usize), now);
    }
    pacer.received(&tcp(remote, local, 1, Some(0), 0), now);
    while let Ok(Some(_)) = pacer.pop(now) {}
    assert!(matches!(pacer.pop(now), Ok(None)), "held for an ACK, not a time");
    // The peer's data arrives and is acknowledged: the ACK must not wait
    // for an ACK of ours (a roam left both ends holding each other's).
    pacer.push(tcp(local, remote, 48 * SEGMENT, Some(1 + SEGMENT), 0), now);
    let ack = pacer.pop(now).ok().flatten().expect("the pure ACK leaves");
    assert_eq!(crate::pacing::segment(&ack).map(|segment| segment.len), Some(0));
    // The peer acknowledged the first segment, but the stack did not see it
    // (it dropped the segment carrying it) and resends it: not loss to the
    // pacer, yet it must leave too.
    pacer.received(&tcp(remote, local, 1, Some(SEGMENT), 0), now);
    pacer.push(tcp(local, remote, 0, Some(1 + SEGMENT), SEGMENT as usize), now);
    let resent = pacer.pop(now).ok().flatten().expect("the resend leaves");
    assert_eq!(crate::pacing::segment(&resent).map(|segment| segment.seq), Some(0));
    // A resend forced by a path change leaves as well.
    pacer.path_changed(false, now);
    pacer.push(tcp(local, remote, SEGMENT, Some(1 + SEGMENT), SEGMENT as usize), now);
    pacer.path_settled();
    // (Later: the resend's ACK above took an RTT sample, so it is paced.)
    let later = now + Duration::from_secs(1);
    let forced = pacer.pop(later).ok().flatten().expect("the forced resend leaves");
    assert_eq!(crate::pacing::segment(&forced).map(|segment| segment.seq), Some(SEGMENT));
}

/// A pacer whose connection 1000 -> 2000 has its delay window full: the
/// first `INITIAL_WINDOW` bytes left and the rest waits for an ACK.
fn held_pacer(now: Instant) -> crate::pacing::Pacer {
    let mut pacer = crate::pacing::Pacer::default();
    for index in 0..48 {
        pacer.push(tcp(1000, 2000, index * SEGMENT, Some(1), SEGMENT as usize), now);
    }
    pacer.received(&tcp(2000, 1000, 1, Some(0), 0), now);
    while let Ok(Some(_)) = pacer.pop(now) {}
    assert!(matches!(pacer.pop(now), Ok(None)), "held for an ACK");
    pacer
}

#[test]
fn a_pure_ack_leaves_ahead_of_the_fresh_data_the_window_holds() {
    if !enabled() {
        return;
    }
    let now = Instant::now();
    let mut pacer = held_pacer(now);
    // The peer's data arrives; the stack ACKs it with a pure ACK at its
    // SND.NXT (past the data held here).
    pacer.push(tcp(1000, 2000, 48 * SEGMENT, Some(5001), 0), now);
    let ack = pacer.pop(now).ok().flatten().expect("the ACK leaves");
    let ack = crate::pacing::segment(&ack).unwrap();
    assert_eq!((ack.len, ack.ack), (0, Some(5001)));
}

#[test]
fn an_ack_riding_on_held_data_leaves_on_its_own() {
    if !enabled() {
        return;
    }
    let now = Instant::now();
    let mut pacer = held_pacer(now);
    // The stack's next data segment carries the ACK of the peer's upload;
    // the window holds it, but the ACK must reach the peer.
    pacer.push(tcp(1000, 2000, 48 * SEGMENT, Some(9001), SEGMENT as usize), now);
    let packet = pacer.pop(now).ok().flatten().expect("a pure ACK leaves");
    assert_eq!(packet.len(), 40);
    assert_eq!(ones_sum(&packet[..20]), 0xFFFF, "IPv4 checksum");
    let mut pseudo = packet[12..20].to_vec();
    pseudo.extend([0, 6, 0, 20]);
    pseudo.extend(&packet[20..]);
    assert_eq!(ones_sum(&pseudo), 0xFFFF, "TCP checksum");
    let ack = crate::pacing::segment(&packet).unwrap();
    assert_eq!((ack.len, ack.ack), (0, Some(9001)));
    assert_eq!(ack.seq, INITIAL_WINDOW, "at what already left, inside the peer's window");
    assert!(matches!(pacer.pop(now), Ok(None)), "once per new ACK");
    // When the held data leaves, it carries the newest ACK, not its own.
    pacer.received(&tcp(2000, 1000, 1, Some(INITIAL_WINDOW), 0), now);
    let data = pacer.pop(now).ok().flatten().expect("the window opened");
    assert_eq!(crate::pacing::segment(&data).unwrap().ack, Some(9001));
}

#[test]
fn a_pure_ack_after_a_timeout_rewind_is_raised_into_the_peer_window() {
    if !enabled() {
        return;
    }
    let now = Instant::now();
    let mut pacer = held_pacer(now);
    // smoltcp timed out and rewound SND.NXT to SND.UNA (0): its pure ACK
    // would sit below the peer's RCV.NXT and be ignored there.
    pacer.push(tcp(1000, 2000, 0, Some(7001), 0), now);
    let ack = pacer.pop(now).ok().flatten().expect("the ACK leaves");
    let ack = crate::pacing::segment(&ack).unwrap();
    assert_eq!((ack.seq, ack.ack), (INITIAL_WINDOW, Some(7001)));
}

#[test]
fn a_full_pacer_still_sends_the_head_the_window_holds() {
    if !enabled() {
        return;
    }
    let now = Instant::now();
    let mut pacer = held_pacer(now);
    // The flight was lost and no ACK comes; the stack keeps emitting fresh
    // data until the pacer is full and refuses it more. Its retransmission
    // can then only enter once something leaves: held here for an ACK that
    // only the retransmission brings, the link stalls until it times out.
    let mut seq = 48 * SEGMENT;
    while pacer.has_room() {
        pacer.push(tcp(1000, 2000, seq, Some(1), SEGMENT as usize), now);
        seq += SEGMENT;
    }
    let head = pacer.pop(now).ok().flatten().expect("a full pacer sends its head");
    assert_eq!(crate::pacing::segment(&head).map(|segment| segment.seq), Some(INITIAL_WINDOW));
    assert!(pacer.has_room(), "room for the retransmission");
    pacer.push(tcp(1000, 2000, 0, Some(1), SEGMENT as usize), now);
    let resent = pacer.pop(now).ok().flatten().expect("the resend leaves");
    assert_eq!(crate::pacing::segment(&resent).map(|segment| segment.seq), Some(0));
}

/// The folded one's-complement sum of `bytes` (0xFFFF over a header whose
/// checksum is right).
fn ones_sum(bytes: &[u8]) -> u16 {
    let mut sum: u32 = bytes
        .chunks(2)
        .map(|pair| u32::from(u16::from_be_bytes([pair[0], *pair.get(1).unwrap_or(&0)])))
        .sum();
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    sum as u16
}

#[test]
fn the_fresh_data_the_window_holds_counts_as_held_for_its_stream() {
    if !enabled() {
        return;
    }
    let now = Instant::now();
    let mut pacer = crate::pacing::Pacer::default();
    let local: std::net::SocketAddr = "10.0.0.1:1000".parse().unwrap();
    let remote: std::net::SocketAddr = "10.0.0.2:2000".parse().unwrap();
    assert_eq!(pacer.held(local, remote), 0, "nothing emitted");
    for index in 0..48 {
        pacer.push(tcp(1000, 2000, index * SEGMENT, Some(1), SEGMENT as usize), now);
    }
    pacer.received(&tcp(2000, 1000, 1, Some(0), 0), now);
    while let Ok(Some(_)) = pacer.pop(now) {}
    // smoltcp counts all 48 segments in flight; a frame written after them
    // waits for the ones still here.
    assert_eq!(pacer.held(local, remote), (48 * SEGMENT) as usize - INITIAL_WINDOW as usize);
    assert_eq!(pacer.held(remote, local), 0, "the other direction holds nothing");
}

/// On a direct LAN route the window holds nothing back: Wi-Fi's own round-trip swings read as a
/// queue and shrank it toward its floor (3.3 Mbit/s of file data on a Wi-Fi LAN, 2026-12-19). It
/// keeps measuring there, and holds again once the route leaves the LAN.
/// 100 Mbit/s of Wi-Fi with a 3 ms round trip.
fn wifi(jitter_ms: u64, lan: bool) -> (f64, Duration) {
    let rate = 100e6 / 8.0;
    let (_, goodput, worst, _) = bottleneck_jittered(
        rate,
        Duration::from_millis(3),
        Duration::from_millis(jitter_ms),
        lan,
        Duration::from_secs(10),
    );
    (goodput / rate, worst)
}

#[test]
fn wifi_jitter_reads_as_a_queue_under_the_wide_area_target() {
    // The cause: a 116 MB video came at 3 Mbit/s over a home network.
    assert!(wifi(15, false).0 < 0.3, "{:?}", wifi(15, false));
    assert!(wifi(30, false).0 < 0.05, "{:?}", wifi(30, false));
}

#[test]
fn a_direct_lan_route_keeps_the_path_full_through_wifi_jitter() {
    for jitter in [0, 15, 30] {
        let (share, worst) = wifi(jitter, true);
        assert!(share > 0.95, "jitter {jitter} ms: {share:.2} of the path");
        // A keystroke's echo behind the bulk waits at most this long.
        assert!(worst <= LAN_TARGET + TARGET, "jitter {jitter} ms: queue reached {worst:?}");
    }
}

#[test]
fn the_pacer_tells_every_connection_it_is_on_a_lan() {
    let mut pacer = crate::pacing::Pacer::default();
    let now = Instant::now();
    pacer.push(tcp(1000, 2000, 0, Some(1), SEGMENT as usize), now);
    pacer.set_lan(true);
    pacer.push(tcp(1001, 2000, 0, Some(1), SEGMENT as usize), now);
    assert!(pacer.delay_windows().iter().all(|delay| delay.target() == LAN_TARGET));
    pacer.set_lan(false);
    assert!(pacer.delay_windows().iter().all(|delay| delay.target() == TARGET));
}
