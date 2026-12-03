//! The refusals of a `cloud exec` that ran nothing on the machine: a machine that does not run (resumed by
//! [`super::exec`]) and a machine id the app does not know, which is checked against the app's loaded machine list
//! before it is believed.

use serde_json::{Value, json};

use super::support::{at, words};
use super::{Deadline, RESUME_PAUSE, Runner, loaded_list, step_result};
use cmux_json::JsonSet as _;

/// Whether a `cloud exec` was refused because the app knows no machine with that id: the app's words ("No Cloud
/// machine has the id vm_…") or the Cloud API's `cloud.machine.not_found`. Nothing ran on the machine.
pub(in crate::cli) fn machine_unknown(error: &Value) -> bool {
    let code = at(error, "code").as_str().unwrap_or_default();
    let message = at(error, "message").as_str().unwrap_or_default();
    code == "cloud.machine.not_found" || message.contains(UNKNOWN_MACHINE_TEXT)
}

/// The app's words for a machine id its list does not hold (cloudExec, cloudKillMachine).
const UNKNOWN_MACHINE_TEXT: &str = "No Cloud machine has the id";

/// How many times an exec refused for an unknown machine is asked again while a loaded list still has the machine.
const UNKNOWN_AGAIN_TRIES: u32 = 3;

/// An exec the app refused for an unknown `machine`, checked against the app's machine list before it is believed.
/// An app that just launched answers from a list it has not loaded yet, and says the same words for a machine that
/// runs: a controller Mac's NIGHTLY relaunched 2026-11-29 06:09:31Z, a lane's `cloud chat send` at 06:09:38Z answered
/// `chat.unreachable` "No Cloud machine has the id vm_86086963864c595d3a68", and that machine was listed running at
/// 06:26Z; its coordinator took the lane for lost and started a second machine for it. So the list is waited on
/// (`loaded_list`, the start's own wait for a list not loaded) and the exec asked again while the machine is listed
/// (nothing ran on it: the refusal came before any command); a loaded list without the machine makes the answer
/// `cloud.machine.gone`, which a caller may believe. A list that never loads keeps the app's refusal, saying so.
///
/// Only the machine's own Cloud API record makes it gone: the app reads it (`cloud.machine.get`) before it refuses,
/// and a record that says not found or destroyed comes back as `data.confirmed_by: "cloud_api"` with
/// `data.record_status`. A list miss alone proves nothing (a list read during a backend blip leaves running machines
/// out), so a loaded list without the machine and no record answer is `cloud.machine.unconfirmed`, retryable, never
/// gone. A machine the list holds whose exec is still refused after the tries is `cloud.machine.not_answering`, with
/// the status the list gives it.
pub(super) fn unknown_machine_again(
    runner: &mut dyn Runner,
    machine: &str,
    args: &[String],
    first: Value,
) -> Result<Value, Value> {
    let list = words(&["cloud", "list-machines", "--json"]);
    let deadline = Deadline(runner.until());
    let mut error = first;
    let mut listed_status = None;
    for _ in 0..UNKNOWN_AGAIN_TRIES {
        if let Some(gone) = record_gone(machine, &error) {
            return Err(gone);
        }
        let Ok(listed) = step_result(&runner.cmux(&list)) else { return Err(error) };
        let listed = loaded_list(runner, listed, deadline);
        if at(&listed, "loaded").as_bool() == Some(false) {
            let message = at(&error, "message").as_str().unwrap_or_default();
            error.set(
                "message",
                json!(format!(
                    "{message} (the app had not loaded its Cloud machines, so the machine may run)"
                )),
            );
            error.set("list_unread", json!(true));
            return Err(error);
        }
        let mut rows = listed.get("machines").and_then(Value::as_array).into_iter().flatten();
        let Some(row) = rows.find(|row| at(row, "machine_id").as_str() == Some(machine)) else {
            let status = app_detail(&error, "record_status").unwrap_or("unknown").to_owned();
            return Err(json!({
                "code": "cloud.machine.unconfirmed",
                "message": format!(
                    "the app could not find machine {machine}; its Cloud record says {status}"
                ),
                "machine_id": machine,
                "record_status": status,
                "retryable": true,
                "app": error,
            }));
        };
        listed_status = Some(at(row, "status").as_str().unwrap_or("unknown").to_owned());
        if runner.until().is_some_and(|until| runner.now() + RESUME_PAUSE >= until) {
            break;
        }
        runner.pause(RESUME_PAUSE);
        match step_result(&runner.cmux(args)) {
            Err(again) if machine_unknown(&again) => error = again,
            other => return other,
        }
    }
    if let Some(gone) = record_gone(machine, &error) {
        return Err(gone);
    }
    let Some(status) = listed_status else { return Err(error) };
    Err(json!({
        "code": "cloud.machine.not_answering",
        "message": format!("machine {machine} is listed {status} but it does not answer exec"),
        "machine_id": machine,
        "record_status": status,
        "retryable": true,
        "app": error,
    }))
}

/// A field of the app's refusal: its `data` (where `ControlError` puts an action's details) or the top level.
fn app_detail<'a>(error: &'a Value, key: &str) -> Option<&'a str> {
    at(at(error, "data"), key).as_str().or_else(|| at(error, key).as_str())
}

/// `cloud.machine.gone` when the app's refusal was confirmed by the machine's Cloud API record
/// (`confirmed_by: "cloud_api"`), with the record's status in the words; `None` for any other refusal.
fn record_gone(machine: &str, error: &Value) -> Option<Value> {
    if app_detail(error, "confirmed_by") != Some("cloud_api") {
        return None;
    }
    let status = app_detail(error, "record_status").unwrap_or("not_found");
    Some(json!({
        "code": "cloud.machine.gone",
        "message": format!("no Cloud machine {machine}: its Cloud record says {status}"),
        "machine_id": machine,
        "confirmed_by": "cloud_api",
        "record_status": status,
        "app": error,
    }))
}

/// Whether a `cloud exec` was refused because its machine is paused or stopped: the Cloud API's codes, or the app's
/// text for them (the app reports a Cloud API error as `daemon_error` with the person's words, `CloudStrings`).
pub(in crate::cli) fn machine_not_running(error: &Value) -> bool {
    let code = at(error, "code").as_str().unwrap_or_default();
    let message = at(error, "message").as_str().unwrap_or_default().to_lowercase();
    matches!(code, "vm_not_running" | "cloud.machine.not_running" | "cloud.machine.paused")
        || NOT_RUNNING_TEXT.iter().any(|text| message.contains(text))
}

/// The words of a refusal for a machine that does not run, from the Cloud API and the app.
const NOT_RUNNING_TEXT: [&str; 4] =
    ["machine is not running", "machine is paused", "machine is stopped", "start it first"];
