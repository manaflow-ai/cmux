use std::collections::BTreeSet;

use super::{ChiefOrder, HOLD_LIMIT_MS, Step};

/// The phone's glue, as `ChiefDaemonBackend` uses the order: its cursor, the bodies it keeps for
/// held events, and what it applied.
#[derive(Default)]
struct Phone {
    order: ChiefOrder,
    cursor: u64,
    bodies: BTreeSet<u64>,
    applied: Vec<u64>,
    resyncs: u32,
}

impl Phone {
    fn got(&mut self, shown: bool, rev: u64, now_ms: u64) -> Step {
        let step = self.order.offer(self.cursor, shown, rev, now_ms);
        match step {
            Step::Apply => {
                self.apply(rev);
                self.drain(now_ms);
            }
            Step::Hold => {
                self.bodies.insert(rev);
            }
            Step::Resync => self.resyncs += 1,
            Step::Drop => {}
        }
        step
    }

    /// The conversation was read again up to `rev` (a snapshot moved the cursor).
    fn read(&mut self, rev: u64, now_ms: u64) {
        self.cursor = self.cursor.max(rev);
        self.drain(now_ms);
    }

    fn apply(&mut self, rev: u64) {
        self.applied.push(rev);
        self.cursor = rev;
    }

    fn drain(&mut self, now_ms: u64) {
        while let Some(rev) = self.order.next(self.cursor, now_ms) {
            assert!(self.bodies.remove(&rev), "the order gave {rev}, which the phone never held");
            self.apply(rev);
        }
        let cursor = self.cursor;
        self.bodies.retain(|rev| *rev > cursor);
        assert_eq!(
            u32::try_from(self.bodies.len()).ok(),
            Some(self.order.held()),
            "the phone and the order hold the same events"
        );
    }
}

/// A small generator, so the runs repeat (xorshift64).
struct Dice(u64);

impl Dice {
    fn roll(&mut self, below: u64) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0 % below.max(1)
    }
}

#[test]
fn the_kept_channel_alone_is_applied_in_order_and_a_gap_reads_again() {
    let mut phone = Phone::default();
    assert_eq!(phone.got(false, 1, 0), Step::Apply);
    assert_eq!(phone.got(false, 2, 1), Step::Apply);
    assert_eq!(phone.got(false, 2, 2), Step::Drop);
    assert_eq!(
        phone.got(false, 5, 3),
        Step::Resync,
        "events 3 and 4 never came on the channel that misses none"
    );
    phone.read(5, 4);
    assert_eq!(phone.got(false, 6, 5), Step::Apply);
    assert_eq!(phone.applied, [1, 2, 6]);
}

#[test]
fn the_shown_channels_events_ahead_wait_for_the_kept_channel_and_nothing_is_read_again() {
    let mut phone = Phone::default();
    phone.got(false, 1, 0);
    // The conversation comes on screen while 2 and 3 are still in flight on the kept channel.
    assert_eq!(phone.got(true, 4, 10), Step::Hold);
    assert_eq!(phone.got(true, 5, 11), Step::Hold);
    assert_eq!(phone.applied, [1]);
    assert_eq!(phone.got(false, 2, 20), Step::Apply);
    assert_eq!(phone.applied, [1, 2]);
    assert_eq!(phone.got(false, 3, 21), Step::Apply);
    assert_eq!(phone.applied, [1, 2, 3, 4, 5], "the held ones follow as soon as the gap is filled");
    // From here the shown channel leads and the kept channel's copies are dropped.
    assert_eq!(phone.got(true, 6, 30), Step::Apply);
    assert_eq!(phone.got(false, 4, 400), Step::Drop);
    assert_eq!(phone.got(false, 6, 900), Step::Drop);
    assert_eq!(phone.resyncs, 0);
}

#[test]
fn held_events_the_kept_channel_never_fills_are_a_gap_after_the_limit() {
    let mut phone = Phone::default();
    phone.got(false, 1, 0);
    phone.got(true, 4, 100);
    assert!(!phone.order.overdue(phone.cursor, 100 + HOLD_LIMIT_MS - 1));
    assert!(phone.order.overdue(phone.cursor, 100 + HOLD_LIMIT_MS));
    // A fill that moves the cursor starts the wait for the rest over.
    phone.got(false, 2, 200 + HOLD_LIMIT_MS);
    assert!(!phone.order.overdue(phone.cursor, 300 + HOLD_LIMIT_MS));
    assert!(phone.order.overdue(phone.cursor, 200 + 2 * HOLD_LIMIT_MS));
    // The read that answers it passes what was held: nothing waits, nothing is applied twice.
    phone.read(4, 300 + 2 * HOLD_LIMIT_MS);
    assert!(!phone.order.overdue(phone.cursor, u64::MAX));
    assert_eq!(phone.order.held(), 0);
    assert_eq!(phone.got(true, 5, 400 + 2 * HOLD_LIMIT_MS), Step::Apply);
    assert_eq!(phone.applied, [1, 2, 5]);
}

#[test]
fn a_read_past_some_held_events_applies_the_rest_in_order() {
    let mut phone = Phone::default();
    phone.got(true, 3, 0);
    phone.got(true, 4, 1);
    phone.got(true, 6, 2);
    phone.read(3, 3);
    assert_eq!(phone.applied, [4]);
    assert_eq!(phone.order.held(), 1, "6 still waits for 5");
    assert_eq!(phone.got(false, 5, 4), Step::Apply);
    assert_eq!(phone.applied, [4, 5, 6]);
}

/// The oracle: a conversation streams while the person goes in and out of it at random. The kept
/// channel delivers every event, late by up to two seconds (a list fetch ahead of it); the shown
/// channel exists only while the conversation is on screen, delivers what was sent after it
/// subscribed, fast, and loses what is in flight when it closes. Whatever the switches, the phone
/// applies every event once, in order, and never reads the conversation again.
#[test]
fn random_switches_during_a_stream_lose_double_and_reorder_nothing() {
    for seed in 1..=300_u64 {
        let mut dice = Dice(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        let events = 200 + dice.roll(200);
        let sent_at = |rev: u64| rev * 10;

        // (arrival, tie-break, shown, rev)
        let mut arrivals: Vec<(u64, u64, bool, u64)> = Vec::new();
        let mut last = 0;
        for rev in 1..=events {
            last = last.max(sent_at(rev) + dice.roll(2_000));
            arrivals.push((last, rev, false, rev));
        }
        let mut at = dice.roll(300);
        while at < sent_at(events) {
            let until = at + 20 + dice.roll(1_500);
            let mut last = at;
            for rev in 1..=events {
                if sent_at(rev) < at {
                    continue;
                }
                last = last.max(sent_at(rev) + dice.roll(30));
                if last >= until {
                    break;
                }
                arrivals.push((last, rev, true, rev));
            }
            at = until + dice.roll(1_000);
        }
        arrivals.sort_unstable();

        let mut phone = Phone::default();
        for (now, _, shown, rev) in arrivals {
            assert!(
                !phone.order.overdue(phone.cursor, now),
                "seed {seed}: held events waited past the limit at {now}"
            );
            phone.got(shown, rev, now);
        }
        let all: Vec<u64> = (1..=events).collect();
        assert_eq!(phone.applied, all, "seed {seed}: every event once, in order");
        assert_eq!(phone.resyncs, 0, "seed {seed}: a handover never reads the conversation again");
        assert_eq!(phone.order.held(), 0, "seed {seed}");
    }
}

/// The shown channel is worth having: while the conversation is on screen its events are applied
/// when the shown channel brings them, not when the kept one does.
#[test]
fn once_caught_up_the_shown_channel_leads() {
    let mut phone = Phone::default();
    for rev in 1..=3 {
        phone.got(false, rev, rev);
    }
    for rev in 4..=50 {
        assert_eq!(phone.got(true, rev, 100 + rev), Step::Apply);
    }
    for rev in 4..=50 {
        assert_eq!(phone.got(false, rev, 5_000 + rev), Step::Drop);
    }
    assert_eq!(phone.applied.len(), 50);
}
