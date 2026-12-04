//! One test per lifecycle state, and the flag. Made-up logins and
//! fingerprints only.

use serde_json::json;

use super::*;

const FP: &str = "fp-1";

fn valid(login: &str, fingerprint: &str) -> Local {
    Local::Valid {
        login: login.into(),
        fingerprint: fingerprint.into(),
        scopes: Some(vec!["repo".into()]),
    }
}

fn record(login: &str, fingerprint: &str) -> Record {
    Record { login: login.into(), fingerprint: fingerprint.into(), carried_at_ms: 1 }
}

fn own(record: Option<Record>) -> Machine {
    Machine {
        id: "vm_a".into(),
        kind: MachineKind::Own,
        awake: true,
        record,
        holds: None,
        reach: None,
    }
}

fn request(setting: Setting, local: Local, machine: Machine) -> Request {
    Request {
        setting,
        pinned_login: None,
        local: Some(local),
        accounts: None,
        machines: vec![machine],
    }
}

fn step(request: &Request) -> (Action, State, When) {
    let step = decide(request, &request.machines[0]);
    (step.action, step.state, step.when)
}

#[test]
fn opt_in_carries_to_a_machine_with_nothing() {
    let r = request(Setting::On, valid("octo", FP), own(None));
    assert_eq!(step(&r), (Action::Carry, State::Syncing, When::Now));
}

#[test]
fn carried_and_checked_is_synced() {
    let mut m = own(Some(record("octo", FP)));
    m.reach = Some(Reach::Works);
    let r = request(Setting::On, valid("octo", FP), m);
    assert_eq!(step(&r), (Action::None, State::Synced, When::Now));
    let r = request(Setting::On, valid("octo", FP), own(Some(record("octo", FP))));
    assert_eq!(step(&r).1, State::Synced, "no check yet still reads synced");
}

#[test]
fn opt_out_forgets_what_the_machine_holds() {
    let r = request(Setting::Off, valid("octo", FP), own(Some(record("octo", FP))));
    assert_eq!(step(&r), (Action::Forget, State::Forgetting, When::Now));
    let r = request(Setting::Off, valid("octo", FP), own(None));
    assert_eq!(step(&r), (Action::None, State::Off, When::Now));
}

#[test]
fn opt_out_reaches_a_sleeping_machine_when_it_wakes() {
    let mut m = own(Some(record("octo", FP)));
    m.awake = false;
    let r = request(Setting::Off, valid("octo", FP), m);
    assert_eq!(step(&r), (Action::Forget, State::Forgetting, When::Awake));
}

#[test]
fn a_policy_off_forgets_and_says_so() {
    let r = request(Setting::PolicyOff, valid("octo", FP), own(Some(record("octo", FP))));
    assert_eq!(step(&r), (Action::Forget, State::PolicyOff, When::Now));
}

#[test]
fn a_refreshed_or_rotated_token_replaces_the_old_one() {
    let r = request(Setting::On, valid("octo", "fp-2"), own(Some(record("octo", FP))));
    assert_eq!(step(&r), (Action::Carry, State::TokenChanged, When::Now));
}

#[test]
fn a_switched_account_replaces_the_old_one() {
    let r = request(Setting::On, valid("work", FP), own(Some(record("octo", FP))));
    assert_eq!(step(&r), (Action::Carry, State::AccountSwitched, When::Now));
}

#[test]
fn a_pinned_account_stays_put_when_another_is_active() {
    let mut r = request(Setting::On, valid("work", "fp-w"), own(Some(record("octo", FP))));
    r.pinned_login = Some("octo".into());
    r.accounts = Some(vec!["octo".into(), "work".into()]);
    assert_eq!(step(&r), (Action::None, State::Unverified, When::Now));
    // gh answered for the pinned account: as usual.
    r.local = Some(valid("octo", FP));
    assert_eq!(step(&r), (Action::None, State::Synced, When::Now));
}

#[test]
fn a_pinned_account_signed_out_here_is_forgotten() {
    let mut r = request(Setting::On, Local::SignedOut, own(Some(record("octo", FP))));
    r.pinned_login = Some("octo".into());
    r.accounts = Some(vec!["work".into()]);
    assert_eq!(step(&r), (Action::Forget, State::PinnedAccountGone, When::Now));
}

#[test]
fn signing_out_on_the_mac_forgets() {
    let r = request(Setting::On, Local::SignedOut, own(Some(record("octo", FP))));
    assert_eq!(step(&r), (Action::Forget, State::SignedOutOnMac, When::Now));
    let r = request(Setting::On, Local::SignedOut, own(None));
    assert_eq!(step(&r), (Action::None, State::NoGhLogin, When::Now));
}

#[test]
fn revoked_or_expired_on_github_forgets() {
    let r = request(
        Setting::On,
        Local::Rejected { fingerprint: FP.into() },
        own(Some(record("octo", FP))),
    );
    assert_eq!(step(&r), (Action::Forget, State::RejectedOnMac, When::Now));
    assert!(State::RejectedOnMac.next_step().unwrap().contains("gh auth refresh"));
}

#[test]
fn rejected_on_the_machine_while_valid_here_carries_once_more() {
    let mut m = own(Some(record("octo", FP)));
    m.reach = Some(Reach::Rejected);
    let r = request(Setting::On, valid("octo", FP), m);
    assert_eq!(step(&r), (Action::Carry, State::Syncing, When::Now));
}

#[test]
fn rejected_on_the_machine_while_offline_here_removes_nothing() {
    let mut m = own(Some(record("octo", FP)));
    m.reach = Some(Reach::Rejected);
    let r = request(Setting::On, Local::Unreachable, m);
    assert_eq!(step(&r), (Action::None, State::RejectedOnMachine, When::Now));
}

#[test]
fn sso_needs_the_person_on_github() {
    let mut m = own(Some(record("octo", FP)));
    m.reach = Some(Reach::Sso);
    let r = request(Setting::On, valid("octo", FP), m);
    assert_eq!(step(&r), (Action::None, State::SsoRequired, When::Now));
    assert!(State::SsoRequired.next_step().unwrap().contains("SSO"));
}

#[test]
fn missing_repo_scope_carries_nothing() {
    let local = Local::Valid {
        login: "octo".into(),
        fingerprint: FP.into(),
        scopes: Some(vec!["read:org".into()]),
    };
    let r = request(Setting::On, local, own(None));
    assert_eq!(step(&r), (Action::None, State::MissingScopes, When::Now));
    assert_eq!(State::MissingScopes.next_step(), Some("Run gh auth refresh -s repo on this Mac"));
}

#[test]
fn tokens_without_scopes_are_not_judged() {
    let local = Local::Valid { login: "octo".into(), fingerprint: FP.into(), scopes: None };
    let r = request(Setting::On, local, own(None));
    assert_eq!(step(&r).0, Action::Carry);
}

#[test]
fn an_offline_mac_keeps_what_is_there() {
    let r = request(Setting::On, Local::Unreachable, own(Some(record("octo", FP))));
    assert_eq!(step(&r), (Action::None, State::Unverified, When::Now));
    let r = request(Setting::On, Local::NoGh, own(Some(record("octo", FP))));
    assert_eq!(step(&r), (Action::None, State::Unverified, When::Now));
}

#[test]
fn no_gh_here_says_how_to_sign_in() {
    let r = request(Setting::On, Local::NoGh, own(None));
    assert_eq!(step(&r), (Action::None, State::NoGhLogin, When::Now));
    assert_eq!(State::NoGhLogin.next_step(), Some("Run gh auth login on this Mac"));
}

#[test]
fn a_sleeping_machine_gets_it_when_it_wakes() {
    let mut m = own(None);
    m.awake = false;
    let r = request(Setting::On, valid("octo", FP), m);
    assert_eq!(step(&r), (Action::Carry, State::WaitingForMachine, When::Awake));
}

#[test]
fn a_team_machine_never_gets_a_login_and_loses_one_it_holds() {
    let mut m = own(None);
    m.kind = MachineKind::TeamShared;
    let r = request(Setting::On, valid("octo", FP), m.clone());
    assert_eq!(step(&r), (Action::None, State::SharedMachine, When::Now));
    m.holds = Some(true);
    let r = request(Setting::On, valid("octo", FP), m);
    assert_eq!(step(&r), (Action::Forget, State::SharedMachine, When::Now));
}

#[test]
fn a_fork_holding_a_login_never_carried_there_is_replaced_or_forgotten() {
    let mut m = own(None);
    m.holds = Some(true);
    let r = request(Setting::On, valid("octo", FP), m.clone());
    assert_eq!(step(&r).0, Action::Carry);
    let r = request(Setting::Off, valid("octo", FP), m);
    assert_eq!(step(&r), (Action::Forget, State::Forgetting, When::Now));
}

#[test]
fn a_wiped_machine_gets_it_again() {
    let mut m = own(Some(record("octo", FP)));
    m.holds = Some(false);
    let r = request(Setting::On, valid("octo", FP), m.clone());
    assert_eq!(step(&r), (Action::Carry, State::Syncing, When::Now));
    let r = request(Setting::Off, valid("octo", FP), m);
    assert_eq!(step(&r), (Action::None, State::Off, When::Now));
}

#[test]
fn flagged_off_by_default() {
    let line = answer_text(false, "{}");
    assert_eq!(line, json!({"ok": false, "error_code": "disabled"}));
}

#[test]
fn the_plan_line_names_each_machine() {
    let text = json!({
        "setting": "on",
        "local": {"kind": "valid", "login": "octo", "fingerprint": FP, "scopes": ["repo", "read:org"]},
        "machines": [
            {"id": "vm_a", "kind": "own"},
            {"id": "vm_b", "kind": "team_shared", "holds": true},
            {"id": "vm_c", "kind": "own", "awake": false},
        ],
    })
    .to_string();
    let line = answer_text(true, &text);
    assert_eq!(
        line,
        json!({"ok": true, "machines": [
            {"id": "vm_a", "action": "carry", "state": "syncing", "when": "now", "label": "Syncing"},
            {"id": "vm_b", "action": "forget", "state": "shared_machine", "when": "now", "label": "Team machine",
             "next_step": "Team machines use the GitHub App"},
            {"id": "vm_c", "action": "carry", "state": "waiting_for_machine", "when": "awake",
             "label": "Waiting for the machine to wake"},
        ]}),
    );
}

#[test]
fn a_bad_request_says_so_and_never_echoes_it() {
    let line = answer_text(true, r#"{"setting": "maybe", "secret": "ghp_x"}"#);
    assert_eq!(line, json!({"ok": false, "error_code": "bad_request"}));
}

#[test]
fn reads_gh_api_answers() {
    let ok = "HTTP/2.0 200 OK\r\nX-Oauth-Scopes: repo, read:org\r\n\r\n{\"login\":\"octo\"}";
    assert_eq!(
        local_from_api(FP.into(), ok),
        Local::Valid {
            login: "octo".into(),
            fingerprint: FP.into(),
            scopes: Some(vec!["repo".into(), "read:org".into()])
        },
    );
    let fine_grained = "HTTP/2.0 200 OK\nX-Oauth-Scopes: \n\n{\"login\":\"octo\"}";
    assert!(matches!(local_from_api(FP.into(), fine_grained), Local::Valid { scopes: None, .. }));
    let revoked = "HTTP/2.0 401 Unauthorized\n\n{\"message\":\"Bad credentials\"}";
    assert_eq!(local_from_api(FP.into(), revoked), Local::Rejected { fingerprint: FP.into() });
    assert_eq!(local_from_api(FP.into(), "HTTP/2.0 502 Bad Gateway\n\n"), Local::Unreachable);
    assert_eq!(local_from_api(FP.into(), ""), Local::Unreachable);
}

#[test]
fn reads_gh_accounts() {
    let out = r#"{"hosts":{"github.com":[{"login":"octo","active":true},{"login":"work","active":false}]}}"#;
    assert_eq!(accounts_from_status(out), Some(vec!["octo".to_owned(), "work".to_owned()]));
    assert_eq!(accounts_from_status("not json"), None);
}

#[test]
fn a_fingerprint_is_short_and_stable() {
    let a = fingerprint("gho_made_up_token_aaaa");
    assert_eq!(a.len(), 16);
    assert_eq!(a, fingerprint("gho_made_up_token_aaaa"));
    assert_ne!(a, fingerprint("gho_made_up_token_bbbb"));
}

#[test]
fn every_state_has_a_short_label_settings_shows() {
    use State::*;
    let states = [
        Off,
        PolicyOff,
        Forgetting,
        NoGhLogin,
        Syncing,
        Synced,
        WaitingForMachine,
        TokenChanged,
        AccountSwitched,
        PinnedAccountGone,
        SignedOutOnMac,
        RejectedOnMac,
        RejectedOnMachine,
        SsoRequired,
        MissingScopes,
        Unverified,
        SharedMachine,
    ];
    let labels: std::collections::HashSet<_> = states.iter().map(|s| s.label()).collect();
    assert_eq!(labels.len(), states.len(), "each state reads differently");
    assert!(states.iter().all(|s| !s.label().is_empty() && s.label().len() <= 40));
}
