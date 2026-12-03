//! Automation lease review fixes (browser lead v4): agent reads through
//! `frame.observe` never act, and a closed session's late drop leaves a new
//! session of the same name alone.

use super::tests::{FakeApp, calls, leases, session, tab, wait_for_lease};
use super::*;
use crate::provider::{Frame, LeaseState};

fn state(app: &FakeApp, target: &str) -> Option<LeaseState> {
    leases(app, target).last().cloned().flatten().map(|lease| lease.state)
}

fn evaluate_calls(app: &FakeApp) -> Vec<Value> {
    app.frames
        .lock()
        .unwrap()
        .iter()
        .filter_map(|f| match f {
            Frame::Call { method, params, .. } if method == "frame.evaluate" => {
                Some(params.clone())
            }
            _ => None,
        })
        .collect()
}

/// A second session reads a tab the first one holds; nothing changes the
/// lease, and the app runs the host-written agent call, not caller code.
#[test]
fn observe_on_a_held_tab_from_a_second_session_takes_no_lease() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    let second = session(&provider, "webkit", "s2");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    let before = leases(&app, "W").len();
    second
        .call(
            "frame.observe",
            &json!({"targetId": "W", "method": "snapshot", "args": [{}], "source": "evil()"}),
        )
        .unwrap();
    assert_eq!(leases(&app, "W").len(), before, "an observe changes no lease");
    assert_eq!(leases(&app, "W").last().unwrap().as_ref().unwrap().session, "s1");
    let evaluate = evaluate_calls(&app).pop().expect("the app ran the read");
    assert_eq!(evaluate["world"], "agent");
    assert_eq!(evaluate["args"][0], "snapshot");
    assert!(!evaluate["source"].as_str().unwrap().contains("evil"), "{evaluate}");
    // The same read through frame.evaluate is an act and is refused.
    let held = second
        .call("frame.evaluate", &json!({"targetId": "W", "world": "agent", "source": "() => 1"}))
        .unwrap_err();
    assert_eq!(held.error_name.as_deref(), Some("lease_held"), "{held}");
}

/// After the person hands the tab back, an observe is the fresh read the
/// lease asks for; a refused observe is not.
#[test]
fn observe_after_hand_back_lets_the_session_act_again() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    app.send(Frame::LeaseUser { op: "take_over".into(), target_id: Some("W".into()), actor: None });
    app.send(Frame::LeaseUser { op: "hand_back".into(), target_id: Some("W".into()), actor: None });
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    let evaluations = calls(&app, "frame.evaluate");
    let refused = first
        .call("frame.observe", &json!({"targetId": "W", "method": "fill", "args": [1, "x"]}))
        .unwrap_err();
    assert_eq!(refused.code, crate::protocol::ErrorCode::Forbidden, "{refused}");
    assert_eq!(refused.error_name.as_deref(), Some("observe_not_allowed"), "{refused}");
    assert_eq!(calls(&app, "frame.evaluate"), evaluations, "a refused observe reaches no tab");
    let stale = first.call("input.key", &json!({"targetId": "W"})).unwrap_err();
    assert_eq!(stale.error_name.as_deref(), Some("stale_after_hand_back"), "{stale}");
    first.call("frame.observe", &json!({"targetId": "W", "method": "snapshot"})).unwrap();
    first.call("input.key", &json!({"targetId": "W"})).unwrap();
    assert_eq!(state(&app, "W"), Some(LeaseState::Driving));
}

/// Review P1-b: a reset closes the session and opens the same name again.
/// The old engine's late drop must not clear the new session's lease.
#[test]
fn a_closed_session_late_drop_keeps_the_new_session_lease() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let old = session(&provider, "webkit", "s1");
    old.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    old.end_session();
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    assert_eq!(leases(&app, "W").last().unwrap(), &None, "close clears the lease at once");
    let new = session(&provider, "webkit", "s1");
    new.call("tab.navigate", &json!({"targetId": "W", "url": "https://c.test/"})).unwrap();
    drop(old);
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    assert_eq!(state(&app, "W"), Some(LeaseState::Driving), "the new lease stays");
    drop(new);
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    assert_eq!(leases(&app, "W").last().unwrap(), &None, "the last drop still ends the session");
}

/// A tab that goes away takes its lease with it (host-local TargetGone).
#[test]
fn a_gone_tab_drops_its_lease() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit"), tab("X", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    app.send(Frame::Event { name: "tab.gone".into(), payload: json!({"targetId": "W"}) });
    provider.call("tab.info", &json!({"targetId": "X"})).unwrap();
    // The host's reader writes this lease frame (see wait_for_lease).
    wait_for_lease(&app, "W", "dropped with the tab", Option::is_none);
}

/// lease v2: allow lifts a stop for the stopped principal (actor), so the
/// same agent can act again under any session name.
#[test]
fn allow_from_the_app_lifts_a_stop_by_actor() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    app.send(Frame::LeaseUser { op: "stop".into(), target_id: Some("W".into()), actor: None });
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    let renamed = session(&provider, "webkit", "s2");
    let stopped = renamed.call("input.key", &json!({"targetId": "W"})).unwrap_err();
    assert_eq!(stopped.error_name.as_deref(), Some("stopped_by_user"), "{stopped}");
    app.send(Frame::LeaseUser {
        op: "allow".into(),
        target_id: None,
        actor: Some("uid:501".into()),
    });
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    renamed.call("input.key", &json!({"targetId": "W"})).unwrap();
}

/// An observe counts as the fresh read after hand back only when it
/// succeeded: a failed read leaves the next act stale.
#[test]
fn a_failed_observe_is_not_the_fresh_read() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    app.send(Frame::LeaseUser { op: "take_over".into(), target_id: Some("W".into()), actor: None });
    app.send(Frame::LeaseUser { op: "hand_back".into(), target_id: Some("W".into()), actor: None });
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    first.call("tab.info", &json!({"targetId": "W", "failForTest": true})).unwrap_err();
    let stale = first.call("input.key", &json!({"targetId": "W"})).unwrap_err();
    assert_eq!(stale.error_name.as_deref(), Some("stale_after_hand_back"), "{stale}");
    first.call("tab.info", &json!({"targetId": "W"})).unwrap();
    first.call("input.key", &json!({"targetId": "W"})).unwrap();
}

/// A session's lease names the terminal its client sent (`browser.repl.open
/// {terminal}`), so the app draws the lease in that agent's presence colour
/// (cx-gg84); a session without one sends no `terminal` field at all.
#[test]
fn a_sessions_lease_terminal_is_the_callers() {
    use crate::host::Engines as _;
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit"), tab("X", "webkit")]);
    let engines = crate::engines::HostEngines::new(crate::host::agent_bundle());
    *engines.provider_slot().lock().unwrap() = Some(provider);
    let open = |name: &str, terminal: Option<&str>| {
        let context = crate::host::SessionContext {
            name: name.into(),
            caller: crate::host::Caller {
                actor: "uid:501".into(),
                on_behalf_of: None,
                origin: "mcp".into(),
                locality: Default::default(),
            },
            label: "task".into(),
            profile: crate::host::AGENT_PROFILE.into(),
            terminal: terminal.map(str::to_owned),
            workspace: None,
        };
        engines.driver("webkit", crate::driver::discard_events(), &context).unwrap()
    };
    let named = open("s1", Some("term_7"));
    named.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    wait_for_lease(&app, "W", "with the terminal", |lease| {
        lease.as_ref().is_some_and(|lease| lease.terminal.as_deref() == Some("term_7"))
    });
    let unnamed = open("s2", None);
    unnamed.call("tab.navigate", &json!({"targetId": "X", "url": "https://b.test/"})).unwrap();
    wait_for_lease(&app, "X", "without a terminal", |lease| {
        lease.as_ref().is_some_and(|lease| lease.terminal.is_none())
    });
    let wire = serde_json::to_value(leases(&app, "X").last().cloned().flatten().unwrap()).unwrap();
    assert!(wire.get("terminal").is_none(), "{wire}");
}

/// #39163 review F1: a screenshot of a tab with typed secrets masks them
/// through the gate's own host-world `frame.evaluate` (sessions may not send
/// one). That mask is part of a read: after the agent that drove the tab ends,
/// a capture session's mask takes no lease, and the next agent acts at once.
#[test]
fn a_captures_secret_mask_takes_no_lease_from_the_next_agent() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let agent = session(&provider, "webkit", "s1");
    agent.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    agent.end_session();
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    assert_eq!(leases(&app, "W").last().unwrap(), &None, "the agent's end clears its lease");
    let capture = session(&provider, "webkit", "acpmux-turn-shots");
    let before = leases(&app, "W").len();
    capture
        .call("frame.evaluate", &json!({"targetId": "W", "world": "host", "source": "() => 1"}))
        .unwrap();
    assert_eq!(leases(&app, "W").len(), before, "the capture's mask changes no lease");
    let next = session(&provider, "webkit", "s2");
    next.call("tab.navigate", &json!({"targetId": "W", "url": "https://c.test/"})).unwrap();
    assert_eq!(leases(&app, "W").last().unwrap().as_ref().unwrap().session, "s2");
}

/// #39163 review: the gate's host-world focus check runs before every key it
/// sends. It takes no lease and is not the fresh read a hand back asks for:
/// after the person hands the tab back, the agent's next key is still refused
/// until it observes the tab.
#[test]
fn a_host_world_check_is_not_the_fresh_read_after_hand_back() {
    let (app, provider) = FakeApp::start(vec![tab("W", "webkit")]);
    let first = session(&provider, "webkit", "s1");
    first.call("tab.navigate", &json!({"targetId": "W", "url": "https://b.test/"})).unwrap();
    app.send(Frame::LeaseUser { op: "take_over".into(), target_id: Some("W".into()), actor: None });
    app.send(Frame::LeaseUser { op: "hand_back".into(), target_id: Some("W".into()), actor: None });
    provider.call("tab.info", &json!({"targetId": "W"})).unwrap();
    first
        .call("frame.evaluate", &json!({"targetId": "W", "world": "host", "source": "() => 1"}))
        .unwrap();
    let stale = first.call("input.key", &json!({"targetId": "W"})).unwrap_err();
    assert_eq!(stale.error_name.as_deref(), Some("stale_after_hand_back"), "{stale}");
}

/// A session's new tab opens in its caller's own workspace (`browser.repl.open
/// {workspace, terminal}`), never the one the person looks at (user,
/// 2026-11-18: an agent's REPL tabs opened in Home). The app gets the place;
/// the agent still picks no profile, workspace or focus of its own (D12).
#[test]
fn a_sessions_new_tab_names_its_callers_workspace_and_terminal() {
    use crate::host::Engines as _;
    for engine in ["webkit", "cef"] {
        let (app, provider) = FakeApp::start(vec![tab("W", "webkit"), tab("new", engine)]);
        let engines = crate::engines::HostEngines::new(crate::host::agent_bundle());
        *engines.provider_slot().lock().unwrap() = Some(provider);
        let context = crate::host::SessionContext {
            name: "s1".into(),
            caller: crate::host::Caller {
                actor: "uid:501".into(),
                on_behalf_of: None,
                origin: "mcp".into(),
                locality: Default::default(),
            },
            label: "task".into(),
            profile: crate::host::AGENT_PROFILE.into(),
            terminal: Some("term_7".into()),
            workspace: Some("FBC6C273-1E11-4696-A320-1B29E00E73C7".into()),
        };
        let session = engines.driver(engine, crate::driver::discard_events(), &context).unwrap();
        session.call("tabs.open", &json!({"workspace": "w2", "focus": true})).unwrap();
        let open = app
            .frames
            .lock()
            .unwrap()
            .iter()
            .find_map(|f| match f {
                Frame::Call { method, params, .. } if method == "tabs.open" => Some(params.clone()),
                _ => None,
            })
            .unwrap();
        assert_eq!(
            open,
            json!({"engine": engine, "callerWorkspace": "FBC6C273-1E11-4696-A320-1B29E00E73C7",
                   "callerTerminal": "term_7"}),
            "{engine}"
        );
    }
}
