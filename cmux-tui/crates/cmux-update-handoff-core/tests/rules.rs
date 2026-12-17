//! The hand-off's rules: when a relaunch goes beside, when the new copy is
//! ready, and both copies' steps from launch to the end, the fallbacks included.

use cmux_update_handoff_core::*;

/// One way a relaunch stays plain: what it changes, and the reason it gives.
type PlainCase = (fn(&mut PlanInput), &'static str);

fn beside() -> PlanInput {
    PlanInput { has_bundle: true, ..PlanInput::default() }
}

#[test]
fn a_clicked_relaunch_of_an_installed_build_goes_beside() {
    assert_eq!(plan(&beside()), Plan { beside: true, reason: "beside" });
}

#[test]
fn every_other_relaunch_stays_the_plain_one() {
    let cases: [PlainCase; 5] = [
        (|p| p.disabled = true, "disabled"),
        (|p| p.has_bundle = false, "no_bundle"),
        (|p| p.sparkle_staged = true, "sparkle_staged"),
        (|p| p.unsaved_documents = true, "unsaved_documents"),
        (|p| p.automatic = true, "automatic"),
    ];
    for (change, reason) in cases {
        let mut input = beside();
        change(&mut input);
        assert_eq!(plan(&input), Plan { beside: false, reason }, "{reason}");
    }
}

#[test]
fn ready_needs_the_daemon_the_restore_and_a_window() {
    let input = |daemon_loaded, restore, windows| ReadyInput { daemon_loaded, restore, windows };
    assert_eq!(ready(&input(false, RestorePhase::Restored, 2)).reason, "daemon");
    assert_eq!(ready(&input(true, RestorePhase::Restoring, 2)).reason, "restore");
    assert!(ready(&input(true, RestorePhase::WaitingLaunch, 2)).ready);
    assert_eq!(ready(&input(true, RestorePhase::Restored, 0)).reason, "windows");
    assert!(ready(&input(true, RestorePhase::Restored, 1)).ready);
    assert!(ready(&input(true, RestorePhase::GaveUp, 1)).ready);
}

#[test]
fn the_hand_off_from_launch_to_the_new_copy_owning_the_app() {
    let (old, action) = old_next(OldState::WaitingReady, OldEvent::Tick, 900);
    assert_eq!((old, action), (OldState::WaitingReady, OldAction::Wait));
    let (new, action) = new_next(NewState::Restoring, NewEvent::Ready, 1_200);
    assert_eq!((new, action), (NewState::ReadySent, NewAction::PostReady));
    let (old, action) = old_next(old, OldEvent::Ready, 1_200);
    assert_eq!((old, action), (OldState::WaitingShown, OldAction::PostLeaving));
    let (new, action) = new_next(new, NewEvent::Leaving, 10);
    assert_eq!((new, action), (NewState::Shown, NewAction::Show));
    let (old, action) = old_next(old, OldEvent::Shown, 30);
    assert_eq!((old, action), (OldState::Quitting, OldAction::HideAndQuit));
    let (new, action) = new_next(new, NewEvent::OldExited, 400);
    assert_eq!((new, action), (NewState::Owner, NewAction::Claim));
}

#[test]
fn the_old_copy_falls_back_when_the_new_one_is_late_or_gone() {
    let late = old_next(OldState::WaitingReady, OldEvent::Tick, READY_DEADLINE_MS);
    assert_eq!(late, (OldState::FellBack, OldAction::FallBack { reason: "ready_timeout" }));
    let gone = old_next(OldState::WaitingReady, OldEvent::NewExited, 50);
    assert_eq!(gone, (OldState::FellBack, OldAction::FallBack { reason: "new_exited" }));
    let gone = old_next(OldState::WaitingShown, OldEvent::NewExited, 50);
    assert_eq!(gone, (OldState::FellBack, OldAction::FallBack { reason: "new_exited" }));
    // A lost shown note: it leaves anyway, the new copy shows on the leaving note.
    let lost = old_next(OldState::WaitingShown, OldEvent::Tick, SHOWN_DEADLINE_MS);
    assert_eq!(lost, (OldState::Quitting, OldAction::HideAndQuit));
    // Once quitting or fallen back, nothing moves it.
    for event in [OldEvent::Ready, OldEvent::Shown, OldEvent::NewExited, OldEvent::Tick] {
        assert_eq!(old_next(OldState::Quitting, event, u64::MAX).1, OldAction::Wait);
        assert_eq!(old_next(OldState::FellBack, event, u64::MAX).1, OldAction::Wait);
    }
}

#[test]
fn the_new_copy_exits_on_abort_or_silence_and_shows_when_the_old_one_ends() {
    assert_eq!(
        new_next(NewState::Restoring, NewEvent::Abort, 0),
        (NewState::Gone, NewAction::Exit { reason: "abort" })
    );
    assert_eq!(
        new_next(NewState::ReadySent, NewEvent::Tick, NEW_GIVE_UP_MS),
        (NewState::Gone, NewAction::Exit { reason: "old_silent" })
    );
    assert_eq!(
        new_next(NewState::Shown, NewEvent::Abort, 0),
        (NewState::Gone, NewAction::Exit { reason: "quit_refused" })
    );
    assert_eq!(
        new_next(NewState::ReadySent, NewEvent::OldExited, 0),
        (NewState::Owner, NewAction::ShowAndClaim)
    );
    // Its ready note goes once; a second readiness is nothing.
    assert_eq!(new_next(NewState::ReadySent, NewEvent::Ready, 0).1, NewAction::Wait);
    // Shown waits for the old copy's exit however long its quit takes.
    assert_eq!(new_next(NewState::Shown, NewEvent::Tick, u64::MAX).1, NewAction::Wait);
    const { assert!(NEW_GIVE_UP_MS > READY_DEADLINE_MS) };
}

fn pane(name: &str, still: bool, painted: bool) -> PaneFact {
    PaneFact { name: name.into(), still, painted }
}

#[test]
fn the_new_copy_shows_once_every_visible_pane_drew_live_or_a_still() {
    // A browser pane whose Chromium waits for the old copy's exit counts once its still is up.
    let panes = [pane("browser p1", true, false), pane("terminal p2", false, true)];
    assert_eq!(drawn(&panes, 0), Drawn::Show);
    // Home before its first page: the old windows stay in front.
    let panes = [pane("terminal p1", false, true), pane("home", false, false)];
    assert_eq!(drawn(&panes, 16), Drawn::Wait);
    assert_eq!(drawn(&panes, DRAWN_CAP_MS - 1), Drawn::Wait);
    // A window with no pane to wait for shows at once.
    assert_eq!(drawn(&[], 0), Drawn::Show);
}

#[test]
fn the_new_copy_shows_on_timeout_naming_the_panes_that_drew_nothing() {
    let panes = [
        pane("browser p1", false, false),
        pane("agent p2", false, true),
        pane("home", false, false),
    ];
    assert_eq!(
        drawn(&panes, DRAWN_CAP_MS),
        Drawn::ShowOnTimeout { pending: vec!["browser p1".into(), "home".into()] }
    );
}

#[test]
fn the_old_copy_waits_for_shown_past_the_new_copys_cap() {
    assert!(SHOWN_DEADLINE_MS > DRAWN_CAP_MS);
    assert_eq!(
        old_next(OldState::WaitingShown, OldEvent::Tick, DRAWN_CAP_MS),
        (OldState::WaitingShown, OldAction::Wait)
    );
    assert_eq!(
        old_next(OldState::WaitingShown, OldEvent::Tick, SHOWN_DEADLINE_MS),
        (OldState::Quitting, OldAction::HideAndQuit)
    );
}

#[test]
fn a_browser_pane_with_its_still_up_never_holds_the_window_nor_shows_in_the_timeout_list() {
    // The still is the pane's last frame: a hand-off that waits on another pane keeps waiting until the cap, then
    // swaps and names only the panes with no frame at all (never the browser pane, whose last frame is on screen).
    let panes = [pane("browser p1", true, false), pane("home", false, false)];
    assert_eq!(drawn(&panes, 0), Drawn::Wait);
    assert_eq!(drawn(&panes, DRAWN_CAP_MS - 1), Drawn::Wait);
    assert_eq!(drawn(&panes, DRAWN_CAP_MS), Drawn::ShowOnTimeout { pending: vec!["home".into()] });
    // The cap is the 5 s the RFD names.
    assert_eq!(DRAWN_CAP_MS, 5_000);
    // A browser pane with no still and no page yet holds the window until the cap and is named.
    let bare = [pane("browser p1", false, false)];
    assert_eq!(
        drawn(&bare, DRAWN_CAP_MS),
        Drawn::ShowOnTimeout { pending: vec!["browser p1".into()] }
    );
    // Its still up, the window swaps at once.
    assert_eq!(drawn(&[pane("browser p1", true, false)], 0), Drawn::Show);
}
