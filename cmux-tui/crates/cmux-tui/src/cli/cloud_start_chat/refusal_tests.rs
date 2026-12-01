//! refusal.rs: an app refusal for an unknown machine is checked against the loaded list before it is believed,
//! and only the machine's own Cloud API record makes it gone.

use serde_json::{Value, json};

use super::super::refusal::machine_unknown;
use super::*;

/// The app's refusal for a machine id its list does not hold, with no record answer.
fn unknown() -> Ran {
    Ran {
        code: 1,
        stdout: String::new(),
        stderr: json!({"code": "unavailable", "data": {"action": "cloudExec"},
                       "message": "cloudExec unavailable: No Cloud machine has the id vm-1."})
        .to_string(),
    }
}

/// The app's refusal after the machine's Cloud API record said `status` (not found or destroyed).
fn record_says(status: &str) -> Ran {
    Ran {
        code: 1,
        stdout: String::new(),
        stderr: json!({"code": "not_found",
                       "data": {"action": "cloudExec", "confirmed_by": "cloud_api", "record_status": status},
                       "message": "No Cloud machine has the id vm-1."})
        .to_string(),
    }
}

fn unloaded() -> Ran {
    ok(json!({"loaded": false, "account": {"signed_in": true}, "machines": []}))
}

fn with(rows: &[(&str, &str)]) -> Ran {
    let rows: Vec<Value> = rows
        .iter()
        .map(|(id, status)| json!({"machine_id": id, "title": id, "status": status}))
        .collect();
    ok(json!({"loaded": true, "account": {"signed_in": true}, "machines": rows}))
}

/// An exec the app refuses for an unknown machine right after it launched is checked against its machine list before
/// it is believed (2026-11-29: a controller Mac's NIGHTLY relaunched 06:09:31Z, a lane's send at 06:09:38Z answered
/// "No Cloud machine has the id vm_8608…", and that machine was listed running at 06:26Z): a list not loaded yet is
/// waited on and the exec asked again once the list has the machine.
#[test]
fn an_exec_refused_just_after_launch_runs_once_the_list_has_the_machine() {
    let mut fake =
        Fake::new(vec![unknown(), unloaded(), with(&[("vm-1", "running")]), exec_out("hi\n")]);
    assert_eq!(exec(&mut fake, "vm-1", "echo hi"), Ok("hi\n".to_owned()), "{:?}", fake.ran);
    assert_eq!(fake.ran.iter().filter(|r| r[1] == "exec").count(), 2, "{:?}", fake.ran);
}

/// Gone only on the record: a refusal the Cloud API record confirmed is `cloud.machine.gone`, by `cloud_api`, with
/// the record's status in its words; no list is read and nothing is asked again.
#[test]
fn a_refusal_the_cloud_record_confirmed_is_gone_with_the_record_status() {
    for status in ["not_found", "destroyed"] {
        let mut fake = Fake::new(vec![record_says(status)]);
        let gone = exec(&mut fake, "vm-1", "echo hi").unwrap_err();
        assert_eq!(gone["code"], "cloud.machine.gone", "{gone}");
        assert_eq!(gone["confirmed_by"], "cloud_api", "{gone}");
        assert_eq!(gone["record_status"], status, "{gone}");
        assert_eq!(
            gone["message"],
            format!("no Cloud machine vm-1: its Cloud record says {status}"),
            "{gone}"
        );
        assert_eq!(fake.ran.len(), 1, "{:?}", fake.ran);
    }
}

/// A list miss with no record answer is not gone (a list read during a backend blip leaves running machines out):
/// it is `cloud.machine.unconfirmed`, retryable, and says the record is unknown; nothing is asked again.
#[test]
fn a_list_miss_without_a_record_is_retryable_and_never_gone() {
    let mut fake = Fake::new(vec![unknown(), with(&[("vm-2", "running")])]);
    let miss = exec(&mut fake, "vm-1", "echo hi").unwrap_err();
    assert_eq!(miss["code"], "cloud.machine.unconfirmed", "{miss}");
    assert_eq!(miss["retryable"], true, "{miss}");
    assert_eq!(miss["record_status"], "unknown", "{miss}");
    assert_eq!(
        miss["message"], "the app could not find machine vm-1; its Cloud record says unknown",
        "{miss}"
    );
    assert!(miss.get("confirmed_by").is_none(), "{miss}");
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
}

/// A list that never loads keeps the app's refusal, marked unread, never gone.
#[test]
fn a_list_that_never_loads_keeps_the_refusal_marked_unread() {
    let mut answers = vec![unknown()];
    answers.extend(std::iter::repeat_with(unloaded).take(40));
    let mut fake = Fake::new(answers);
    let unread = exec(&mut fake, "vm-1", "echo hi").unwrap_err();
    assert_eq!(unread["list_unread"], true, "{unread}");
    assert_ne!(unread["code"], "cloud.machine.gone");
    assert!(machine_unknown(&unread), "{unread}");
}

/// A machine the list holds whose exec is still refused is asked at most UNKNOWN_AGAIN_TRIES more times, then
/// reported as listed with its status but not answering exec: retryable, never gone.
#[test]
fn a_listed_machine_that_keeps_refusing_exec_does_not_answer_exec() {
    let mut answers = vec![unknown()];
    for _ in 0..3 {
        answers.push(with(&[("vm-1", "running")]));
        answers.push(unknown());
    }
    let mut fake = Fake::new(answers);
    let dumb = exec(&mut fake, "vm-1", "echo hi").unwrap_err();
    assert_eq!(dumb["code"], "cloud.machine.not_answering", "{dumb}");
    assert_eq!(dumb["record_status"], "running", "{dumb}");
    assert_eq!(dumb["retryable"], true, "{dumb}");
    assert_eq!(
        dumb["message"], "machine vm-1 is listed running but it does not answer exec",
        "{dumb}"
    );
    assert_eq!(fake.ran.iter().filter(|r| r[1] == "exec").count(), 4, "{:?}", fake.ran);
}

/// A retried exec whose refusal the record confirmed ends the tries as gone, by `cloud_api`.
#[test]
fn a_retry_the_cloud_record_confirmed_is_gone() {
    let mut fake =
        Fake::new(vec![unknown(), with(&[("vm-1", "running")]), record_says("destroyed")]);
    let gone = exec(&mut fake, "vm-1", "echo hi").unwrap_err();
    assert_eq!(gone["code"], "cloud.machine.gone", "{gone}");
    assert_eq!(gone["confirmed_by"], "cloud_api", "{gone}");
    assert_eq!(gone["record_status"], "destroyed", "{gone}");
    assert_eq!(fake.ran.len(), 3, "{:?}", fake.ran);
}
