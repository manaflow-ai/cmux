//! Agent tab takeover over the provider link (Lawrence 2026-12-03): a
//! person's input never takes a tab from its agent; only Take over does.
//! While the person holds the tab, the agent's next act waits (no retry
//! loop) and the app shows that it waits; Hand back wakes it at once.

use super::tests::{FakeApp, calls, leases, session, tab, wait_for_lease};
use super::*;
use crate::provider::{Frame, LeaseState};
use std::time::{Duration, Instant};

fn last(app: &FakeApp, target: &str) -> Option<crate::provider::Lease> {
    leases(app, target).last().cloned().flatten()
}

fn user(app: &FakeApp, op: &str, target: &str) {
    app.send(Frame::LeaseUser { op: op.into(), target_id: Some(target.into()), actor: None });
}

/// Before: any key, click or scroll while the tab had focus (an app
/// shortcut, a click on the tab strip, a scroll over another pane) paused
/// the agent with `paused_by_user`. Now a `user.input` signal changes
/// nothing; the tab stays the agent's, and a second session still gets
/// `lease_held`.
#[test]
fn a_persons_input_never_takes_the_tab_from_its_agent() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    app.send(Frame::UserInput { target_id: "W".into() });
    // A round trip: the app's frame was read before this reply.
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    assert_eq!(last(&app, "W").map(|l| l.state), Some(LeaseState::Driving));
    first.call("input.key", &json!({"targetId": "W"})).unwrap();
    let second = session(&provider, "webkit", "s2");
    let held = second.call("input.key", &json!({"targetId": "W"})).unwrap_err();
    assert_eq!(held.error_name.as_deref(), Some("lease_held"), "{held}");
}

/// Take over moves the tab to the person. The agent's next act waits for
/// them (it never reaches the page) and the lease says it waits, so the app
/// can show the agent's request; Hand back wakes the call at once with
/// `stale_after_hand_back` (observe first), and after a fresh read the
/// agent drives again.
#[test]
fn an_agents_call_waits_while_the_person_holds_the_tab_and_hand_back_wakes_it() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    user(&app, "take_over", "W");
    wait_for_lease(&app, "W", "user_driving", |l| {
        l.as_ref().is_some_and(|l| l.state == LeaseState::UserDriving)
    });
    let keys_before = calls(&app, "input.key");
    std::thread::scope(|scope| {
        let waiting = scope.spawn(|| {
            let started = Instant::now();
            let result = first.call("input.key", &json!({"targetId": "W", "timeoutMs": 20_000}));
            (result, started.elapsed())
        });
        wait_for_lease(&app, "W", "waiting", |l| l.as_ref().is_some_and(|l| l.waiting));
        assert_eq!(calls(&app, "input.key"), keys_before, "a held tab gets no agent input");
        user(&app, "hand_back", "W");
        let (result, waited) = waiting.join().unwrap();
        let woken = result.unwrap_err();
        assert_eq!(woken.error_name.as_deref(), Some("stale_after_hand_back"), "{woken}");
        assert!(waited < Duration::from_secs(10), "hand back woke the call ({waited:?})");
    });
    wait_for_lease(&app, "W", "driving, nobody waiting", |l| {
        l.as_ref().is_some_and(|l| l.state == LeaseState::Driving && !l.waiting)
    });
    assert_eq!(calls(&app, "input.key"), keys_before, "the woken call did not act blind");
    first.call("frame.observe", &json!({"targetId": "W", "method": "snapshot"})).unwrap();
    first.call("input.key", &json!({"targetId": "W"})).unwrap();
    assert_eq!(calls(&app, "input.key"), keys_before + 1);
}

/// A call waits no longer than its own timeout, then says the person
/// drives the tab; it stops waiting (the lease's `waiting` clears).
#[test]
fn a_waiting_call_ends_at_its_timeout_with_user_driving() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    user(&app, "take_over", "W");
    wait_for_lease(&app, "W", "user_driving", |l| {
        l.as_ref().is_some_and(|l| l.state == LeaseState::UserDriving)
    });
    let started = Instant::now();
    let refused = first.call("input.key", &json!({"targetId": "W", "timeoutMs": 300})).unwrap_err();
    assert_eq!(refused.error_name.as_deref(), Some("user_driving"), "{refused}");
    assert!(started.elapsed() >= Duration::from_millis(300), "it waited its timeout");
    assert!(leases(&app, "W").iter().flatten().any(|l| l.waiting), "the app saw it wait");
    wait_for_lease(&app, "W", "no longer waiting", |l| l.as_ref().is_some_and(|l| !l.waiting));
}

/// The person's Stop wakes a waiting call too: it ends with
/// `stopped_by_user`, and the tab has no lease.
#[test]
fn stop_wakes_a_waiting_call() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    user(&app, "take_over", "W");
    wait_for_lease(&app, "W", "user_driving", |l| {
        l.as_ref().is_some_and(|l| l.state == LeaseState::UserDriving)
    });
    std::thread::scope(|scope| {
        let waiting =
            scope.spawn(|| first.call("input.key", &json!({"targetId": "W", "timeoutMs": 20_000})));
        wait_for_lease(&app, "W", "waiting", |l| l.as_ref().is_some_and(|l| l.waiting));
        user(&app, "stop", "W");
        let stopped = waiting.join().unwrap().unwrap_err();
        assert_eq!(stopped.error_name.as_deref(), Some("stopped_by_user"), "{stopped}");
    });
    wait_for_lease(&app, "W", "cleared", Option::is_none);
}

/// Review of the takeover change: `timeoutMs: 0` is the protocol's "no
/// timeout" (`protocol::timeout_of`), so such a call waits for the hand
/// back (up to the host's cap); it never refuses at once, which would make
/// an agent call again in a loop.
#[test]
fn a_call_without_a_timeout_waits_for_the_hand_back() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    user(&app, "take_over", "W");
    wait_for_lease(&app, "W", "user_driving", |l| {
        l.as_ref().is_some_and(|l| l.state == LeaseState::UserDriving)
    });
    std::thread::scope(|scope| {
        let waiting =
            scope.spawn(|| first.call("input.key", &json!({"targetId": "W", "timeoutMs": 0})));
        wait_for_lease(&app, "W", "waiting", |l| l.as_ref().is_some_and(|l| l.waiting));
        user(&app, "hand_back", "W");
        let woken = waiting.join().unwrap().unwrap_err();
        assert_eq!(woken.error_name.as_deref(), Some("stale_after_hand_back"), "{woken}");
    });
}
