//! Which segments sent again are loss, for ultra mode's Auto ([`super::outage`]).

use std::time::Duration;

use tokio::time::Instant;

use super::Pacer;
use super::outage::{MARK_LIFE, RECOVERY_CAP, RECOVERY_TAIL};

const SEGMENT: u32 = 1000;
const LOCAL: u16 = 1000;
const REMOTE: u16 = 2000;

fn tcp(from: u16, to: u16, seq: u32, ack: Option<u32>, payload: usize) -> Vec<u8> {
    let total = u16::try_from(40 + payload).unwrap();
    let mut packet = vec![0x45, 0, 0, 0, 0, 0, 0, 0, 64, 6, 0, 0, 10, 0, 0, 1, 10, 0, 0, 2];
    packet[2..4].copy_from_slice(&total.to_be_bytes());
    if from > to {
        packet[12..20].rotate_left(4); // The peer's: the addresses the other way round.
    }
    packet.extend(from.to_be_bytes());
    packet.extend(to.to_be_bytes());
    packet.extend(seq.to_be_bytes());
    packet.extend(ack.unwrap_or(0).to_be_bytes());
    packet.extend([0x50, if ack.is_some() { 0x10 } else { 0 }, 0xFF, 0xFF, 0, 0, 0, 0]);
    packet.resize(40 + payload, 0);
    packet
}

/// A connection that sent `segments` and had the first acknowledged, the peer heard at `now`.
fn sending(segments: u32, now: Instant) -> Pacer {
    let mut pacer = Pacer::default();
    for index in 0..segments {
        pacer.push(tcp(LOCAL, REMOTE, index * SEGMENT, Some(1), SEGMENT as usize), now);
    }
    pacer.received(&tcp(REMOTE, LOCAL, 1, Some(SEGMENT), 0), now);
    assert_eq!(pacer.take_loss_resent(Some(now)), 0);
    pacer
}

fn resend(pacer: &mut Pacer, index: u32, now: Instant) {
    pacer.push(tcp(LOCAL, REMOTE, index * SEGMENT, Some(1), SEGMENT as usize), now);
}

#[test]
fn a_resend_on_a_link_that_delivers_is_loss_as_soon_as_the_peer_is_heard() {
    let start = Instant::now();
    let mut pacer = sending(4, start);
    let now = start + Duration::from_millis(300);
    resend(&mut pacer, 1, now);
    // The peer's last data is 40 ms old: nothing says yet whether the link still delivers.
    assert_eq!(
        pacer.take_loss_resent(Some(now - Duration::from_millis(40))),
        0,
        "the verdict waits for the peer"
    );
    // On a link that delivers the peer's next datagram is milliseconds away.
    assert_eq!(pacer.take_loss_resent(Some(now + Duration::from_millis(5))), 1);
    assert_eq!(pacer.take_loss_resent(Some(now + Duration::from_millis(5))), 0, "counted once");
}

#[test]
fn a_resend_in_an_outages_first_moments_is_not_loss() {
    // Measured (bench, 3 s outages): the first timers fire 194, 366 and 370 ms after the peer's
    // last data, before any silence is long enough to notice. Counted at once, they turned
    // repair on at the start of every outage.
    let start = Instant::now();
    let mut pacer = sending(6, start);
    for (at, index) in [(194, 1), (366, 2), (370, 3), (1000, 1), (2000, 1)] {
        resend(&mut pacer, index, start + Duration::from_millis(at));
        assert_eq!(pacer.take_loss_resent(Some(start)), 0, "resend at {at} ms into the silence");
    }
    let back = start + Duration::from_secs(3);
    pacer.path_changed(false, back);
    resend(&mut pacer, 1, back);
    pacer.path_settled();
    assert_eq!(pacer.take_loss_resent(Some(back)), 0, "the outage's resends are dropped");
}

#[test]
fn a_resend_answered_soon_after_a_short_silence_is_loss() {
    // An idle link loses one segment: the timer fires 1 s later and the ACK comes 0.3 s on.
    let start = Instant::now();
    let mut pacer = sending(2, start);
    let fired = start + Duration::from_secs(1);
    resend(&mut pacer, 1, fired);
    assert_eq!(pacer.take_loss_resent(Some(start)), 0, "the verdict waits for the peer");
    let heard = fired + Duration::from_millis(300);
    assert_eq!(pacer.take_loss_resent(Some(heard)), 1);
}

#[test]
fn resends_through_an_outage_and_its_recovery_are_not_loss() {
    let start = Instant::now();
    let mut pacer = sending(6, start);
    // The path passes nothing for 3 s: the timer fires at 1 s and at 2 s.
    for (at, index) in [(1000, 1), (2000, 1)] {
        let now = start + Duration::from_millis(at);
        resend(&mut pacer, index, now);
        assert_eq!(pacer.take_loss_resent(Some(start)), 0);
    }
    // The peer is heard again: the driver says so, and what was in flight is sent again.
    let back = start + Duration::from_secs(3);
    pacer.path_changed(false, back);
    resend(&mut pacer, 1, back);
    pacer.path_settled();
    assert_eq!(pacer.take_loss_resent(Some(back)), 0, "the outage's resends are dropped");
    // Recovery goes on for seconds on a slow path: every segment that was in flight when the
    // silence ended may be sent again, and none of them is loss.
    for (at, index) in [(3400, 2), (5000, 3), (9000, 5)] {
        let now = start + Duration::from_millis(at);
        resend(&mut pacer, index, now);
        assert_eq!(pacer.take_loss_resent(Some(now)), 0, "segment {index} at {at} ms");
    }
}

#[test]
fn data_first_sent_while_a_connection_recovers_and_sent_again_is_not_loss() {
    // Measured (same bench): once the path is back, what the outage held is still in the
    // carrier's queue for seconds, so the timer of data first sent then fires too. All 15
    // resends counted after an outage's end were such data, on a carrier that drops nothing.
    let start = Instant::now();
    let mut pacer = sending(3, start);
    let back = start + Duration::from_secs(3);
    pacer.path_changed(false, back);
    resend(&mut pacer, 1, back);
    pacer.path_settled();
    assert_eq!(pacer.take_loss_resent(Some(back)), 0);
    let later = back + Duration::from_millis(500);
    pacer.push(tcp(LOCAL, REMOTE, 3 * SEGMENT, Some(1), SEGMENT as usize), later);
    let again = later + Duration::from_millis(900);
    resend(&mut pacer, 3, again);
    assert_eq!(
        pacer.take_loss_resent(Some(again)),
        0,
        "the connection has not acknowledged what was in flight yet"
    );
}

#[test]
fn a_loss_after_the_recovery_is_loss() {
    let start = Instant::now();
    let mut pacer = sending(3, start);
    let back = start + Duration::from_secs(3);
    pacer.path_changed(false, back);
    resend(&mut pacer, 1, back);
    pacer.path_settled();
    assert_eq!(pacer.take_loss_resent(Some(back)), 0);
    // The peer acknowledges everything that was in flight when the silence ended: recovered.
    let recovered = back + Duration::from_millis(400);
    pacer.received(&tcp(REMOTE, LOCAL, 1, Some(3 * SEGMENT), 0), recovered);
    // Data first sent after that, lost and sent again.
    let later = recovered + Duration::from_millis(100);
    pacer.push(tcp(LOCAL, REMOTE, 3 * SEGMENT, Some(1), SEGMENT as usize), later);
    assert_eq!(pacer.take_loss_resent(Some(later)), 0);
    let again = later + Duration::from_millis(1400);
    resend(&mut pacer, 3, again);
    assert_eq!(pacer.take_loss_resent(Some(later)), 0, "the verdict waits for the peer");
    assert_eq!(pacer.take_loss_resent(Some(again + Duration::from_millis(5))), 1);
}

/// A second connection of the tunnel (the input lane beside a bulk one).
const KEYS: u16 = 1001;
const KEYS_REMOTE: u16 = 2001;

fn send_on(pacer: &mut Pacer, local: u16, remote: u16, index: u32, now: Instant) {
    pacer.push(tcp(local, remote, index * SEGMENT, Some(1), SEGMENT as usize), now);
}

/// The peer acknowledges segments up to `upto` (not included) of the connection from `local`.
fn acknowledge(pacer: &mut Pacer, local: u16, remote: u16, upto: u32, now: Instant) {
    pacer.received(&tcp(remote, local, 1, Some(upto * SEGMENT), 0), now);
}

/// A bulk connection with three segments in flight and the input lane's with nothing in
/// flight, then a silence of 3 s; the path is back at the instant returned.
fn two_after_an_outage(start: Instant) -> (Pacer, Instant) {
    let mut pacer = sending(3, start);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 0, start);
    acknowledge(&mut pacer, KEYS, KEYS_REMOTE, 1, start);
    assert_eq!(pacer.take_loss_resent(Some(start)), 0);
    let back = start + Duration::from_secs(3);
    pacer.path_changed(false, back);
    resend(&mut pacer, 1, back);
    pacer.path_settled();
    assert_eq!(pacer.take_loss_resent(Some(back)), 0);
    (pacer, back)
}

#[test]
fn a_keystroke_sent_again_while_another_connection_recovers_is_not_loss() {
    // Measured (bench trace, both earlier rules on): 0.7 s after two bulk connections' last
    // recovery resends, one 17-byte segment of the input lane was sent again. Its connection
    // had nothing in flight when the path came back, so it never recovered itself; the link
    // dropped nothing, its acknowledgement waited behind the others' recovery. That one
    // segment turned repair on for 30 s.
    let start = Instant::now();
    let (mut pacer, back) = two_after_an_outage(start);
    let typed = back + Duration::from_millis(2000);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, typed);
    assert_eq!(pacer.take_loss_resent(Some(typed)), 0); // The peer is heard all along.
    let again = typed + Duration::from_millis(900);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, again);
    assert_eq!(pacer.take_loss_resent(Some(again)), 0, "the bulk connection still recovers");
}

#[test]
fn a_flight_sent_again_after_its_own_recovery_while_another_recovers_is_not_loss() {
    // Measured (same trace): a bulk connection whose own mark was acknowledged timed out on
    // 50 KB first sent after the outage and sent all 41 segments again, in the same 100 ms
    // as 33 recovery resends of another connection.
    let start = Instant::now();
    let mut pacer = sending(3, start);
    for index in 0..2 {
        send_on(&mut pacer, KEYS, KEYS_REMOTE, index, start);
    }
    acknowledge(&mut pacer, KEYS, KEYS_REMOTE, 1, start);
    let back = start + Duration::from_secs(3);
    pacer.path_changed(false, back);
    resend(&mut pacer, 1, back);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, back);
    pacer.path_settled();
    // The second connection recovered: all that was in flight is acknowledged.
    let recovered = back + Duration::from_millis(600);
    acknowledge(&mut pacer, KEYS, KEYS_REMOTE, 2, recovered);
    for index in 2..6 {
        send_on(&mut pacer, KEYS, KEYS_REMOTE, index, recovered);
    }
    assert_eq!(pacer.take_loss_resent(Some(recovered)), 0); // The peer is heard all along.
    let again = recovered + Duration::from_millis(1900);
    for index in 2..6 {
        send_on(&mut pacer, KEYS, KEYS_REMOTE, index, again);
    }
    assert_eq!(pacer.take_loss_resent(Some(again)), 0, "the first connection still recovers");
}

#[test]
fn the_recovery_lasts_one_timeout_past_the_last_acknowledged_mark() {
    let start = Instant::now();
    let (mut pacer, back) = two_after_an_outage(start);
    // Everything that was in flight is acknowledged: what waits behind it in the carrier's
    // queue was sent up to one timeout ago, and its timer may still fire.
    let recovered = back + Duration::from_millis(400);
    acknowledge(&mut pacer, LOCAL, REMOTE, 3, recovered);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, recovered);
    let within = recovered + RECOVERY_TAIL - Duration::from_millis(50);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, within);
    assert_eq!(pacer.take_loss_resent(Some(within)), 0, "within one timeout of the recovery");
    let past = recovered + RECOVERY_TAIL + Duration::from_millis(50);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, past);
    assert_eq!(pacer.take_loss_resent(Some(past)), 1, "past it a resend is loss again");
}

#[test]
fn a_mark_never_acknowledged_stops_excusing_after_its_life() {
    // A connection that died in the outage never acknowledges its mark: it must not mute loss
    // detection for the tunnel.
    let start = Instant::now();
    let (mut pacer, back) = two_after_an_outage(start);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, back);
    let within = back + MARK_LIFE - Duration::from_millis(100);
    assert_eq!(pacer.take_loss_resent(Some(within - Duration::from_millis(100))), 0); // Heard.
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, within);
    assert_eq!(pacer.take_loss_resent(Some(within)), 0);
    let past = back + MARK_LIFE + Duration::from_millis(100);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, past);
    assert_eq!(pacer.take_loss_resent(Some(past)), 1, "the dead connection's mark is too old");
    // The dead connection's own resends count again too.
    resend(&mut pacer, 1, past + Duration::from_millis(10));
    assert_eq!(pacer.take_loss_resent(Some(past + Duration::from_millis(20))), 1);
}

#[test]
fn a_steady_loss_that_starts_in_the_recovery_is_seen_by_the_cap_at_the_latest() {
    // The worst case for the window: a slow path (4 s round trip, so one timeout is 8 s) and
    // a mark acknowledged just inside its life. The whole excused window still ends
    // [`RECOVERY_CAP`] after the path came back.
    let start = Instant::now();
    let mut pacer = sending(3, start);
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 0, start);
    while pacer.pop(start).ok().flatten().is_some() {}
    let slow = start + Duration::from_secs(4);
    acknowledge(&mut pacer, KEYS, KEYS_REMOTE, 1, slow);
    assert_eq!(pacer.take_loss_resent(Some(slow)), 0);
    let back = slow + Duration::from_secs(3);
    pacer.path_changed(false, back);
    resend(&mut pacer, 1, back);
    pacer.path_settled();
    // The input lane loses a segment every 500 ms from the moment the path is back.
    send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, back);
    let mut seen = None;
    for step in 1..=40 {
        let now = back + Duration::from_millis(500 * step);
        if now + Duration::from_millis(500) == back + MARK_LIFE {
            acknowledge(&mut pacer, LOCAL, REMOTE, 3, now);
        }
        send_on(&mut pacer, KEYS, KEYS_REMOTE, 1, now);
        if pacer.take_loss_resent(Some(now)) > 0 {
            seen = Some(now);
            break;
        }
    }
    let seen = seen.expect("the loss is never seen");
    assert!(seen > back + MARK_LIFE, "still excused one timeout past the recovery");
    assert!(seen <= back + RECOVERY_CAP + Duration::from_millis(500), "{:?}", seen - back);
}

/// A connection that sent `segments` one path round trip `path` ago and had the first
/// acknowledged at `now`: the pacer knows the path's round trip.
fn sending_over(segments: u32, path: Duration, now: Instant) -> Pacer {
    let mut pacer = Pacer::default();
    let sent = now - path;
    for index in 0..segments {
        pacer.push(tcp(LOCAL, REMOTE, index * SEGMENT, Some(1), SEGMENT as usize), sent);
        assert!(matches!(pacer.pop(sent), Ok(Some(_))), "segment {index} leaves");
    }
    pacer.received(&tcp(REMOTE, LOCAL, 1, Some(SEGMENT), 0), now);
    assert_eq!(pacer.delay_base(LOCAL, REMOTE), Some(path));
    assert_eq!(pacer.take_loss_resent(Some(now)), 0);
    pacer
}

/// The start of an upload on a slow path (bench, 2026-12-13, 1.5 Mbit/s, 300 ms, no loss): the
/// other end's small segments wait behind the upload's first burst, a timer fires, one segment
/// is sent again, and its acknowledgement, already on its way for the first copy, arrives a
/// few milliseconds later. That one resend held repair on for 30 s, at a quarter more bytes:
/// the second of two uploads took 26 s instead of 17.5 s. An acknowledgement that arrives
/// sooner than one path round trip after the resend cannot be for the resend.
#[test]
fn a_resend_acknowledged_sooner_than_the_path_allows_was_not_loss() {
    let path = Duration::from_millis(300);
    let start = Instant::now() + path;
    let mut pacer = sending_over(4, path, start);
    let now = start + Duration::from_millis(600);
    resend(&mut pacer, 1, now);
    // The first copy's acknowledgement, 40 ms after the resend: before Auto was told.
    let acked = now + Duration::from_millis(40);
    pacer.received(&tcp(REMOTE, LOCAL, 1, Some(2 * SEGMENT), 0), acked);
    assert_eq!(pacer.take_loss_resent(Some(acked)), 0, "never told to Auto");
    assert_eq!(pacer.take_spurious_resent(), 0, "nothing to take back");
}

#[test]
fn a_resend_auto_was_told_of_is_taken_back_when_its_acknowledgement_is_that_early() {
    let path = Duration::from_millis(300);
    let start = Instant::now() + path;
    let mut pacer = sending_over(4, path, start);
    let now = start + Duration::from_millis(600);
    resend(&mut pacer, 1, now);
    // The peer's next data is heard first: the resend is handed to Auto as loss.
    assert_eq!(pacer.take_loss_resent(Some(now + Duration::from_millis(5))), 1);
    assert_eq!(pacer.take_spurious_resent(), 0);
    pacer.received(&tcp(REMOTE, LOCAL, 1, Some(2 * SEGMENT), 0), now + Duration::from_millis(40));
    assert_eq!(pacer.take_spurious_resent(), 1, "taken back");
    assert_eq!(pacer.take_spurious_resent(), 0, "once");
}

#[test]
fn a_resend_acknowledged_a_round_trip_later_stays_loss() {
    let path = Duration::from_millis(300);
    let start = Instant::now() + path;
    let mut pacer = sending_over(4, path, start);
    let now = start + Duration::from_millis(600);
    resend(&mut pacer, 1, now);
    assert_eq!(pacer.take_loss_resent(Some(now + Duration::from_millis(5))), 1);
    // The resend itself got there and back: it was needed.
    pacer.received(&tcp(REMOTE, LOCAL, 1, Some(2 * SEGMENT), 0), now + path);
    assert_eq!(pacer.take_spurious_resent(), 0);
}
