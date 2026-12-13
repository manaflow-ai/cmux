//! Which segments sent again are loss, for ultra mode's Auto ([`super::outage`]).

use std::time::Duration;

use tokio::time::Instant;

use super::Pacer;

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
    pacer.path_changed(false);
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
    pacer.path_changed(false);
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
    pacer.path_changed(false);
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
    pacer.path_changed(false);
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
    let again = later + Duration::from_millis(400);
    resend(&mut pacer, 3, again);
    assert_eq!(pacer.take_loss_resent(Some(later)), 0, "the verdict waits for the peer");
    assert_eq!(pacer.take_loss_resent(Some(again + Duration::from_millis(5))), 1);
}
