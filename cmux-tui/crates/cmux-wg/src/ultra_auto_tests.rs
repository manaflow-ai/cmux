use std::net::IpAddr;
use std::sync::atomic::AtomicBool;

use super::*;

const INDEX: [u8; 4] = [1, 2, 3, 4];

fn meter_of(counters: &[u64]) -> (LossMeter, LossSample) {
    let mut meter = LossMeter::default();
    for counter in counters {
        meter.observe(INDEX, *counter, false);
    }
    let sample = meter.take();
    (meter, sample)
}

#[test]
fn choices_parse_and_the_environment_wins() {
    assert_eq!(UltraChoice::parse("auto"), Some(UltraChoice::AUTO));
    assert_eq!(UltraChoice::parse(" Always "), Some(UltraChoice::ALWAYS));
    assert_eq!(UltraChoice::parse("off"), Some(UltraChoice::Off));
    assert_eq!(
        UltraChoice::parse("fec:8:2"),
        Some(UltraChoice::Always(UltraMode::Fec { group: 8, parity: 2 }))
    );
    assert_eq!(UltraChoice::parse("brutal"), None);
    let auto = UltraChoice::AUTO;
    assert_eq!(UltraChoice::resolve_with(None, auto), auto);
    assert_eq!(UltraChoice::resolve_with(Some(" "), auto), auto);
    assert_eq!(UltraChoice::resolve_with(Some("off"), auto), UltraChoice::Off);
    assert_eq!(UltraChoice::resolve_with(Some("rs"), auto), UltraChoice::ALWAYS);
    assert_eq!(UltraChoice::resolve_with(Some("auto"), UltraChoice::Off), auto);
    assert_eq!(UltraChoice::resolve_with(Some("bogus"), auto), auto);
    assert_eq!(UltraChoice::AUTO.start_mode(), UltraMode::Off, "Auto starts with no repair");
    assert_eq!(UltraChoice::ALWAYS.start_mode(), UltraMode::SETTING);
    assert!(UltraChoice::Off.auto().is_none() && UltraChoice::ALWAYS.auto().is_none());
    static METERED: AtomicBool = AtomicBool::new(false);
    let metered = UltraChoice::Auto { metered: Some(&METERED) };
    assert_eq!(metered, UltraChoice::Auto { metered: Some(&METERED) });
    assert_ne!(metered, UltraChoice::AUTO);
}

#[test]
fn the_meter_sees_no_loss_on_a_clean_link() {
    let (_, sample) = meter_of(&(0..500).collect::<Vec<_>>());
    assert_eq!(sample, LossSample { gaps: 0, late: 0, lost: 0, received: 500 });
}

#[test]
fn a_gap_is_seen_at_the_next_datagram_and_ages_into_a_loss() {
    let (mut meter, sample) = meter_of(&[0, 1, 2, 4]);
    assert_eq!((sample.gaps, sample.lost), (1, 0), "counter 3 skipped");
    for counter in 5..5 + WINDOW {
        meter.observe(INDEX, counter, false);
    }
    assert_eq!(meter.take().lost, 1, "and never arrived while 64 newer did");
}

#[test]
fn a_late_datagram_is_reordering_and_a_rebuilt_one_is_loss() {
    let (mut meter, _) = meter_of(&[0, 1, 3, 5]);
    meter.observe(INDEX, 2, false);
    meter.observe(INDEX, 4, true);
    meter.observe(INDEX, 4, false); // a replay of what was rebuilt: no change
    let sample = meter.take();
    assert_eq!((sample.late, sample.lost), (1, 1));
}

#[test]
fn a_new_session_starts_over_and_the_old_one_is_not_counted() {
    let (mut meter, _) = meter_of(&[0, 1, 2]);
    let next = [9, 9, 9, 9];
    meter.observe(next, 0, false);
    meter.observe(INDEX, 7, false); // a late datagram of the old session
    meter.observe(next, 1, false);
    let sample = meter.take();
    assert_eq!((sample.gaps, sample.lost), (0, 0));
}

fn sample(gaps: u64, late: u64, lost: u64, received: u64) -> LossSample {
    LossSample { gaps, late, lost, received }
}

#[test]
fn auto_stays_off_on_a_clean_link() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    for second in 0..120 {
        let now = start + Duration::from_secs(second);
        assert!(!auto.observe(now, sample(0, 0, 0, 100), 0));
    }
    assert_eq!(auto.wanted(), (UltraMode::Off, false));
}

#[test]
fn auto_turns_on_at_the_first_loss_and_off_once_the_link_is_clean() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    assert!(auto.observe(start, sample(1, 0, 0, 10), 0), "on at the first gap");
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
    assert!(!auto.observe(start, sample(0, 0, 1, 10), 0), "the gap was a loss: stays on");
    let soon = start + HOLD / 2;
    assert!(!auto.observe(soon, sample(0, 0, 0, 10), 0), "held");
    let idle = start + HOLD * 2;
    assert!(!auto.observe(idle, sample(0, 0, 0, 0), 0), "time alone: a quiet lossy link keeps it");
    let clean = idle + Duration::from_millis(1);
    assert!(auto.observe(clean, sample(0, 0, 0, CLEAN_DATAGRAMS), 0), "off when clean");
    assert_eq!(auto.wanted().0, UltraMode::Off);
}

#[test]
fn a_rebuilt_datagram_keeps_auto_on() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    auto.observe(start, sample(1, 0, 0, 1), 0);
    let later = start + HOLD * 2;
    assert!(!auto.observe(later, sample(0, 0, 1, CLEAN_DATAGRAMS * 3), 0));
    assert!(auto.is_on(), "repaired loss is still loss");
}

#[test]
fn reordering_turns_auto_back_off_at_once() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    assert!(auto.observe(start, sample(2, 0, 0, 3), 0));
    assert!(!auto.observe(start, sample(0, 1, 0, 1), 0), "one gap still open");
    assert!(auto.observe(start, sample(0, 1, 0, 1), 0), "both filled late: off");
    assert!(!auto.observe(start, sample(1, 1, 0, 2), 0), "a gap filled in the same pass");
    assert!(!auto.is_on());
}

#[test]
fn a_link_that_reorders_turns_auto_on_once_not_at_every_gap() {
    // Small datagrams that overtake a queue of large ones: a gap, filled a
    // moment later, again and again. Each onset and each end is a hello with
    // a new challenge, and those hellos overtook the queue too.
    let mut auto = UltraChoice::AUTO.auto().unwrap().on_carrier(true);
    let start = Instant::now();
    let mut changes = 0;
    for pass in 0..2000u32 {
        let now = start + Duration::from_millis(u64::from(pass) * 5);
        changes += usize::from(auto.observe(now, sample(2, 0, 0, 1), 0));
        changes += usize::from(auto.observe(now, sample(0, 2, 0, 2), 0));
    }
    assert_eq!(changes, 2, "on at the first gap and off when it filled, once");
    assert!(!auto.is_on());
}

#[test]
fn a_loss_on_a_link_that_reorders_still_turns_auto_on() {
    let mut auto = UltraChoice::AUTO.auto().unwrap().on_carrier(true);
    let start = Instant::now();
    auto.observe(start, sample(1, 0, 0, 1), 0);
    assert!(auto.observe(start, sample(0, 1, 0, 1), 0), "filled late: off, and the link reorders");
    let later = start + Duration::from_secs(1);
    assert!(!auto.observe(later, sample(3, 0, 0, 1), 0), "a gap alone waits here");
    assert!(auto.observe(later, sample(0, 0, 1, 64), 0), "one of them never came: on");
    assert!(auto.is_on());
    let mut resent = UltraChoice::AUTO.auto().unwrap().on_carrier(true);
    resent.observe(start, sample(1, 1, 0, 2), 0);
    assert!(resent.observe(later, sample(0, 0, 0, 1), 1), "a segment sent again: on");
}

#[test]
fn a_gap_turns_auto_on_again_once_the_link_stopped_reordering() {
    let mut auto = UltraChoice::AUTO.auto().unwrap().on_carrier(true);
    let start = Instant::now();
    auto.observe(start, sample(1, 1, 0, 2), 0);
    // Each late fill starts the wait over.
    let still = start + REORDER_HOLD - Duration::from_secs(1);
    assert!(!auto.observe(still, sample(1, 1, 0, 2), 0));
    let held = still + REORDER_HOLD - Duration::from_secs(1);
    assert!(!auto.observe(held, sample(1, 0, 0, 1), 0), "within the hold of the last late fill");
    let past = held + REORDER_HOLD;
    assert!(auto.observe(past, sample(1, 0, 0, 1), 0), "in order since: a gap is read as before");
    assert!(auto.is_on());
}

#[test]
fn a_jump_past_the_window_is_reordering_once_its_counters_arrive() {
    // One small datagram overtakes 200 queued ones. The window follows the
    // nearest 64 of them; before, all 200 counted as gaps and at most 64
    // could ever be filled, so Auto stayed on.
    let mut meter = LossMeter::on_carrier(true);
    let mut auto = UltraChoice::AUTO.auto().unwrap().on_carrier(true);
    let start = Instant::now();
    meter.observe(INDEX, 0, false);
    auto.observe(start, meter.take(), 0);
    meter.observe(INDEX, 201, false);
    let jump = meter.take();
    assert_eq!(jump.gaps, WINDOW);
    assert!(auto.observe(start, jump, 0), "on at the gap");
    for counter in 1..=200 {
        meter.observe(INDEX, counter, false);
    }
    let filled = meter.take();
    assert_eq!((filled.late, filled.lost), (WINDOW, 0));
    assert!(auto.observe(start, filled, 0), "every followed counter came late: off");
    assert!(!auto.is_on());
}

/// A carrier that does not say its routes reorder (every one but the iPhone
/// link's) is read as before the hold existed: each gap is a loss, so the
/// same gaps and late fills turn repair on and off at every pass.
#[test]
fn a_carrier_that_did_not_ask_has_every_gap_read_as_a_loss() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    let mut changes = 0;
    for pass in 0..100u32 {
        let now = start + Duration::from_millis(u64::from(pass) * 5);
        changes += usize::from(auto.observe(now, sample(2, 0, 0, 1), 0));
        changes += usize::from(auto.observe(now, sample(0, 2, 0, 2), 0));
    }
    assert_eq!(changes, 200, "on at each gap and off at each late fill");
    // And asked for, with the same input: once.
    let mut held = UltraChoice::AUTO.auto().unwrap().on_carrier(true);
    let mut changes = 0;
    for pass in 0..100u32 {
        let now = start + Duration::from_millis(u64::from(pass) * 5);
        changes += usize::from(held.observe(now, sample(2, 0, 0, 1), 0));
        changes += usize::from(held.observe(now, sample(0, 2, 0, 2), 0));
    }
    assert_eq!(changes, 2);
}

/// The same for the meter: a jump past its window counts every counter it
/// skipped unless the carrier says its routes reorder.
#[test]
fn a_carrier_that_did_not_ask_has_a_jump_counted_in_full() {
    for (reorders, counted) in [(false, 200), (true, WINDOW)] {
        let mut meter = LossMeter::on_carrier(reorders);
        meter.observe(INDEX, 0, false);
        meter.take();
        meter.observe(INDEX, 201, false);
        assert_eq!(meter.take().gaps, counted, "reorders: {reorders}");
    }
    let mut meter = LossMeter::default();
    meter.observe(INDEX, 0, false);
    meter.observe(INDEX, 201, false);
    assert_eq!(meter.take().gaps, 200, "the default meter is the one that did not ask");
}

#[test]
fn a_segment_sent_again_turns_auto_on() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    assert!(auto.observe(start, sample(0, 0, 0, 5), 1));
    assert!(!auto.observe(start, sample(0, 0, 0, 5), 0), "a resend is not reordering");
    assert!(auto.is_on());
}

#[test]
fn a_metered_network_is_told_without_loss() {
    static CELLULAR: AtomicBool = AtomicBool::new(true);
    let mut auto = UltraChoice::Auto { metered: Some(&CELLULAR) }.auto().unwrap();
    let start = Instant::now();
    assert!(auto.observe(start, sample(0, 0, 0, 1), 0), "the first pass says metered");
    assert_eq!(auto.wanted(), (UltraMode::Off, true));
    assert!(!auto.observe(start, sample(0, 0, 0, 1), 0));
    CELLULAR.store(false, Ordering::Relaxed);
    assert!(auto.observe(start, sample(0, 0, 0, 1), 0), "a move to Wi-Fi is told");
    assert_eq!(auto.wanted(), (UltraMode::Off, false));
}

#[test]
fn the_first_missing_counter_turns_auto_on_at_the_next_datagram() {
    // The ramp: the datagram after a lost one shows the gap, and that same
    // pass turns repair on, well inside one round trip of the loss.
    let mut meter = LossMeter::default();
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    for counter in 0..10 {
        meter.observe(INDEX, counter, false);
    }
    assert!(!auto.observe(start, meter.take(), 0), "clean so far");
    // Counter 10 is lost; 11 arrives one datagram interval later.
    meter.observe(INDEX, 11, false);
    let next = start + Duration::from_millis(1);
    assert!(auto.observe(next, meter.take(), 0), "on at the next datagram");
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
    // Counter 10 never comes: still on, a confirmed loss once it ages out.
    for counter in 12..12 + WINDOW + 1 {
        meter.observe(INDEX, counter, false);
    }
    assert!(!auto.observe(next, meter.take(), 0));
    assert!(auto.is_on());
}

#[test]
fn counters_sent_off_the_data_path_are_not_loss() {
    // Probes took 3 and 4 and went out on a dead path; the note naming them
    // arrives (as 5) before the meter sees the gap.
    let (mut meter, _) = meter_of(&[0, 1, 2]);
    meter.off_path(INDEX, &[3, 4]);
    for counter in 5..5 + WINDOW + 2 {
        meter.observe(INDEX, counter, false);
    }
    assert_eq!(
        meter.take(),
        LossSample { gaps: 0, late: 0, lost: 0, received: WINDOW + 2 },
        "no gap, and nothing ages into a loss"
    );
    // A real loss beside an off-path counter still counts.
    let newest = 5 + WINDOW + 1;
    meter.off_path(INDEX, &[newest + 1]);
    meter.observe(INDEX, newest + 3, false);
    assert_eq!(meter.take().gaps, 1, "one of the two skipped counters was off the data path");
}

#[test]
fn a_note_behind_its_gap_reads_as_reordering() {
    // The data path overtook the note: the gap was counted, and the note
    // explains it the way a late datagram does, so Auto turns off at once.
    let (mut meter, sample) = meter_of(&[0, 1, 3]);
    assert_eq!(sample.gaps, 1);
    meter.off_path(INDEX, &[2]);
    let note = meter.take();
    assert_eq!((note.late, note.lost), (1, 0));
    for counter in 4..4 + WINDOW {
        meter.observe(INDEX, counter, false);
    }
    assert_eq!(meter.take().lost, 0, "the explained gap never ages into a loss");
    let mut auto = UltraChoice::AUTO.auto().expect("auto");
    let now = Instant::now();
    assert!(auto.observe(now, sample, 0), "the gap turned Auto on");
    assert!(auto.observe(now, note, 0), "and the note turned it off again");
    assert!(!auto.is_on());
}

#[test]
fn a_note_for_another_session_is_kept_for_it() {
    let (mut meter, _) = meter_of(&[0, 1, 2]);
    let next = [9, 9, 9, 9];
    meter.off_path(next, &[1]);
    meter.observe(next, 0, false);
    meter.observe(next, 2, false);
    assert_eq!(meter.take().gaps, 0, "the new session's probe counter is skipped too");
}

#[test]
fn off_path_notes_round_trip_and_are_neither_probes_nor_hellos() {
    let local: IpAddr = "10.0.0.1".parse().unwrap();
    let remote: IpAddr = "10.0.0.2".parse().unwrap();
    let counters: Vec<u64> = (1..=20).map(|n| n * 1_000_003).collect();
    let packets = off_path_packets(local, remote, &counters);
    assert_eq!(packets.len(), 2, "sixteen counters a note");
    let decoded: Vec<u64> =
        packets.iter().flat_map(|packet| decode_off_path(packet).expect("a note")).collect();
    assert_eq!(decoded, counters);
    assert!(off_path_packets(local, remote, &[]).is_empty());
    for packet in &packets {
        assert!(crate::probing::decode(packet).is_none());
        assert!(crate::ultra_hello::decode(packet).is_none());
    }
    let negotiation = crate::ultra_hello::Negotiation::new(UltraMode::SETTING);
    let hello = negotiation.due(Instant::now()).expect("a first hello is due");
    let hello = crate::ultra_hello::packet(local, remote, hello);
    assert!(decode_off_path(&hello).is_none());
}

#[test]
fn a_periodic_burst_turns_auto_on_before_it_comes() {
    use crate::ultra_period::LEAD;
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    let period = Duration::from_secs(45);
    for burst in 0..3u32 {
        let onset = start + period * burst;
        auto.observe(onset, sample(1, 0, 1, 10), 0);
        assert!(auto.is_on(), "on at burst {burst}");
        let clean = onset + HOLD + Duration::from_secs(1);
        auto.observe(clean, sample(0, 0, 0, CLEAN_DATAGRAMS), 0);
        assert!(!auto.is_on(), "off between bursts ({burst})");
    }
    assert_eq!(auto.loss_period(), Some(period));
    let before = start + period * 3 - LEAD / 2;
    assert!(auto.observe(before, sample(0, 0, 0, 10), 0), "on ahead of the fourth burst");
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
    let after = start + period * 3 + Duration::from_secs(5);
    assert!(auto.observe(after, sample(0, 0, 0, 10), 0), "off again past the window");
    assert!(!auto.is_on());
}

#[test]
fn reordering_teaches_no_period() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    for burst in 0..4u32 {
        let at = start + Duration::from_secs(20) * burst;
        auto.observe(at, sample(1, 0, 0, 2), 0);
        auto.observe(at, sample(0, 1, 0, 1), 0);
        assert!(!auto.is_on(), "filled late: off ({burst})");
    }
    assert_eq!(auto.loss_period(), None);
}

/// One segment sent again turned Auto on, and the acknowledgement that followed showed the
/// peer had the first copy (the start of an upload on a slow path, 2026-12-13). Auto held
/// repair on for its whole hold: 30 s at a quarter more bytes for a loss that never was.
#[test]
fn a_resend_that_was_not_loss_turns_auto_off_at_once() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    assert!(auto.observe(start, sample(0, 0, 0, 10), 1), "on at the resend: keys are covered");
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
    let soon = start + Duration::from_millis(40);
    assert!(auto.spurious(soon, 1), "off as soon as the resend is known not to be loss");
    assert_eq!(auto.wanted().0, UltraMode::Off);
    // And it is not held off: the next loss turns it on again.
    assert!(auto.observe(soon + Duration::from_secs(1), sample(0, 0, 1, 10), 0));
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
}

#[test]
fn a_loss_beside_a_resend_that_was_not_one_keeps_auto_on() {
    let start = Instant::now();
    // A datagram lost in the same pass.
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    assert!(auto.observe(start, sample(0, 0, 1, 10), 1));
    assert!(!auto.spurious(start + Duration::from_millis(40), 1));
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
    // A second resend that nothing took back.
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    assert!(auto.observe(start, sample(0, 0, 0, 10), 2));
    assert!(!auto.spurious(start + Duration::from_millis(40), 1));
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
    // A gap after the resend, before it was taken back.
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    assert!(auto.observe(start, sample(0, 0, 0, 10), 1));
    assert!(!auto.observe(start + Duration::from_millis(10), sample(1, 0, 0, 10), 0));
    assert!(!auto.spurious(start + Duration::from_millis(40), 1));
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
}

/// Pair, 1.5 Mbit/s and 150 ms (2026-12-15): repair turned on before an upload stayed on for
/// its whole 80 s with nothing lost. The link counted as clean only by what arrived, and a slow
/// one-way upload hears a dozen ACKs a second: 1000 of them take longer than the upload, which
/// the repair itself kept slow. What leaves and is not sent again is as clean as what arrives.
#[test]
fn a_slow_one_way_upload_with_nothing_lost_turns_auto_off_after_the_hold() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    assert!(auto.observe(start, sample(0, 0, 0, 0), 1), "on at a resend");
    let mut off_at = None;
    for second in 1..=60 {
        let now = start + Duration::from_secs(second);
        // 30 KB/s: 25 datagrams out and 12 ACKs back each second.
        auto.sent(25);
        if auto.observe(now, sample(0, 0, 0, 12), 0) {
            off_at.get_or_insert(second);
        }
    }
    assert_eq!(auto.wanted().0, UltraMode::Off, "still on after 60 clean seconds");
    assert!(off_at.is_some_and(|second| (30..=35).contains(&second)), "turned off at {off_at:?}");
}

/// What leaves counts only with time: a burst of sends right after a loss does not end the
/// hold, and a link that sends nothing and hears nothing keeps its repair.
#[test]
fn sending_alone_does_not_end_the_hold_early_and_a_silent_link_keeps_its_repair() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    assert!(auto.observe(start, sample(1, 0, 1, 10), 0), "on at a loss");
    auto.sent(50_000);
    assert!(!auto.observe(start + HOLD / 2, sample(0, 0, 0, 10), 0), "held");
    assert_eq!(auto.wanted().0, UltraMode::SETTING, "keys typed now are still covered");
    let mut quiet = UltraChoice::AUTO.auto().unwrap();
    assert!(quiet.observe(start, sample(1, 0, 1, 10), 0));
    assert!(!quiet.observe(start + HOLD * 4, sample(0, 0, 0, 0), 0));
    assert_eq!(quiet.wanted().0, UltraMode::SETTING);
}

/// A resend the acknowledgement disproves was not a loss: it does not start the hold again.
/// Repair that a real loss turned on 25 s ago still ends 30 s after that loss, not 30 s after
/// a resend that was taken back. On a path whose delay grows (a queue filling under the
/// repair's own bytes) such resends kept coming and the hold never ended.
#[test]
fn a_resend_taken_back_does_not_start_the_hold_again() {
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    let start = Instant::now();
    assert!(auto.observe(start, sample(1, 0, 1, 10), 0), "on at a loss");
    for second in 1..=24 {
        auto.observe(start + Duration::from_secs(second), sample(0, 0, 0, 100), 0);
    }
    let late = start + Duration::from_secs(25);
    assert!(!auto.observe(late, sample(0, 0, 0, 100), 1), "a resend: stays on");
    assert!(
        !auto.spurious(late + Duration::from_millis(300), 1),
        "taken back: the loss still holds"
    );
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
    let after = start + HOLD + Duration::from_secs(1);
    assert!(auto.observe(after, sample(0, 0, 0, 100), 0), "off 30 s after the real loss");
    // A resend not taken back is a loss: the hold starts again.
    let mut auto = UltraChoice::AUTO.auto().unwrap();
    assert!(auto.observe(start, sample(1, 0, 1, 10), 0));
    for second in 1..=24 {
        auto.observe(start + Duration::from_secs(second), sample(0, 0, 0, 100), 0);
    }
    assert!(!auto.observe(late, sample(0, 0, 0, 100), 1));
    assert!(!auto.observe(after, sample(0, 0, 0, 100), 0), "held from the resend");
    assert_eq!(auto.wanted().0, UltraMode::SETTING);
}
