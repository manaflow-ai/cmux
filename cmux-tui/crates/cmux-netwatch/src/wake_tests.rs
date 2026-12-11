//! A wake from sleep is a change at once, whatever the addresses are: the watch thread reads the
//! time asleep (a clock that counts sleep less one that does not) each time it wakes, a kernel
//! message, a timeout or the Linux wake clock. macOS has no kernel wake event, so before this a
//! parked link there waited out its backoff after a wake. Each test scripts the thread's wakes
//! and the time asleep after each; no real socket, clock or root is needed.
use super::*;
use std::cell::Cell;
use std::collections::VecDeque;
use std::rc::Rc;

/// The thread's wakes in order, each with the time asleep read after it.
struct Script {
    start: Duration,
    steps: VecDeque<(Read, Duration)>,
    now: Option<Duration>,
    /// How many wakes the loop has read so far.
    reads: Rc<Cell<usize>>,
}

impl Source for Script {
    fn read(&mut self, _: &mut [u8], _: Option<Duration>) -> Read {
        let Some((read, asleep)) = self.steps.pop_front() else { return Read::Ended };
        self.reads.set(self.reads.get() + 1);
        self.now = Some(asleep);
        read
    }

    fn asleep(&mut self) -> Option<Duration> {
        Some(*self.now.get_or_insert(self.start))
    }
}

/// Runs the watch loop over `steps` with addresses that never change; returns the wake (1 is the
/// first) at which each change was reported.
fn changes(start: Duration, steps: Vec<(Read, Duration)>) -> Vec<usize> {
    let reads = Rc::new(Cell::new(0));
    let script = Script { start, steps: steps.into(), now: None, reads: reads.clone() };
    let wifi = Usable::from([("en0".to_owned(), IpAddr::from([192, 168, 1, 20]))]);
    let mut at = Vec::new();
    run(script, || Some(wifi.clone()), || at.push(reads.get()), || {});
    at
}

const MINUTE: Duration = Duration::from_secs(60);

/// A sleep between two wakes is one change, reported at the first wake after it, whatever woke
/// the thread: a kernel message (macOS: Wi-Fi's link comes up), or a settle or hold timeout.
/// The addresses are the same before and after, which alone would be no change.
#[test]
fn a_sleep_seen_on_the_next_thread_wake_is_one_change_whatever_the_addresses() {
    let start = Duration::from_secs(3);
    let slept = start + 40 * MINUTE;
    let message = changes(
        start,
        vec![(Read::Message(0), start), (Read::Message(0), slept), (Read::Message(0), slept)],
    );
    assert_eq!(message, vec![2], "the kernel message after the sleep");
    let timeout = changes(start, vec![(Read::Quiet, start), (Read::Quiet, slept)]);
    assert_eq!(timeout, vec![2], "the timeout after the sleep");
    let twice = changes(start, vec![(Read::Quiet, slept), (Read::Quiet, slept + 9 * MINUTE)]);
    assert_eq!(twice, vec![1, 2], "two sleeps are two changes");
}

/// Wakes with no sleep between them are no change: messages, timeouts, and a burst that leaves
/// the addresses as they were.
#[test]
fn no_sleep_is_no_change() {
    let start = 5 * MINUTE;
    let steps = vec![
        (Read::Message(0), start),
        (Read::Quiet, start),
        (Read::Message(0), start),
        (Read::Quiet, start),
    ];
    assert_eq!(changes(start, steps), Vec::<usize>::new());
}

/// A gap below [`sleep::SLEPT`] is no change, and small gaps do not add up to one.
#[test]
fn a_gap_below_the_threshold_is_no_change() {
    let start = Duration::from_secs(1);
    let short = sleep::SLEPT / 2;
    let steps = vec![
        (Read::Quiet, start + short),
        (Read::Message(0), start + short * 2),
        (Read::Quiet, start + short * 3),
    ];
    assert_eq!(changes(start, steps), Vec::<usize>::new());
    let just = changes(start, vec![(Read::Quiet, start + sleep::SLEPT)]);
    assert_eq!(just, Vec::<usize>::new(), "exactly the threshold is no sleep");
    let over = changes(start, vec![(Read::Quiet, start + sleep::SLEPT * 2)]);
    assert_eq!(over, vec![1], "past the threshold is a sleep");
}

/// The Linux wake clock and the clocks' gap see the same wake: one change, not two. The next
/// message after it (Wi-Fi back) does not report the sleep again. The wake clock alone (a set
/// clock, no sleep) is still a change, as before.
#[test]
fn the_linux_wake_clock_and_the_gap_count_once() {
    let start = Duration::from_secs(2);
    let slept = start + 3 * 60 * MINUTE;
    let both = changes(start, vec![(Read::Wake, slept), (Read::Message(0), slept)]);
    assert_eq!(both, vec![1], "one wake seen both ways");
    let clock_set = changes(start, vec![(Read::Quiet, start), (Read::Wake, start)]);
    assert_eq!(clock_set, vec![2], "a set clock with no sleep");
}

/// The live clocks read on this machine, and the time asleep only grows (or stays) between two
/// reads (give or take the moment between reading its two clocks).
#[test]
fn the_live_time_asleep_reads_and_never_shrinks() {
    let first = sleep::asleep().expect("the sleep clocks read");
    let second = sleep::asleep().expect("the sleep clocks read");
    assert!(second + Duration::from_millis(100) >= first, "{first:?} then {second:?}");
}
