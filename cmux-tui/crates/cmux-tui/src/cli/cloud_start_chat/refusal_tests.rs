//! refusal.rs: an app refusal for an unknown machine is checked against the loaded list before it is believed.

use serde_json::{Value, json};

use super::super::refusal::machine_unknown;
use super::*;

/// An exec the app refuses for an unknown machine right after it launched is checked against its machine list before
/// it is believed (2026-11-29: a controller Mac's NIGHTLY relaunched 06:09:31Z, a lane's send at 06:09:38Z answered
/// "No Cloud machine has the id vm_8608…", and that machine was listed running at 06:26Z). A list not loaded yet is
/// waited on and the exec asked again once the list has the machine; a loaded list without it is
/// `cloud.machine.gone`; a list that never loads keeps the refusal, marked unread.
#[test]
fn an_exec_refused_for_an_unknown_machine_is_checked_against_the_loaded_list() {
    let unknown = || Ran {
        code: 1,
        stdout: String::new(),
        stderr: json!({"code": "unavailable", "data": {"action": "cloudExec"},
                       "message": "cloudExec unavailable: No Cloud machine has the id vm-1."})
        .to_string(),
    };
    let unloaded = || ok(json!({"loaded": false, "account": {"signed_in": true}, "machines": []}));
    let with = |ids: &[&str]| {
        let rows: Vec<Value> =
            ids.iter().map(|id| json!({"machine_id": id, "title": id})).collect();
        ok(json!({"loaded": true, "account": {"signed_in": true}, "machines": rows}))
    };

    // Just launched: the list loads, has the machine, and the exec asked again runs.
    let mut fake = Fake::new(vec![unknown(), unloaded(), with(&["vm-1"]), exec_out("hi\n")]);
    assert_eq!(exec(&mut fake, "vm-1", "echo hi"), Ok("hi\n".to_owned()), "{:?}", fake.ran);
    assert_eq!(fake.ran.iter().filter(|r| r[1] == "exec").count(), 2, "{:?}", fake.ran);

    // Really gone: a loaded list without it says so, typed; nothing is asked again.
    let mut fake = Fake::new(vec![unknown(), with(&["vm-2"])]);
    let gone = exec(&mut fake, "vm-1", "echo hi").unwrap_err();
    assert_eq!(gone["code"], "cloud.machine.gone", "{gone}");
    assert_eq!(gone["confirmed_by"], "list");
    assert_eq!(fake.ran.len(), 2);

    // A list that never loads: the app's refusal, marked unread, never `gone`.
    let mut answers = vec![unknown()];
    answers.extend(std::iter::repeat_with(unloaded).take(40));
    let mut fake = Fake::new(answers);
    let unread = exec(&mut fake, "vm-1", "echo hi").unwrap_err();
    assert_eq!(unread["list_unread"], true, "{unread}");
    assert_ne!(unread["code"], "cloud.machine.gone");

    // Still refused while the list keeps the machine: asked at most UNKNOWN_AGAIN_TRIES more times, then the refusal.
    let mut answers = vec![unknown()];
    for _ in 0..3 {
        answers.push(with(&["vm-1"]));
        answers.push(unknown());
    }
    let mut fake = Fake::new(answers);
    assert!(machine_unknown(&exec(&mut fake, "vm-1", "echo hi").unwrap_err()));
    assert_eq!(fake.ran.iter().filter(|r| r[1] == "exec").count(), 4, "{:?}", fake.ran);
}
