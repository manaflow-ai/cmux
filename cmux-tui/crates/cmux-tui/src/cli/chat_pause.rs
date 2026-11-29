//! `cmux chat pause|resume [SESSION]`: pause or resume the Cloud machine that runs a chat (Leo's
//! AutoCloud journey: "pick AutoCloud, prompt, reply, pause/resume, toggle off to this Mac and
//! back on").
//!
//! A Cloud or AutoCloud chat's row names the machine that holds it (`autoSession.machine`, acpmux
//! `auto_session/record.rs`), read with `acpmux session info SESSION --fields autoSession`. The
//! verb runs `cmux vm pause|resume MACHINE --json` on it, so a chat's machine pauses and resumes
//! exactly as `cmux vm` does it. A chat that no Cloud machine holds (Local, or AutoCloud while
//! this Mac runs it) answers `not_on_machine` and changes nothing.

use std::time::Duration;

use cmux_process::Command;
use serde_json::{Value, json};

use super::{UsageError, chat_start::joined, cloud_start_chat, wire};

pub(super) const USAGE: &str = "\
usage: cmux chat pause|resume [SESSION] [--json]

Pauses or resumes the Cloud machine that runs the chat SESSION (with none, the chat this runs
in): the machine its row names (autoSession.machine), as `cmux vm pause|resume MACHINE` does.
A chat no Cloud machine holds (local, or AutoCloud while this Mac runs it) answers
not_on_machine and nothing changes. A message to a paused machine's chat resumes it too.

  cmux chat pause s-1 --json
  cmux chat resume s-1 --json
";

/// Reading the row is one local call.
const READ_DEADLINE: Duration = Duration::from_secs(30);
/// A resume measured about 31 s (docs/findings/cloud-lifecycle-matrix.md): bounded well past it.
const VM_DEADLINE: Duration = Duration::from_secs(5 * 60);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Verb {
    Pause,
    Resume,
}

impl Verb {
    fn parse(word: &str) -> Option<Verb> {
        match word {
            "pause" => Some(Verb::Pause),
            "resume" => Some(Verb::Resume),
            _ => None,
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Verb::Pause => "pause",
            Verb::Resume => "resume",
        }
    }

    /// The answer's `status` once the machine did it.
    fn done(self) -> &'static str {
        match self {
            Verb::Pause => "paused",
            Verb::Resume => "resumed",
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Parsed {
    Help,
    Run { session: String },
}

/// The words after `chat pause|resume`, with `own` the chat this runs in, if any.
pub(super) fn parse_in(words: &[String], own: Option<String>) -> Result<Parsed, UsageError> {
    let mut session = None;
    for word in words {
        match word.as_str() {
            "--help" | "-h" | "help" => return Ok(Parsed::Help),
            w if w.starts_with('-') => return Err(UsageError(format!("unknown flag {w}"))),
            w if session.is_none() => session = Some(w.to_owned()),
            w => return Err(UsageError(format!("one SESSION only (got {w:?} too)"))),
        }
    }
    let session = session.filter(|s| s != "@").or(own).ok_or_else(|| {
        UsageError("SESSION is required outside a chat (no ACPMUX_SESSION_ID)".to_owned())
    })?;
    Ok(Parsed::Run { session })
}

/// The chat this command runs in, by its id, when it runs in one.
fn own_chat() -> Option<String> {
    std::env::var("ACPMUX_SESSION_ID").ok().filter(|id| !id.trim().is_empty())
}

/// The `autoSession` row in `session info --fields autoSession --json`'s answer, under an
/// envelope or not.
pub(super) fn row_in(answer: &Value) -> Option<&Value> {
    [answer, &answer["result"], &answer["data"]]
        .into_iter()
        .find_map(|v| v.get("autoSession").filter(|row| row.is_object()))
        .or_else(|| answer.get("mode").is_some().then_some(answer))
}

/// The Cloud machine a chat's row says holds it; otherwise the `not_on_machine` answer.
pub(super) fn machine_of(session: &str, row: &Value) -> Result<String, Value> {
    let auto = row["auto"].as_bool().unwrap_or(false);
    if let Some(machine) = row["machine"].as_str().filter(|m| auto && !m.is_empty()) {
        return Ok(machine.to_owned());
    }
    let mode = row["mode"].as_str().unwrap_or("local");
    let state = row["state"].as_str().unwrap_or("local");
    let why = if !auto {
        "the chat is local: it runs on this Mac, on no Cloud machine".to_owned()
    } else if row["here"].as_bool().unwrap_or(false) {
        format!("AutoCloud ({mode}) runs the chat on this Mac now, on no Cloud machine")
    } else {
        format!(
            "no Cloud machine holds the chat yet (state {state}); read it again once it is on one"
        )
    };
    Err(json!({
        "status": "not_on_machine",
        "session_id": session,
        "mode": mode,
        "state": state,
        "here": row["here"],
        "why": why,
    }))
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, command) = super::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command.as_slice() else { return None };
    let verb = Verb::parse(verb).filter(|_| scope == "chat")?;
    let words = cloud_start_chat::lift_output_of(rest, &mut global.output, &[]);
    let session = match parse_in(&words, own_chat()) {
        Ok(Parsed::Help) => {
            print!("{USAGE}");
            return Some(0);
        }
        Ok(Parsed::Run { session }) => session,
        Err(error) => {
            return Some(super::app::failure(
                "usage.invalid",
                &format!("cmux: {}\n{USAGE}", error.0),
                global.output,
                2,
            ));
        }
    };
    let executable = match std::env::current_exe() {
        Ok(executable) => executable,
        Err(error) => {
            return Some(wire::print_local_error(
                &json!({"code":"acpmux.unreachable","message":format!("cannot find cmux: {error}"),"details":{},"retryable":true}),
                global.output,
                3,
            ));
        }
    };
    let read = ["session", "info", session.as_str(), "--fields", "autoSession", "--json"];
    // The app's acpmux, where the chats it started live, when this shell derives another one.
    let app = super::agents::chat::app_acpmux(&global);
    let mut command = Command::new(&executable);
    command.arg0("cmux");
    let command =
        super::chat_acp::at_app_acpmux(joined::acp_command(command, &read), app.as_deref());
    let answer = match joined::run_acp(command, &read, None, READ_DEADLINE) {
        Ok(answer) => answer,
        Err(error) => return Some(wire::print_local_error(&error, global.output, 1)),
    };
    let Some(row) = row_in(&answer) else {
        return Some(wire::print_local_error(
            &json!({"code":"acpmux.invalid_response","message":format!("cmux acp session info {session} named no autoSession (a daemon older than AutoCloud)"),"details":{"answer":answer},"retryable":false}),
            global.output,
            1,
        ));
    };
    let machine = match machine_of(&session, row) {
        Ok(machine) => machine,
        Err(answer) => {
            wire::print_local_success(&answer, global.output);
            return Some(1);
        }
    };
    let vm = ["vm", verb.as_str(), machine.as_str(), "--json"];
    let mut command = Command::new(&executable);
    command.arg0("cmux").args(vm);
    let command = super::chat_acp::at_app_acpmux(command, app.as_deref());
    match joined::run_acp(command, &vm, None, VM_DEADLINE) {
        Ok(done) => Some(wire::print_local_success(
            &json!({"status": verb.done(), "session_id": session, "machine": machine, "vm": done}),
            global.output,
        )),
        Err(mut error) => {
            if let Some(details) = error.get_mut("details").and_then(Value::as_object_mut) {
                details.insert("session_id".to_owned(), json!(session));
                details.insert("machine".to_owned(), json!(machine));
            }
            Some(wire::print_local_error(&error, global.output, 1))
        }
    }
}

#[cfg(test)]
#[path = "chat_pause_tests.rs"]
mod tests;
