use super::*;

fn start(login: &str, expires_at_ms: u64) -> Event {
    Event::SignInStarted(SignIn {
        login_id: login.into(),
        url: "https://claude.ai/oauth/authorize".into(),
        expires_at_ms,
        ..Default::default()
    })
}

fn failed() -> Event {
    Event::SignInFailed { reason: "cliFailed".into(), message: "claude exited 1".into() }
}

fn rejected() -> Event {
    Event::AuthRejected { reason: "auth.expired".into(), message: "OAuth token has expired".into() }
}

#[test]
fn every_state_can_start_a_sign_in() {
    for from in [
        State::SignedOut,
        State::SigningIn,
        State::SignedIn,
        State::Expired,
        State::Error,
        State::Switching,
    ] {
        assert_eq!(next(from, &start("l", 10), false), Ok(State::SigningIn), "{from:?}");
    }
}

#[test]
fn a_sign_in_ends_signed_in_in_error_or_as_the_files_say() {
    assert_eq!(next(State::SigningIn, &Event::SignInSucceeded, false), Ok(State::SignedIn));
    assert_eq!(next(State::SigningIn, &failed(), false), Ok(State::Error));
    assert_eq!(next(State::SigningIn, &Event::SignInEnded, false), Ok(State::SignedOut));
    // Re-signing an account that was signed in, cancelled: still signed in.
    assert_eq!(next(State::SigningIn, &Event::SignInEnded, true), Ok(State::SignedIn));
}

#[test]
fn a_sign_in_end_with_no_sign_in_running_is_refused() {
    // A start that failed before it ran is an error from any state.
    assert_eq!(next(State::SignedIn, &failed(), true), Ok(State::Error));
    for event in [Event::SignInSucceeded, Event::SignInEnded] {
        let refused = next(State::SignedOut, &event, false).unwrap_err();
        assert_eq!(refused.reason, "unknownLogin");
    }
}

#[test]
fn sign_out_and_switch_wait_for_a_running_sign_in() {
    assert_eq!(next(State::SigningIn, &Event::SignedOut, false).unwrap_err().reason, "busy");
    assert_eq!(next(State::SigningIn, &Event::SwitchStarted, true).unwrap_err().reason, "busy");
}

#[test]
fn sign_out_from_any_settled_state_is_signed_out() {
    for from in [State::SignedIn, State::Expired, State::Error, State::SignedOut, State::Switching]
    {
        assert_eq!(next(from, &Event::SignedOut, false), Ok(State::SignedOut), "{from:?}");
    }
    let e = Event::SignOutFailed { reason: "cliFailed".into(), message: "x".into() };
    assert_eq!(next(State::SignedIn, &e, true), Ok(State::Error));
}

#[test]
fn a_switch_runs_then_ends_as_the_files_say_or_in_error() {
    assert_eq!(next(State::SignedIn, &Event::SwitchStarted, true), Ok(State::Switching));
    assert_eq!(next(State::Switching, &Event::Switched, true), Ok(State::SignedIn));
    let e = Event::SwitchFailed { reason: "routeError".into(), message: "x".into() };
    assert_eq!(next(State::Switching, &e, true), Ok(State::Error));
    assert_eq!(next(State::SignedIn, &Event::Switched, true).unwrap_err().reason, "unknownSwitch");
}

#[test]
fn a_refused_turn_expires_a_signed_in_account_only() {
    assert_eq!(next(State::SignedIn, &rejected(), true), Ok(State::Expired));
    assert_eq!(next(State::Error, &rejected(), true), Ok(State::Expired));
    assert_eq!(next(State::SigningIn, &rejected(), true), Ok(State::SigningIn));
    assert_eq!(next(State::SignedOut, &rejected(), false), Ok(State::SignedOut));
    assert_eq!(next(State::Expired, &Event::AuthWorked, true), Ok(State::SignedIn));
    assert_eq!(next(State::SignedIn, &Event::AuthWorked, true), Ok(State::SignedIn));
}

#[test]
fn a_running_sign_in_shows_its_card_until_its_expiry() {
    let r = Registry::default();
    let change = r.record("claude-2", "claude", start("L1", 1_000), false, 100).unwrap();
    assert_eq!(change.state, State::SigningIn);
    assert_eq!(change.revision, 1);
    let mark = r.mark("claude-2");
    let view = effective(false, mark.as_ref(), 500, None);
    assert_eq!(view.state, State::SigningIn);
    assert_eq!(view.sign_in.as_ref().map(|s| s.login_id.as_str()), Some("L1"));
    assert_eq!(r.account_of_login("L1"), Some(("claude-2".into(), "claude".into())));
    // Past its expiry with nobody finishing it: the files decide again.
    assert_eq!(effective(false, mark.as_ref(), 1_000, None).state, State::SignedOut);
}

#[test]
fn a_finished_sign_in_leaves_no_mark_and_bumps_the_revision() {
    let r = Registry::default();
    r.record("codex-login", "codex", start("L", 10_000), false, 1).unwrap();
    let change = r.record("codex-login", "codex", Event::SignInSucceeded, true, 2).unwrap();
    assert_eq!(change.state, State::SignedIn);
    assert_eq!(change.revision, 2);
    assert_eq!(r.mark("codex-login"), None);
    assert_eq!(r.revision(), 2);
}

#[test]
fn a_failed_sign_in_shows_its_reason_for_a_while() {
    let r = Registry::default();
    r.record("claude-login", "claude", start("L", 10_000), false, 1).unwrap();
    r.record("claude-login", "claude", failed(), false, 2).unwrap();
    let mark = r.mark("claude-login");
    let view = effective(false, mark.as_ref(), 3, None);
    assert_eq!(view.state, State::Error);
    assert_eq!(view.problem.as_ref().map(|p| p.reason.as_str()), Some("cliFailed"));
    assert_eq!(effective(false, mark.as_ref(), 2 + ERROR_MS, None).state, State::SignedOut);
}

#[test]
fn a_refused_table_transition_records_nothing() {
    let r = Registry::default();
    assert!(r.record("claude-login", "claude", Event::SignInSucceeded, false, 1).is_err());
    assert_eq!(r.revision(), 0);
    r.record("claude-login", "claude", start("L", 10_000), false, 1).unwrap();
    assert_eq!(
        r.record("claude-login", "claude", Event::SignedOut, false, 2).unwrap_err().reason,
        "busy"
    );
    assert_eq!(r.revision(), 1);
    assert_eq!(r.mark("claude-login").map(|m| m.state), Some(State::SigningIn));
}

#[test]
fn an_expired_account_clears_on_a_new_credential_a_sign_out_or_a_working_turn() {
    let r = Registry::default();
    r.record("claude-login", "claude", rejected(), true, 100).unwrap();
    assert!(r.any_expired());
    let mark = r.mark("claude-login");
    assert_eq!(effective(true, mark.as_ref(), 200, None).state, State::Expired);
    assert_eq!(effective(true, mark.as_ref(), 200, Some(50)).state, State::Expired);
    // Signed in again in a terminal: the credential file is newer than the refusal.
    assert_eq!(effective(true, mark.as_ref(), 200, Some(150)).state, State::SignedIn);
    // Signed out since.
    assert_eq!(effective(false, mark.as_ref(), 200, None).state, State::SignedOut);
    r.record("claude-login", "claude", Event::AuthWorked, true, 300).unwrap();
    assert!(!r.any_expired());
    assert_eq!(r.mark("claude-login"), None);
}

#[test]
fn a_switch_mark_lasts_only_its_window() {
    let r = Registry::default();
    r.record("codex-2", "codex", Event::SwitchStarted, true, 1_000).unwrap();
    let mark = r.mark("codex-2");
    assert_eq!(effective(true, mark.as_ref(), 1_001, None).state, State::Switching);
    assert_eq!(effective(true, mark.as_ref(), 1_000 + SWITCH_MS, None).state, State::SignedIn);
    r.record("codex-2", "codex", Event::Switched, true, 1_002).unwrap();
    assert_eq!(r.mark("codex-2"), None);
}

#[test]
fn the_wire_names_are_camel_case() {
    assert_eq!(serde_json::to_value(State::SigningIn).unwrap(), "signingIn");
    for s in [
        State::SignedOut,
        State::SigningIn,
        State::SignedIn,
        State::Expired,
        State::Error,
        State::Switching,
    ] {
        assert_eq!(serde_json::to_value(s).unwrap(), s.as_str());
    }
}

#[test]
fn a_change_outside_cmux_moves_a_settled_account_but_not_a_running_sign_in() {
    for from in [State::SignedOut, State::Expired, State::Error, State::Switching] {
        assert_eq!(next(from, &Event::ExternalSignIn, true), Ok(State::SignedIn), "{from:?}");
    }
    assert_eq!(next(State::SignedIn, &Event::ExternalSignOut, false), Ok(State::SignedOut));
    assert_eq!(next(State::SigningIn, &Event::ExternalSignIn, true).unwrap_err().reason, "busy");
    assert_eq!(next(State::SigningIn, &Event::ExternalSignOut, false).unwrap_err().reason, "busy");
}

#[test]
fn the_registry_remembers_what_the_files_said_at_each_change() {
    let r = Registry::default();
    assert_eq!(r.files("claude-login"), None);
    r.record("claude-login", "claude", Event::SignedOut, false, 1).unwrap();
    assert_eq!(r.files("claude-login"), Some(false));
    r.record("claude-login", "claude", Event::ExternalSignIn, true, 2).unwrap();
    assert_eq!(r.files("claude-login"), Some(true));
    // A running sign-in says nothing yet of the files.
    r.record("claude-login", "claude", start("L", 100), true, 3).unwrap();
    assert_eq!(r.files("claude-login"), Some(true));
}
