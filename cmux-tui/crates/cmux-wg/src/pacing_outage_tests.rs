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
fn a_resend_on_a_link_that_delivers_is_loss_at_once() {
    let start = Instant::now();
    let mut pacer = sending(4, start);
    let now = start + Duration::from_millis(300);
    resend(&mut pacer, 1, now);
    assert_eq!(pacer.take_loss_resent(Some(now - Duration::from_millis(40))), 1);
    assert_eq!(pacer.take_loss_resent(Some(now)), 0, "counted once");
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
fn a_loss_after_the_recovery_is_loss() {
    let start = Instant::now();
    let mut pacer = sending(3, start);
    let back = start + Duration::from_secs(3);
    pacer.path_changed(false);
    resend(&mut pacer, 1, back);
    pacer.path_settled();
    assert_eq!(pacer.take_loss_resent(Some(back)), 0);
    // Data first sent after the silence ended, lost and sent again.
    let later = back + Duration::from_millis(500);
    pacer.push(tcp(LOCAL, REMOTE, 3 * SEGMENT, Some(1), SEGMENT as usize), later);
    assert_eq!(pacer.take_loss_resent(Some(later)), 0);
    let again = later + Duration::from_millis(400);
    resend(&mut pacer, 3, again);
    assert_eq!(pacer.take_loss_resent(Some(again)), 1);
}
