//! A page that stops beating, one whose input is never handled, and the
//! host's repair results.

use super::*;
use crate::RepairAction::{ReloadPage, RestartRenderer};
use crate::State;

const ID: &str = "page:42";

#[test]
fn silent_page_climbs_the_ladder_then_fails_and_the_click_restarts_it() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    assert_eq!(h.next_tick_ms(), Some(5_000));

    // Slow at 5 s silent, no action.
    assert!(h.tick(5_000).is_empty());
    let slow = part(&h, ID).expect("listed");
    assert_eq!(
        (slow.state, slow.action, slow.can_repair),
        (State::Slow, RepairAction::None, false)
    );
    assert_eq!(h.next_tick_ms(), Some(10_000));

    // Stuck at 10 s: its probe goes unanswered, but its process lives: held as busy until 60 s with no
    // progress, then reloaded, then the renderer once each reload has had its 30 s to boot.
    assert!(tick_hung(&mut h, 10_000).is_empty());
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Slow));
    assert_eq!(h.next_tick_ms(), Some(60_000));
    assert_eq!(tick_hung(&mut h, 60_000).len(), 1);
    let repairing = part(&h, ID).expect("listed");
    assert_eq!(repairing.state, State::Repairing);
    assert_eq!(
        repairing.detail,
        "Not answering for 60 s. Reloading it (attempt 1 of 3); your draft is kept."
    );
    assert_eq!((repairing.attempt, repairing.max_attempts), (1, 3));
    assert_eq!(repairing.next_at_ms, Some(90_000));
    assert!(repairing.can_repair);
    assert_eq!(repairing.label, "Agent chat");
    assert_eq!(repairing.since_ms, 60_000);
    assert_eq!(
        run(&mut h, 179_999),
        vec![(90_000, RestartRenderer, 2), (120_000, RestartRenderer, 3)]
    );

    // The 60 s after the third attempt pass: the cap is spent, `failed`.
    assert_eq!(h.next_tick_ms(), Some(180_000));
    assert!(h.tick(180_000).is_empty());
    let failed = part(&h, ID).expect("listed");
    assert_eq!((failed.state, failed.can_repair), (State::Failed, true));
    assert_eq!(failed.action, RestartRenderer);
    assert!(failed.detail.contains("Tried 3 repairs"), "{}", failed.detail);
    assert_eq!(h.snapshot().worst, State::Failed);
    // One deadline: when the first attempt (60 s) leaves the cap's 10 min window, it tries again by itself.
    assert_eq!(h.next_tick_ms(), Some(660_000), "a failed part tries again once the cap allows");
    assert_eq!(
        receipts(&h, ID),
        vec![
            (ReloadPage, Outcome::Started),
            (RestartRenderer, Outcome::Started),
            (RestartRenderer, Outcome::Started),
            (RestartRenderer, Outcome::GaveUp),
        ]
    );

    // The click clears the cap and starts at step 1.
    let actions = h.repair_now(ID, 190_000);
    assert_eq!(actions.len(), 1);
    assert_eq!((actions[0].action, actions[0].attempt), (ReloadPage, 1));
    assert_eq!(actions[0].id, ID);
    assert_eq!(h.next_tick_ms(), Some(220_000));

    // The beat comes back: healthy, off the snapshot, a recovery receipt.
    h.beat(ID, 191_000);
    assert_eq!(part(&h, ID), None);
    assert_eq!(h.snapshot().worst, State::Healthy);
    assert_eq!(receipts(&h, ID).last(), Some(&(ReloadPage, Outcome::Ok)));
    assert_eq!(h.next_tick_ms(), Some(196_000));

    // Hidden: never timed.
    h.visibility(ID, false, 191_500);
    assert_eq!(h.next_tick_ms(), None);
    // Shown: armed from the show.
    h.visibility(ID, true, 250_000);
    assert_eq!(h.next_tick_ms(), Some(255_000));
}

#[test]
fn repair_now_on_a_healthy_page_does_nothing() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    assert!(h.repair_now(ID, 1_000).is_empty());
}

#[test]
fn a_failed_result_advances_the_ladder_at_once_and_ok_alone_never_heals() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    assert_eq!(run(&mut h, 60_000), vec![(60_000, ReloadPage, 1)]);

    // ok: still repairing until the page beats (tokens 1 and 2 were the episode's probes).
    h.repair_result(ID, ReloadPage, Some(3), true, 60_400);
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Repairing));
    assert_eq!(h.next_tick_ms(), Some(90_000));

    // A stale result (not the step that is out) is ignored.
    h.repair_result(ID, RestartRenderer, None, false, 60_450);
    assert_eq!(h.next_tick_ms(), Some(90_000));

    // ok: false makes the next step due now.
    h.repair_result(ID, ReloadPage, None, false, 60_500);
    assert_eq!(h.next_tick_ms(), Some(60_500));
    assert_eq!(run(&mut h, 60_500), vec![(60_500, RestartRenderer, 2)]);
    assert_eq!(
        receipts(&h, ID),
        vec![
            (ReloadPage, Outcome::Started),
            (ReloadPage, Outcome::Ok),
            (ReloadPage, Outcome::Failed),
            (RestartRenderer, Outcome::Started),
        ]
    );

    h.beat(ID, 61_000);
    assert_eq!(part(&h, ID), None);
}

/// David Beyer, 2026-11-20 call: "Agent chat needs a repair" asked for a click that does what the app can do
/// itself. The cap is 3 repairs in 10 min, not 3 for good: once its oldest attempt leaves the window, a part that
/// is still stuck tries again by itself from step 1, and the page's load drops the alert. No click.
#[test]
fn a_failed_part_tries_again_by_itself_once_the_cap_window_allows() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    assert_eq!(
        run(&mut h, 179_999),
        vec![(60_000, ReloadPage, 1), (90_000, RestartRenderer, 2), (120_000, RestartRenderer, 3)]
    );
    assert!(h.tick(180_000).is_empty());
    let failed = part(&h, ID).expect("listed");
    assert_eq!(failed.state, State::Failed);
    assert!(failed.detail.contains("tries again by itself"), "{}", failed.detail);
    assert_eq!(
        h.next_tick_ms(),
        Some(660_000),
        "one deadline: the first attempt leaves the window"
    );

    // Input and ticks before then repair nothing: still failed until the window frees an attempt.
    h.input(ID, 1, 0, 350_000);
    assert!(run(&mut h, 659_999).is_empty());
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Failed));
    assert_eq!(h.next_tick_ms(), Some(660_000));

    // The window lets one go: step 1 again, by itself.
    assert_eq!(run(&mut h, 660_000), vec![(660_000, ReloadPage, 1)]);
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Repairing));
    assert_eq!(receipts(&h, ID).last(), Some(&(ReloadPage, Outcome::Started)));

    // The reloaded page loads: healthy, the alert drops.
    h.event(ID, "loaded", 661_000, None);
    assert_eq!(part(&h, ID), None);
    assert_eq!(h.snapshot().worst, State::Healthy);
}

#[test]
fn unhandled_input_is_slow_at_3_s_and_stuck_at_10_s_and_reloaded_a_minute_on_even_while_beating() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.input(ID, 1, 0, 1_000);
    let mut actions = Vec::new();
    let mut slow_at = None;
    for t in (0..=62_000).step_by(500) {
        if t % 2_000 == 0 {
            h.beat(ID, t);
        }
        actions.extend(run(&mut h, t));
        if slow_at.is_none() && part(&h, ID).is_some_and(|p| p.state == State::Slow) {
            slow_at = Some(t);
        }
    }
    assert_eq!(slow_at, Some(4_000));
    // Its beats are no progress on the person's input: reloaded 60 s after the input it never handled.
    assert_eq!(actions, vec![(61_000, ReloadPage, 1)]);
    let stuck = part(&h, ID).expect("listed");
    assert!(
        stuck.detail.starts_with("Has not handled your clicks or typing for 61 s."),
        "{}",
        stuck.detail
    );

    // The reloaded page loads: its old input died with it.
    h.event(ID, "loaded", 62_100, None);
    assert_eq!(part(&h, ID), None);
}

#[test]
fn a_crashed_page_is_repaired_on_the_next_tick() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.event(ID, "crashed", 1_000, None);
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Stuck));
    assert_eq!(h.next_tick_ms(), Some(1_000), "due at once");
    assert_eq!(run(&mut h, 1_000), vec![(1_000, ReloadPage, 1)]);
    assert_eq!(
        part(&h, ID).map(|p| p.detail),
        Some("Stopped unexpectedly. Reloading it (attempt 1 of 3); your draft is kept.".into())
    );
}

#[test]
fn the_cap_counts_every_episode_in_ten_minutes() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    // Three episodes, each healed by a beat after its first attempt (60 s on: held as busy until then).
    let mut t = 0;
    for _ in 0..3 {
        let acts = run(&mut h, t + 60_000);
        assert_eq!(acts, vec![(t + 60_000, ReloadPage, 1)]);
        h.beat(ID, t + 60_500);
        t += 60_500;
    }
    // The fourth hang inside the window is held as busy, then exhausts the cap when it would reload.
    assert!(run(&mut h, t + 59_999).is_empty());
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Slow));
    assert_eq!(h.next_tick_ms(), Some(t + 60_000));
    assert!(run(&mut h, t + 60_000).is_empty());
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Failed));
}

#[test]
fn a_late_result_for_an_earlier_episode_never_lands_on_a_newer_attempt() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    assert_eq!(run(&mut h, 60_000), vec![(60_000, ReloadPage, 1)]);
    // The page beats again: the episode ends with its reload still out.
    h.beat(ID, 60_100);
    assert_eq!(part(&h, ID), None);
    // A new episode sends the same action at attempt 1 again, token 6 (each probe took one).
    assert_eq!(run(&mut h, 120_100), vec![(120_100, ReloadPage, 1)]);
    // The first episode's result arrives late: ignored.
    h.repair_result(ID, ReloadPage, Some(3), false, 120_200);
    assert_eq!(h.next_tick_ms(), Some(150_100));
    // The current one's lands.
    h.repair_result(ID, ReloadPage, Some(6), false, 120_300);
    assert_eq!(h.next_tick_ms(), Some(120_300));
}

#[test]
fn a_click_while_a_repair_is_out_gets_a_new_token() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    assert_eq!(run(&mut h, 60_000), vec![(60_000, ReloadPage, 1)]);
    // The click restarts the ladder while the first reload (token 3; the probes took 1 and 2) is out.
    let actions = h.repair_now(ID, 60_500);
    assert_eq!(actions.len(), 1);
    assert_eq!((actions[0].action, actions[0].attempt, actions[0].token), (ReloadPage, 1, 4));
    let due = h.next_tick_ms();
    // The first reload's result arrives: it is not the click's, so the ladder stays put.
    h.repair_result(ID, ReloadPage, Some(3), false, 60_600);
    assert_eq!(h.next_tick_ms(), due);
    // The click's own result lands.
    h.repair_result(ID, ReloadPage, Some(4), false, 60_700);
    assert_eq!(h.next_tick_ms(), Some(60_700));
}

/// Leo, 2026-11-11: "i tried uploading this video to my nightly app and it just made the screen
/// blank". The busy agent chat went silent, was reloaded, and its renderer was killed 2 s later
/// while the reload was still loading, then again 10 s after that: the pane stayed blank. A page a
/// repair reloaded gets PAGE_BOOT_MS to load and beat before the next step, and its load ends the
/// episode however long it took within that time.
#[test]
fn a_reloading_page_is_never_restarted_while_it_boots() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    assert_eq!(run(&mut h, 60_000), vec![(60_000, ReloadPage, 1)]);

    // The reload is still loading 2 s and 10 s later: no renderer restart.
    assert!(run(&mut h, 89_999).is_empty(), "nothing while the reload boots");
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Repairing));

    // It loads 25 s in (a heavy chat on a loaded Mac) and beats: recovered, one repair spent.
    h.event(ID, "loaded", 85_000, None);
    h.beat(ID, 86_000);
    assert_eq!(part(&h, ID), None);
    assert_eq!(receipts(&h, ID), vec![(ReloadPage, Outcome::Started), (ReloadPage, Outcome::Ok)]);
    assert!(run(&mut h, 89_999).is_empty());
}

#[test]
fn a_reload_that_never_boots_restarts_the_renderer_after_the_boot_wait() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    assert_eq!(run(&mut h, 60_000), vec![(60_000, ReloadPage, 1)]);
    assert_eq!(run(&mut h, 90_000), vec![(90_000, RestartRenderer, 2)]);
    // The restarted renderer gets its boot wait too.
    assert_eq!(h.next_tick_ms(), Some(120_000));
    h.beat(ID, 100_000);
    assert_eq!(part(&h, ID), None);
    assert!(run(&mut h, 104_999).is_empty());
}

#[test]
fn a_resting_page_arms_no_timer_until_it_is_sent_input_or_beats_again() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    h.rest(ID, 10_000);
    // At rest the page beats no more: no deadline, so the host's one timer is off and an idle app
    // wakes for no page, however long it rests.
    assert_eq!(h.next_tick_ms(), None, "a resting page is not timed");
    assert!(run(&mut h, 3_600_000).is_empty());
    assert_eq!(part(&h, ID), None);

    // A click it never handles is still timed from the click: slow at 3 s, stuck at 10 s, held as busy
    // after its unanswered probe, and reloaded 60 s after the click.
    h.input(ID, 1, 0, 3_600_000);
    assert_eq!(h.next_tick_ms(), Some(3_603_000));
    assert_eq!(run(&mut h, 3_660_000), vec![(3_660_000, ReloadPage, 1)]);

    // The reloaded page beats again: it is timed for silence again until its next rest.
    h.event(ID, "loaded", 3_660_100, None);
    h.beat(ID, 3_660_200);
    assert_eq!(h.next_tick_ms(), Some(3_665_200));
    h.rest(ID, 3_670_000);
    assert_eq!(h.next_tick_ms(), None);
}

#[test]
fn a_resting_page_that_is_shown_again_is_timed_from_the_show() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.rest(ID, 1_000);
    h.visibility(ID, false, 2_000);
    h.visibility(ID, true, 3_000);
    // The show makes the page beat at once (pageHealth.ts); one that never does is silent from it.
    assert_eq!(h.next_tick_ms(), Some(8_000));
    assert_eq!(run(&mut h, 63_000), vec![(63_000, ReloadPage, 1)]);
}

/// Leo's NIGHTLY, 2026-11-29 06:29:19Z: a visible chat Chromium throttled (1 s frames while its window's
/// occlusion flapped) beat late, read as ignoring his typing for 10 s, and was reloaded under him. The
/// model asks first; the page answers its probe, the answer is its beat, and nothing reloads.
#[test]
fn a_throttled_page_that_answers_its_probe_is_not_reloaded() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    h.input(ID, 1, 0, 1_000);
    // Throttled: no beat for 10 s. Stuck at 11 s: the probe goes out, not a reload.
    assert!(h.tick(5_000).is_empty());
    let probe = h.tick(11_000);
    assert_eq!(
        probe.iter().map(|a| (a.action, a.attempt)).collect::<Vec<_>>(),
        vec![(RepairAction::ProbePage, 0)]
    );
    let asking = part(&h, ID).expect("listed");
    assert_eq!(asking.state, State::Repairing);
    assert!(asking.detail.ends_with("Checking whether it still answers."), "{}", asking.detail);
    assert_eq!(h.next_tick_ms(), Some(11_000 + crate::policy::PAGE_PROBE_MS));

    // The host only reports that the page answered; the model counts it as the page's beat and
    // its input as handled.
    h.repair_result(ID, RepairAction::ProbePage, Some(probe[0].token), true, 11_800);
    assert_eq!(part(&h, ID), None, "healthy: nothing to show");
    let mut later = Vec::new();
    for t in (12_000..=120_000).step_by(2_000) {
        h.beat(ID, t);
        later.extend(run(&mut h, t));
    }
    assert!(later.is_empty(), "no reload after an answered probe: {later:?}");
    assert!(receipts(&h, ID).is_empty(), "a probe is a question, not a repair");
}

#[test]
fn a_probe_with_no_answer_holds_a_live_page_until_a_minute_without_progress() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    assert!(h.tick(5_000).is_empty());
    let probe = h.tick(10_000);
    assert_eq!(probe.len(), 1);
    assert_eq!(probe[0].action, RepairAction::ProbePage);
    assert_eq!(
        part(&h, ID).map(|p| p.detail),
        Some("Not answering for 10 s. Checking whether it still answers.".into())
    );
    assert!(h.tick(11_999).is_empty(), "the probe has its 2 s");
    // No answer, but the page's process lives: busy, held until 60 s without progress.
    assert!(h.tick(12_000).is_empty());
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Slow));
    assert_eq!(h.next_tick_ms(), Some(60_000));
    // The hold ends: one last probe, and only its going unanswered reloads.
    let last = h.tick(60_000);
    assert_eq!(
        last.iter().map(|a| (a.action, a.attempt)).collect::<Vec<_>>(),
        vec![(RepairAction::ProbePage, 0)]
    );
    assert!(h.tick(61_999).is_empty(), "the last probe has its 2 s too");
    let reload = h.tick(62_000);
    assert_eq!(
        reload.iter().map(|a| (a.action, a.attempt)).collect::<Vec<_>>(),
        vec![(ReloadPage, 1)],
        "the probe counts toward no attempt"
    );
    // A result for the probe after the reload went out changes nothing.
    h.repair_result(ID, RepairAction::ProbePage, Some(probe[0].token), false, 62_100);
    h.repair_result(ID, RepairAction::ProbePage, Some(last[0].token), true, 62_100);
    assert_eq!(part(&h, ID).map(|p| p.attempt), Some(1));
    assert_eq!(receipts(&h, ID), vec![(ReloadPage, Outcome::Started)]);
}

#[test]
fn an_unanswered_probe_holds_a_live_page_and_a_click_skips_the_probe_and_the_hold() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    assert!(h.tick(5_000).is_empty());
    let probe = h.tick(10_000);
    assert_eq!(probe[0].action, RepairAction::ProbePage);
    // The host's probe timed out (1.5 s): the page is held as busy until 60 s with no progress, not
    // reloaded now (2026-11-30 02:21:42Z: a live chat under load was).
    h.repair_result(ID, RepairAction::ProbePage, Some(probe[0].token), false, 11_500);
    assert_eq!(h.next_tick_ms(), Some(60_000));
    assert!(run(&mut h, 59_999).is_empty());
    assert_eq!(run(&mut h, 60_000), vec![(60_000, ReloadPage, 1)]);

    // A new episode: the person's click repairs at once, with no probe first.
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    assert!(h.tick(5_000).is_empty());
    assert_eq!(h.tick(10_000)[0].action, RepairAction::ProbePage);
    let clicked = h.repair_now(ID, 10_500);
    assert_eq!(
        clicked.iter().map(|a| (a.action, a.attempt)).collect::<Vec<_>>(),
        vec![(ReloadPage, 1)]
    );
}

/// The host under load, 2026-11-30 02:21:42Z: a visible chat (claude-sr2-coord-old) missed its beats and
/// its probe ("Not answering for 10 s") and was reloaded, alive. A busy page is not a dead page: with its
/// process alive, an unanswered probe holds the page as busy, and a beat 15 s on ends the episode with no
/// reload. Then the same page with its process gone reloads at once.
#[test]
fn a_visible_page_that_answers_15_s_after_its_probe_is_never_reloaded_but_a_dead_one_is() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    let mut reloads = Vec::new();
    // Three load spikes in a row: each time the page stops beating, misses its probe, then answers
    // 15 s after the probe went out.
    for spike in 0..3u64 {
        let start = spike * 100_000;
        let mut t = start;
        while t < start + 10_000 + 15_000 {
            reloads.extend(run(&mut h, t));
            t += 500;
        }
        let held = part(&h, ID).expect("listed while it is held");
        assert_eq!(held.state, State::Slow, "busy, not repaired: {}", held.detail);
        assert!(
            held.detail.ends_with("Busy; reloads it after 60 s with no progress."),
            "{}",
            held.detail
        );
        h.beat(ID, t);
        assert_eq!(part(&h, ID), None, "the beat ends the episode");
        while t < start + 100_000 {
            h.beat(ID, t);
            reloads.extend(run(&mut h, t));
            t += 2_000;
        }
    }
    assert!(reloads.is_empty(), "0 reloads of a live page under load: {reloads:?}");
    assert!(receipts(&h, ID).is_empty());

    // Its process ends while it is held: the reload goes out on the next tick.
    let t = 300_000;
    h.beat(ID, t);
    assert!(run(&mut h, t + 12_000).is_empty(), "held after the unanswered probe");
    h.event(ID, "crashed", t + 13_000, None);
    let repaired = run(&mut h, t + 13_000);
    assert_eq!(repaired.iter().map(|r| (r.1, r.2)).collect::<Vec<_>>(), vec![(ReloadPage, 1)]);
}

/// A page with no progress at all for [`crate::policy::PAGE_HUNG_MS`] after its last beat is reloaded;
/// the page's own long frames (`busy`) count as progress and push the bound out.
#[test]
fn a_held_page_reloads_after_a_minute_with_no_progress_and_long_frames_hold_it() {
    let hung = crate::policy::PAGE_HUNG_MS;
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    assert!(run(&mut h, hung - 1).is_empty());
    assert_eq!(run(&mut h, hung), vec![(hung, ReloadPage, 1)]);

    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    assert!(run(&mut h, 40_000).is_empty());
    h.event(ID, "busy", 40_000, None);
    assert!(run(&mut h, 40_000 + hung - 1).is_empty(), "a long frame at 40 s is progress");
    assert_eq!(run(&mut h, 40_000 + hung), vec![(40_000 + hung, ReloadPage, 1)]);
}

/// Ticks at each due time up to `until`, as the host's timer does (a jump is a late observer, which
/// the model forgives): every action, probes included, none answered.
fn ticks(h: &mut Health, until: u64) -> Vec<Action> {
    let mut out = Vec::new();
    while let Some(at) = h.next_tick_ms().filter(|&at| at <= until) {
        out.extend(h.tick(at));
    }
    out
}

/// Leo's NIGHTLY 1cec498 (2026-12-01, after #69211): two chats he was looking at were reloaded by app
/// health in 2.9 h. A chat at rest beats no more, so a key or click the page never counts (a menu
/// shortcut, a scrollbar click, a key up) times it as ignoring input; if that one probe went unanswered
/// (the host's 1.5 s wait under a main-thread stall), a minute with no beat followed, as it always does
/// at rest, and the live chat was reloaded under him. Now the hold ends with one last probe: the page
/// at rest answers it and nothing reloads; a page that misses that one too is reloaded.
#[test]
fn a_resting_chat_that_answers_the_last_probe_before_a_reload_is_not_reloaded() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    h.rest(ID, 1_000);
    // Input the page does not count: no beat follows it.
    h.input(ID, 1, 0, 5_000);
    let first = ticks(&mut h, 15_000);
    assert_eq!(first.iter().map(|a| a.action).collect::<Vec<_>>(), vec![RepairAction::ProbePage]);
    // The host's wait ran out under a stall: unanswered.
    h.repair_result(ID, RepairAction::ProbePage, Some(first[0].token), false, 16_500);
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Slow));
    // At rest: no beat and no long frame for the whole minute.
    let hold_end = 5_000 + crate::policy::PAGE_HUNG_MS;
    assert!(ticks(&mut h, hold_end - 1).is_empty());
    let last = ticks(&mut h, hold_end);
    assert_eq!(
        last.iter().map(|a| (a.action, a.attempt)).collect::<Vec<_>>(),
        vec![(RepairAction::ProbePage, 0)],
        "a probe, not a reload"
    );
    h.repair_result(ID, RepairAction::ProbePage, Some(last[0].token), true, hold_end + 200);
    assert_eq!(part(&h, ID), None, "its answer ends the episode");
    let mut t = hold_end + 1_000;
    while t < hold_end + 300_000 {
        assert!(ticks(&mut h, t).is_empty(), "no reload of a live chat at rest at {t}");
        t += 1_000;
    }
    assert!(receipts(&h, ID).is_empty());
}

/// A probe answered after its 2 s window (the host's wait and the model's window race when the main
/// thread stalls) is still the page's answer: it ends the episode, with no hold and no reload. A late
/// `no answer` changes nothing.
#[test]
fn a_probe_answered_after_its_window_still_ends_the_episode() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    let probe = ticks(&mut h, 10_000);
    assert_eq!(probe.iter().map(|a| a.action).collect::<Vec<_>>(), vec![RepairAction::ProbePage]);
    assert!(ticks(&mut h, 12_000).is_empty());
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Slow), "held after the window");
    h.repair_result(ID, RepairAction::ProbePage, Some(probe[0].token), false, 12_400);
    assert_eq!(part(&h, ID).map(|p| p.state), Some(State::Slow));
    h.repair_result(ID, RepairAction::ProbePage, Some(probe[0].token), true, 12_500);
    assert_eq!(part(&h, ID), None, "the late answer is the page's beat");
    assert!(ticks(&mut h, 13_000).is_empty());
    assert!(receipts(&h, ID).is_empty());
}

/// A page that misses the last probe too is hung: it is reloaded once that probe goes unanswered.
#[test]
fn a_page_that_misses_the_last_probe_too_is_reloaded() {
    let hung = crate::policy::PAGE_HUNG_MS;
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Agent chat", 0);
    h.beat(ID, 0);
    let first = ticks(&mut h, 10_000);
    assert_eq!(first.iter().map(|a| a.action).collect::<Vec<_>>(), vec![RepairAction::ProbePage]);
    h.repair_result(ID, RepairAction::ProbePage, Some(first[0].token), false, 11_500);
    assert!(ticks(&mut h, hung - 1).is_empty());
    let last = ticks(&mut h, hung);
    assert_eq!(last.iter().map(|a| a.action).collect::<Vec<_>>(), vec![RepairAction::ProbePage]);
    h.repair_result(ID, RepairAction::ProbePage, Some(last[0].token), false, hung + 1_500);
    assert_eq!(
        ticks(&mut h, hung + 1_500).iter().map(|a| (a.action, a.attempt)).collect::<Vec<_>>(),
        vec![(ReloadPage, 1)]
    );
}

/// A DEV build under load, 2026-12-14: the Settings page kept for its next open (KeptPage) moves out of
/// its tab into the window's off-screen parking within one turn. Its view leaves the window and comes
/// back, so the host reports it hidden, then shown, but WebKit sees it stay in a window: its document
/// sees no show and, at rest, beats no more. The show had ended its rest, so its silence was timed and
/// it was probed every 10 s for as long as it lived ("Not answering for 10 s"), answering each probe.
/// Its answer puts it back at rest: one probe, then nothing.
#[test]
fn a_resting_page_shown_with_no_beat_rests_again_once_it_answers_its_probe() {
    let mut h = model();
    register(&mut h, ID, Kind::Page, "Settings", 0);
    h.beat(ID, 0);
    h.rest(ID, 2_000);
    h.visibility(ID, false, 3_000);
    h.visibility(ID, true, 3_000);
    let probe = ticks(&mut h, 13_000);
    assert_eq!(
        probe.iter().map(|a| (a.action, a.attempt)).collect::<Vec<_>>(),
        vec![(RepairAction::ProbePage, 0)],
        "the show times it: one probe"
    );
    let sent = probe[0].token;
    h.repair_result(ID, RepairAction::ProbePage, Some(sent), true, 13_050);
    assert_eq!(part(&h, ID), None, "its answer ends the episode");
    assert_eq!(h.next_tick_ms(), None, "the answer puts the rested page back at rest");
    let mut t = 14_000;
    while t < 600_000 {
        assert!(ticks(&mut h, t).is_empty(), "no probe of a live page at rest at {t}");
        t += 1_000;
    }

    // A beat ends the rest for good: a page that beat and then went silent is timed and probed again.
    h.beat(ID, 600_000);
    assert_eq!(h.next_tick_ms(), Some(605_000));
}
