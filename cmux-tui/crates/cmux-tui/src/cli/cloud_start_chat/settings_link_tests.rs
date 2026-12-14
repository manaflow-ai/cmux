//! `--effort` and `--mode` on a Cloud start ride the machine's link with the first prompt (one round trip in the
//! app's held link) instead of their own `cloud exec` before it (1.5 to 7.7 s measured); the exec sets them only
//! when the link does not. And a machine list the caller just read is the start's own first read. A child of
//! `tests`, so its fakes and helpers are in scope.

use super::*;

const SEND_OK: &str = "@@history\n{\"turns\":[]}\n@@send\ndelivery-1\n@@exit 0\n";

fn link_sends(fake: &Fake) -> Vec<&Value> {
    fake.called.iter().filter(|(name, _)| name == "send_link").map(|(_, sent)| sent).collect()
}

/// The settings and the prompt go in one link round trip, mode then effort before the prompt, and no exec runs.
#[test]
fn effort_and_mode_go_with_the_prompt_over_the_link_with_no_exec() {
    let mut fake = Fake::new(vec![signed_in(), started_with_surface()]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Ok(json!({"prompt_id": "p"})));
    let asked = request(&["--effort", "low", "--mode", "plan", "-p", "1+1?"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(
        (answer["sent"].as_bool(), answer["send_route"].as_str()),
        (Some(true), Some("link"))
    );
    assert_eq!(answer["settings_route"], "link");
    assert_eq!(fake.ran.len(), 2, "no cloud exec: {:?}", fake.ran);
    let sends = link_sends(&fake);
    assert_eq!(sends.len(), 1, "one round trip: {sends:?}");
    assert_eq!(sends[0]["text"], "1+1?");
    assert_eq!(
        sends[0]["settings"],
        json!([
            {"id": "set-mode", "cmd": "agent-session-set-mode", "surface": 7, "mode_id": "plan"},
            {"id": "set-effort", "cmd": "agent-session-set-config", "surface": 7,
             "config_id": "effort", "value": "low"},
        ])
    );
}

/// A link that did not take the prompt (no capability, a refusal) may not have taken a setting either: the exec
/// sets them, then the exec sends, so the prompt never runs at the wrong effort.
#[test]
fn a_link_that_refuses_sets_the_effort_by_exec_before_the_exec_send() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@set\nok\n@@exit 0\n"),
        exec_out(SEND_OK),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Err(link_wait::SendFailure::NotSent("set-effort refused".into())));
    let asked = request(&["--effort", "low", "-p", "1+1?"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["settings_route"], "exec");
    assert_eq!(fake.ran.len(), 4, "{:?}", fake.ran);
    assert!(fake.ran[2][5].contains("acp session set sess-1 effort=low"), "{:?}", fake.ran[2]);
    assert!(fake.ran[3][5].contains("acp send --no-wait sess-1 -"), "{:?}", fake.ran[3]);
    assert_eq!(link_sends(&fake).len(), 1, "the link is not asked again for the settings");
}

/// A refusal of the exec's settings after the link fell through: nothing is sent.
#[test]
fn an_effort_both_routes_refuse_sends_nothing() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@set\nError: unknown value turbo for effort\n@@exit 1\n"),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Err(link_wait::SendFailure::NotSent("set-effort refused".into())));
    let asked = request(&["--effort", "turbo", "-p", "1+1?"]);
    let Outcome::Failed { error, .. } = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(error["code"], "chat.settings_refused");
    assert_eq!(fake.ran.len(), 3, "no send: {:?}", fake.ran);
}

/// The prompt frame went (so every setting was taken) and no answer came; the chat has no turn, so the exec sends
/// the prompt once, with no second settings exec.
#[test]
fn an_unanswered_link_prompt_had_its_settings_taken() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@history\n{\"turns\":[]}\n"),
        exec_out(SEND_OK),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Err(link_wait::SendFailure::Unsure("Timeout".into())));
    let asked = request(&["--effort", "low", "-p", "1+1?"]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["settings_route"], "link");
    assert_eq!(fake.ran.len(), 4, "{:?}", fake.ran);
    assert!(
        fake.ran.iter().all(|step| !step.join(" ").contains("acp session set")),
        "{:?}",
        fake.ran
    );
}

/// A prompt too long for the link: the settings still go over it, alone, and the prompt goes by exec after them.
#[test]
fn a_long_prompt_sets_the_effort_over_the_link_then_sends_by_exec() {
    let long = "x".repeat(link_wait::PROMPT_BYTES + 1);
    let upload = exec_out(&format!("@@size {}\n", long.len()));
    let mut fake = Fake::new(vec![signed_in(), started_with_surface(), upload, exec_out(SEND_OK)]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Ok(Value::Null));
    let asked = request(&["--effort", "high", "-p", long.as_str()]);
    let Outcome::Done(answer) = run(&mut fake, &asked) else { panic!("{:?}", fake.ran) };
    assert_eq!(answer["settings_route"], "link");
    let sends = link_sends(&fake);
    assert_eq!((sends.len(), &sends[0]["text"]), (1, &Value::Null), "{sends:?}");
    // The upload of the long prompt, then its send; no settings exec.
    assert_eq!(fake.ran.len(), 4, "{:?}", fake.ran);
    assert!(fake.ran[3][5].contains("acp send --no-wait sess-1 -"), "{:?}", fake.ran[3]);
    assert!(
        fake.ran.iter().all(|step| !step.join(" ").contains("acp session set")),
        "{:?}",
        fake.ran
    );
}

/// With no prompt the settings go over the link alone.
#[test]
fn no_prompt_sets_the_effort_over_the_link() {
    let mut fake = Fake::new(vec![
        signed_in(),
        started_with_surface(),
        exec_out("@@cwd\n[{\"sessionId\":\"sess-1\",\"cwd\":\"/home/cmux/w\"}]\n"),
    ]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Ok(Value::Null));
    let Outcome::Done(answer) = run(&mut fake, &request(&["--effort", "low"])) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(
        (answer["sent"].as_bool(), answer["settings_route"].as_str()),
        (Some(false), Some("link"))
    );
    assert!(
        fake.ran.iter().all(|step| !step.join(" ").contains("acp session set")),
        "{:?}",
        fake.ran
    );
    assert_eq!(link_sends(&fake)[0]["settings"][0]["value"], "low");
}

/// No effort or mode: the link carries only the prompt, and nothing names a settings route.
#[test]
fn no_settings_send_only_the_prompt() {
    let mut fake = Fake::new(vec![signed_in(), started_with_surface()]);
    fake.stream = Some(Ok(json!({"socket": "/tmp/link.sock"})));
    fake.link_sends.push_back(Ok(json!({"prompt_id": "p"})));
    let Outcome::Done(answer) = run(&mut fake, &request(&["-p", "go"])) else { panic!() };
    assert_eq!(answer.get("settings_route"), None);
    assert_eq!(link_sends(&fake)[0]["settings"], json!([]));
}

/// A list read within [`LIST_REUSE`] stands for the app's list; one start takes it once.
#[test]
fn a_list_just_read_answers_once_for_the_start_and_goes_stale() {
    let at = Instant::now();
    let listed = signed_in();
    let mut kept = Some((at, listed.clone()));
    assert_eq!(
        recent_list(&mut kept, at + Duration::from_millis(500), false),
        Some(listed.clone())
    );
    assert!(kept.is_some(), "a peek leaves it");
    assert_eq!(recent_list(&mut kept, at + LIST_REUSE, false), None, "stale");
    assert_eq!(recent_list(&mut kept, at + Duration::from_millis(900), true), Some(listed));
    assert_eq!(recent_list(&mut kept, at + Duration::from_millis(901), true), None, "taken");
}

/// The real runner answers its first `cloud list-machines` from the list it was given, with no child, and only
/// that one; any other step still runs.
#[test]
fn the_runner_answers_its_first_list_from_the_list_it_was_given() {
    let listed = signed_in();
    let mut runner = SelfRunner::new(&GlobalArgs::default()).listed(Some(listed.clone()));
    let list = strings(&["cloud", "list-machines", "--json"]);
    assert_eq!(runner.cmux(&list), listed);
    assert!(runner.listed.is_none(), "answered once");
}
