use super::*;

fn valid(login: &str, fingerprint: &str) -> Local {
    Local::Valid { login: login.into(), fingerprint: fingerprint.into(), scopes: None }
}

fn record(login: &str, fingerprint: &str) -> Record {
    Record { login: login.into(), fingerprint: fingerprint.into(), carried_at_ms: 1 }
}

fn request(setting: Setting) -> StatusRequest {
    StatusRequest { setting, pinned_login: None, reach: HashMap::new() }
}

fn carried(records: &[(&str, Record)], forgotten: bool) -> Carried {
    Carried {
        records: records.iter().map(|(id, r)| ((*id).to_owned(), r.clone())).collect(),
        forgotten,
    }
}

fn state(line: &Value) -> &str {
    line["state"].as_str().unwrap()
}

#[test]
fn flag_off_refuses_before_reading_gh() {
    let line = answer_text(false, r#"{"setting":"on"}"#, &Carried::default(), |_| panic!("gh"));
    assert_eq!(line, json!({"ok": false, "error_code": "disabled"}));
}

#[test]
fn a_bad_request_or_pinned_login_is_refused() {
    for text in ["", "{}", r#"{"setting":"maybe"}"#, r#"{"setting":"on","pinned_login":"-x-"}"#] {
        let line = answer_text(true, text, &Carried::default(), |_| panic!("gh"));
        assert_eq!(line["error_code"], "bad_request", "{text}");
    }
}

#[test]
fn off_with_nothing_carried_is_off() {
    let line = answer_text(true, r#"{"setting":"off"}"#, &Carried::default(), |_| panic!("gh"));
    assert_eq!(state(&line), "off");
    assert_eq!(line["machines"], 0);
    // The toggle beside the line is the step.
    assert!(line.get("next_step").is_none());
}

#[test]
fn off_with_a_machine_still_holding_it_is_forgetting() {
    let held = carried(&[("vm_a", record("octocat", "f1"))], false);
    let line = answer_text(true, r#"{"setting":"off"}"#, &held, |_| panic!("gh"));
    assert_eq!(state(&line), "forgetting");
    assert_eq!(line["machines"], 1);
    assert_eq!(line["login"], "octocat");
}

#[test]
fn off_after_every_login_was_removed_is_forgotten() {
    let gone = carried(&[], true);
    let line = answer_text(true, r#"{"setting":"off"}"#, &gone, |_| panic!("gh"));
    assert_eq!(state(&line), "forgotten");
    // Turned on again, the mark no longer speaks: the next start carries.
    let line = summarize(&request(Setting::On), valid("octocat", "f1"), None, &gone);
    assert_eq!(state(&line), "ready");
}

#[test]
fn policy_off_reads_as_policy_off() {
    let line = answer_text(true, r#"{"setting":"policy_off"}"#, &Carried::default(), |_| panic!());
    assert_eq!(state(&line), "policy_off");
}

#[test]
fn on_with_nothing_carried_yet_is_ready() {
    let line = summarize(&request(Setting::On), valid("octocat", "f1"), None, &Carried::default());
    assert_eq!(state(&line), "ready");
    assert_eq!(line["login"], "octocat");
    assert!(line.get("next_step").is_none());
}

#[test]
fn carried_and_unchanged_is_carried() {
    let held =
        carried(&[("vm_a", record("octocat", "f1")), ("vm_b", record("octocat", "f1"))], false);
    let line = summarize(&request(Setting::On), valid("octocat", "f1"), None, &held);
    assert_eq!(state(&line), "carried");
    assert_eq!(line["machines"], 2);
}

#[test]
fn a_new_token_or_account_is_syncing() {
    for local in [valid("octocat", "f2"), valid("hubot", "f1")] {
        let held = carried(&[("vm_a", record("octocat", "f1"))], false);
        let line = summarize(&request(Setting::On), local, None, &held);
        assert_eq!(state(&line), "syncing");
    }
}

#[test]
fn rejected_here_or_on_a_machine_is_rejected_and_wins() {
    let held = carried(&[("vm_a", record("octocat", "f1"))], false);
    let line =
        summarize(&request(Setting::On), Local::Rejected { fingerprint: "f1".into() }, None, &held);
    assert_eq!(state(&line), "rejected");
    assert!(line.get("next_step").is_some());
    let mut on = request(Setting::On);
    on.reach.insert("vm_b".into(), Reach::Rejected);
    let held =
        carried(&[("vm_a", record("octocat", "f1")), ("vm_b", record("octocat", "f1"))], false);
    let line = summarize(&on, Local::Unreachable, None, &held);
    assert_eq!(state(&line), "rejected");
}

#[test]
fn sso_on_one_machine_is_sso_over_carried_elsewhere() {
    let mut on = request(Setting::On);
    on.reach.insert("vm_b".into(), Reach::Sso);
    let held =
        carried(&[("vm_a", record("octocat", "f1")), ("vm_b", record("octocat", "f1"))], false);
    let line = summarize(&on, valid("octocat", "f1"), None, &held);
    assert_eq!(state(&line), "sso");
    assert!(line.get("next_step").is_some());
}

#[test]
fn signed_out_or_no_gh_or_pinned_gone_is_signed_out() {
    let held = carried(&[("vm_a", record("octocat", "f1"))], false);
    let line = summarize(&request(Setting::On), Local::SignedOut, None, &held);
    assert_eq!(state(&line), "signed_out");
    let line = summarize(&request(Setting::On), Local::NoGh, None, &Carried::default());
    assert_eq!(state(&line), "signed_out");
    let mut pinned = request(Setting::On);
    pinned.pinned_login = Some("octocat".into());
    let line = summarize(&pinned, valid("hubot", "f1"), Some(vec!["hubot".into()]), &held);
    assert_eq!(state(&line), "signed_out");
}

#[test]
fn missing_scopes_and_unverified_say_so() {
    let scoped = Local::Valid {
        login: "octocat".into(),
        fingerprint: "f1".into(),
        scopes: Some(vec!["read:org".into()]),
    };
    let line = summarize(&request(Setting::On), scoped, None, &Carried::default());
    assert_eq!(state(&line), "missing_scopes");
    let held = carried(&[("vm_a", record("octocat", "f1"))], false);
    let line = summarize(&request(Setting::On), Local::Unreachable, None, &held);
    assert_eq!(state(&line), "unverified");
}

#[test]
fn records_are_read_and_marks_seen_and_junk_skipped() {
    let dir = tempfile::tempdir().unwrap();
    super::super::github_login_carry::store_record(
        dir.path(),
        "vm_b",
        Some(&record("octocat", "f1")),
    )
    .unwrap();
    super::super::github_login_carry::store_record(
        dir.path(),
        "vm_a",
        Some(&record("octocat", "f1")),
    )
    .unwrap();
    std::fs::write(dir.path().join("junk.json"), "not json").unwrap();
    std::fs::write(dir.path().join(".vm_c.json.tmp"), "{}").unwrap();
    let read = read_carried(Some(dir.path()));
    assert_eq!(
        read.records.iter().map(|(id, _)| id.as_str()).collect::<Vec<_>>(),
        ["vm_a", "vm_b"]
    );
    assert!(!read.forgotten);
    super::super::github_login_carry::store_forgotten(dir.path(), "vm_d", true).unwrap();
    assert!(read_carried(Some(dir.path())).forgotten);
    assert_eq!(read_carried(None), Carried::default());
}
