use super::*;

const MACHINE: &str = "vm_0123abcd";
const TOKEN: &str = "gho_0123456789abcdef0123456789abcdef0123";

fn valid(login: &str, fingerprint: &str) -> Observed {
    (
        Local::Valid { login: login.into(), fingerprint: fingerprint.into(), scopes: None },
        Some(vec![login.into()]),
        Some(Zeroizing::new(TOKEN.into())),
    )
}

fn record(login: &str, fingerprint: &str) -> Record {
    Record { login: login.into(), fingerprint: fingerprint.into(), carried_at_ms: 1 }
}

fn run(
    setting: Setting,
    shared: bool,
    record: Option<Record>,
    observed: Observed,
) -> Result<Prepared, Value> {
    prepare(true, MACHINE, setting, None, shared, record, |_| observed, 7)
}

#[test]
fn flag_off_refuses_before_reading_gh() {
    assert!(super::super::github_login_sync::is_enabled_value(None));
    assert!(!super::super::github_login_sync::is_enabled_value(Some("0")));
    assert!(!super::super::github_login_sync::is_enabled_value(Some("false")));
    let line = prepare(false, MACHINE, Setting::On, None, false, None, |_| panic!("read gh"), 0)
        .err()
        .unwrap();
    assert_eq!(line["error_code"], "disabled");
}

#[test]
fn a_bad_machine_id_or_pinned_login_is_refused() {
    for (machine, pinned) in [("../x", None), ("", None), (MACHINE, Some("-bad-".to_owned()))] {
        let line = prepare(true, machine, Setting::On, pinned, false, None, |_| panic!(), 0)
            .err()
            .unwrap();
        assert_eq!(line["error_code"], "bad_request", "{machine}");
    }
}

#[test]
fn first_sync_carries_the_token_and_records_its_fingerprint_not_the_token() {
    let prepared = run(Setting::On, false, None, valid("octocat", "f1")).ok().unwrap();
    assert_eq!(prepared.step.action, Action::Carry);
    assert_eq!(prepared.step.state, State::Syncing);
    assert_eq!(prepared.token.as_deref().map(String::as_str), Some(TOKEN));
    assert_eq!(prepared.carried, Some(Record { carried_at_ms: 7, ..record("octocat", "f1") }));
}

#[test]
fn already_synced_answers_without_a_dial() {
    let line = run(Setting::On, false, Some(record("octocat", "f1")), valid("octocat", "f1"))
        .err()
        .unwrap();
    assert_eq!(line["ok"], true);
    assert_eq!(line["action"], "none");
    assert_eq!(line["state"], "synced");
    assert_eq!(line["login"], "octocat");
}

#[test]
fn a_changed_token_or_account_replaces_it() {
    let token = run(Setting::On, false, Some(record("octocat", "f0")), valid("octocat", "f1"));
    assert_eq!(token.ok().unwrap().step.state, State::TokenChanged);
    let account = run(Setting::On, false, Some(record("old", "f1")), valid("octocat", "f1"));
    assert_eq!(account.ok().unwrap().step.state, State::AccountSwitched);
}

#[test]
fn setting_off_forgets_what_was_carried_without_reading_gh() {
    let prepared = prepare(
        true,
        MACHINE,
        Setting::Off,
        None,
        false,
        Some(record("octocat", "f1")),
        |_| panic!("read gh"),
        0,
    )
    .ok()
    .unwrap();
    assert_eq!(prepared.step.action, Action::Forget);
    assert!(prepared.token.is_none());
}

#[test]
fn setting_off_with_nothing_carried_answers_off_with_its_next_step() {
    let line =
        prepare(true, MACHINE, Setting::Off, None, false, None, |_| panic!(), 0).err().unwrap();
    assert_eq!(line["state"], "off");
    assert_eq!(line["carry"], "off");
    assert!(line["next_step"].as_str().is_some());
}

#[test]
fn signed_out_on_this_mac_forgets() {
    let observed = (Local::SignedOut, None, None);
    let prepared = run(Setting::On, false, Some(record("octocat", "f1")), observed);
    assert_eq!(prepared.ok().unwrap().step.state, State::SignedOutOnMac);
}

#[test]
fn an_unreachable_github_keeps_what_is_there() {
    let observed = (Local::Unreachable, None, None);
    let line = run(Setting::On, false, Some(record("octocat", "f1")), observed).err().unwrap();
    assert_eq!(line["action"], "none");
    assert_eq!(line["state"], "unverified");
}

#[test]
fn a_shared_machine_never_gets_a_login() {
    let line = run(Setting::On, true, None, valid("octocat", "f1")).err().unwrap();
    assert_eq!(line["state"], "shared_machine");
    assert_eq!((&line["ok"], &line["error_code"]), (&json!(false), &json!("shared_machine")));
    let held = run(Setting::On, true, Some(record("octocat", "f1")), valid("octocat", "f1"));
    assert_eq!(held.ok().unwrap().step.action, Action::Forget);
}

#[test]
fn a_record_is_written_on_yes_removed_on_forget_and_kept_on_failure() {
    let dir = tempfile::tempdir().unwrap();
    let carried = run(Setting::On, false, None, valid("octocat", "f1")).ok().unwrap();
    let refused = finish(
        Some(dir.path()),
        MACHINE,
        &carried.step,
        carried.carried.clone(),
        json!({"ok": false, "error_code": "transport"}),
    );
    assert_eq!(refused["state"], "syncing");
    assert_eq!(load_record(Some(dir.path()), MACHINE), None);
    let line = finish(
        Some(dir.path()),
        MACHINE,
        &carried.step,
        carried.carried.clone(),
        json!({"ok": true, "login": "octocat"}),
    );
    assert_eq!(line["action"], "carry");
    assert_eq!(load_record(Some(dir.path()), MACHINE), carried.carried);
    let text = std::fs::read_to_string(dir.path().join(format!("{MACHINE}.json"))).unwrap();
    assert!(!text.contains(TOKEN));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let mode = std::fs::metadata(dir.path().join(format!("{MACHINE}.json")))
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o600);
    }
    let forget =
        run(Setting::Off, false, carried.carried.clone(), (Local::NoGh, None, None)).ok().unwrap();
    let line = finish(Some(dir.path()), MACHINE, &forget.step, None, json!({"ok": true}));
    assert_eq!(line["carry"], "forgotten");
    assert_eq!(load_record(Some(dir.path()), MACHINE), None);
}

#[test]
fn nothing_to_carry_on_this_mac_reads_as_no_login() {
    let line = run(Setting::On, false, None, (Local::NoGh, None, None)).err().unwrap();
    assert_eq!((&line["ok"], &line["error_code"]), (&json!(false), &json!("no_gh_login")));
}

#[test]
fn a_teammates_machine_by_the_grant_forgets_instead_of_carrying() {
    use super::super::contract::Vmk;
    // The app said nothing (`shared` false); the grant says `team`.
    let planned = run(Setting::On, false, None, valid("octocat", "f1")).ok().unwrap();
    assert_eq!(planned.step.action, Action::Carry);
    let after = for_role(planned, Some(Vmk::Team));
    assert_eq!((after.step.action, after.step.state), (Action::Forget, State::SharedMachine));
    assert!(after.token.is_none(), "the token is never sealed to a teammate's machine");
    assert!(after.login.is_none() && after.carried.is_none());
    // Forgotten on yes: the record goes, and the app reads `forgotten` with the state.
    let dir = tempfile::tempdir().unwrap();
    store_record(dir.path(), MACHINE, Some(&record("octocat", "f1"))).unwrap();
    let line = finish(Some(dir.path()), MACHINE, &after.step, after.carried, json!({"ok": true}));
    assert_eq!(load_record(Some(dir.path()), MACHINE), None);
    assert_eq!((&line["carry"], &line["state"]), (&json!("forgotten"), &json!("shared_machine")));
    assert_eq!(line["next_step"], "Team machines use the GitHub App");
}

#[test]
fn the_owner_or_no_claim_keeps_the_planned_step() {
    use super::super::contract::Vmk;
    for vmk in [Some(Vmk::Owner), None] {
        let planned = run(Setting::On, false, None, valid("octocat", "f1")).ok().unwrap();
        let after = for_role(planned, vmk);
        assert_eq!((after.step.action, after.step.state), (Action::Carry, State::Syncing));
        assert_eq!(after.token.as_deref().map(String::as_str), Some(TOKEN));
    }
    // A forget stays a forget (setting off), whatever the role.
    let off = run(Setting::Off, false, Some(record("octocat", "f1")), valid("octocat", "f1"));
    let after = for_role(off.ok().unwrap(), Some(Vmk::Team));
    assert_eq!(after.step.action, Action::Forget);
}
