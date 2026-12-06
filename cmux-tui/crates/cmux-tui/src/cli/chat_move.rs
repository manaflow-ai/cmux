//! `cmux chat move SESSION --on local|cloud|auto`: move a chat between Local, Cloud and AutoCloud
//! at any point (Leo, 2026-11-25: "cli stuff/agents being able to toggle to and from and whatever
//! autocloud and such").
//!
//! It runs `acpmux session place SESSION --on PLACE --json` (acpmux `chat_place.rs`), which makes
//! the move one Auto `set`: the store's fenced handoff. From the person's terminal any move goes;
//! from an agent's shell only its own chat: off the Mac while AutoCloud is on, and home to the
//! Mac, also from the Cloud machine it runs on; any other move is asked of the person in cmux
//! ("asked; approve in cmux (ask ID)"; `--wait` waits for their answer, and for the move to land). An agent in a chat has the same move as its `move_chat` tool.

use std::time::Duration;

use cmux_process::Command;

use super::{UsageError, chat_start::joined, cloud_start_chat, wire};

// AutoCloud is behind the `labs.autoCloud` flag (not ready for launch), so the usage names only
// local and cloud. With the flag on, `--on auto` still works; restore these lines when it ships:
//   usage: ... --on local|cloud|auto ...
//   auto    AutoCloud: here while the Mac is up, in the Cloud while it sleeps
pub(super) const USAGE: &str = "\
usage: cmux chat move [SESSION] --on local|cloud [--reason TEXT] [--wait] [--json]

Moves the chat SESSION (with none, the chat this runs in) to where it should run:

  local   this Mac; the Cloud's changes come back into the folder
  cloud   cmux Cloud, staying there when the Mac comes back

From an agent's shell only its own chat moves: back to local, also from the Cloud machine it
runs on; any other move is asked of the person in cmux: the answer is
\"asked; approve in cmux (ask ID)\", and with --wait the move's own answer once they chose.

  cmux chat move --on cloud          # from an agent: its own chat
  cmux chat move s-1 --on cloud
  cmux chat move s-1 --on local --json
";

const TAKES_VALUE: &[&str] = &["--on", "--reason"];

/// The handoff copies the chat and its folder: bounded, not instant.
const MOVE_DEADLINE: Duration = Duration::from_secs(10 * 60);

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Parsed {
    Help,
    Run { session: String, on: String, reason: Option<String>, wait: bool },
}

pub(super) fn parse(words: &[String]) -> Result<Parsed, UsageError> {
    parse_in(words, own_chat())
}

/// [`parse`], with `own` the chat this runs in (`@`), if any.
pub(super) fn parse_in(words: &[String], own: Option<String>) -> Result<Parsed, UsageError> {
    let (mut session, mut on, mut reason, mut wait) = (None, None, None, false);
    let mut it = words.iter();
    while let Some(word) = it.next() {
        match word.as_str() {
            "--help" | "-h" | "help" => return Ok(Parsed::Help),
            "--on" | "--to" => on = it.next().cloned(),
            "--reason" => reason = it.next().cloned(),
            "--wait" => wait = true,
            w if w.starts_with("--on=") => on = Some(w["--on=".len()..].to_owned()),
            w if w.starts_with('-') => return Err(UsageError(format!("unknown flag {w}"))),
            w if session.is_none() => session = Some(w.to_owned()),
            w => return Err(UsageError(format!("one SESSION only (got {w:?} too)"))),
        }
    }
    // An agent's shell names its own chat: `@` is the caller's (`$ACPMUX_SESSION_ID`).
    let session = session.or(own).ok_or_else(|| {
        UsageError("SESSION is required outside a chat (no ACPMUX_SESSION_ID)".to_owned())
    })?;
    let on = on.ok_or_else(|| UsageError("--on local|cloud is required".to_owned()))?;
    if !matches!(
        on.to_ascii_lowercase().as_str(),
        "local"
            | "here"
            | "mac"
            | "laptop"
            | "cloud"
            | "auto"
            | "autocloud"
            | "auto-cloud"
            | "auto_cloud"
    ) {
        return Err(UsageError(format!("--on must be local or cloud (got {on:?})")));
    }
    Ok(Parsed::Run { session, on, reason, wait })
}

/// The chat this command runs in, as `@`, when it runs in one.
fn own_chat() -> Option<String> {
    std::env::var("ACPMUX_SESSION_ID")
        .ok()
        .filter(|id| !id.trim().is_empty())
        .map(|_| "@".to_owned())
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, command) = super::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command.as_slice() else { return None };
    if scope != "chat" || verb != "move" {
        return None;
    }
    let words = cloud_start_chat::lift_output_of(rest, &mut global.output, TAKES_VALUE);
    let (session, on, reason, wait) = match parse(&words) {
        Ok(Parsed::Help) => {
            print!("{USAGE}");
            return Some(0);
        }
        // labs.autoCloud gate (AutoCloud not ready for launch); the daemon refuses it too.
        Ok(Parsed::Run { on, .. }) if is_auto(&on) && !acpmux::placement::labs_auto_cloud_on() => {
            return Some(super::app::failure(
                "autocloud.unavailable",
                &format!("cmux: {}", acpmux::placement::LABS_AUTO_CLOUD_OFF),
                global.output,
                2,
            ));
        }
        Ok(Parsed::Run { session, on, reason, wait }) => (session, on, reason, wait),
        Err(error) => {
            return Some(super::app::failure(
                "usage.invalid",
                &format!("cmux: {}\n{USAGE}", error.0),
                global.output,
                2,
            ));
        }
    };
    Some(run_place(&global, session, on, reason, wait))
}

/// Moves `session` to `on` (`local`, `cloud`, `auto`) through `acpmux session place`, and prints
/// its answer: this command's run, and `cmux move --to cloud|here` on the handoff
/// ([`super::agent_move_handoff`]).
pub(super) fn run_place(
    global: &super::GlobalArgs,
    session: String,
    on: String,
    reason: Option<String>,
    wait: bool,
) -> i32 {
    let to_cloud = goes_off_the_mac(&on);
    let session_arg = session.clone();
    let mut words =
        vec!["session".to_owned(), "place".to_owned(), session, "--on".to_owned(), on.clone()];
    if let Some(reason) = reason {
        words.extend(["--reason".to_owned(), reason]);
    }
    if wait {
        words.push("--wait".to_owned());
    }
    words.push("--json".to_owned());
    let refs: Vec<&str> = words.iter().map(String::as_str).collect();
    let executable = match std::env::current_exe() {
        Ok(executable) => executable,
        Err(error) => {
            return wire::print_local_error(
                &serde_json::json!({"code":"acpmux.unreachable","message":format!("cannot find cmux: {error}"),"details":{},"retryable":true}),
                global.output,
                3,
            );
        }
    };
    let socket = super::agents::chat::app_acpmux(global);
    let place = || {
        let mut command = Command::new(&executable);
        command.arg0("cmux");
        let command = joined::acp_command(command, &refs, socket.as_deref());
        joined::run_acp(command, &refs, None, MOVE_DEADLINE)
    };
    let mut result = place();
    // A move to Cloud with no Cloud machine (`auto.no_machine`): with AutoCloud on, have one the
    // way `cmux setup cloud-machine` does (the person allows it on a card in cmux; it costs
    // money), then move again. Leo, ask-9337ad71cb: "this is ceratinly something we want users
    // and agents to be able to do".
    let missing = matches!(&result, Err(error) if no_machine(error));
    if to_cloud && missing && acpmux::placement::auto_cloud_on() {
        let first = result.as_ref().err().cloned().unwrap_or_default();
        result = match super::setup::cloud_machine_report(global) {
            Ok(report) if machine_ready(&report) => {
                let mut again = place();
                for _ in 1..MACHINE_TRIES {
                    if !matches!(&again, Err(error) if no_machine(error)) {
                        break;
                    }
                    // The store looks for a new machine at most every 10 s (`LOOK_MIN_MS`).
                    std::thread::sleep(MACHINE_LOOK);
                    again = place();
                }
                again
            }
            Ok(report) => Err(needs_machine(&first, report)),
            Err(message) => {
                Err(needs_machine(&first, serde_json::json!({"state":"failed","message":message})))
            }
        };
    }
    // `--wait` waits for the move itself, not only for a person's answer: the store's handoff
    // answers `moving` at once, and the chat lands (or stays) a while later. Leo, on a move that
    // returned `moving` in 1.5 s: "you can just run it on nightly and it's immediately obvious".
    if wait {
        if let Ok(value) = &result {
            if value["status"] == "moving" {
                let id = own_session(&session_arg);
                result = wait_landed(value, &on, MOVE_DEADLINE, MOVE_POLL, || {
                    let words = ["session", "info", id.as_str(), "--json"];
                    let mut command = Command::new(&executable);
                    command.arg0("cmux");
                    let command = joined::acp_command(command, &words, socket.as_deref());
                    joined::run_acp(command, &words, None, INFO_DEADLINE)
                });
            }
        }
    }
    match result {
        // An ask says one line a person reads: where to approve it.
        Ok(value)
            if value["status"] == "asked" && matches!(global.output, super::OutputMode::Human) =>
        {
            println!("{}", value["message"].as_str().unwrap_or("asked; approve in cmux"));
            0
        }
        Ok(value) => wire::print_local_success(&value, global.output),
        Err(error) => wire::print_local_error(&error, global.output, 1),
    }
}

/// How often `--wait` reads the chat while its move runs, and how long one read may take.
const MOVE_POLL: Duration = Duration::from_secs(2);
const INFO_DEADLINE: Duration = Duration::from_secs(30);

/// The chat `--wait` reads: `@` is the chat this command runs in.
fn own_session(session: &str) -> String {
    if session == "@" {
        if let Ok(id) = std::env::var("ACPMUX_SESSION_ID") {
            if !id.trim().is_empty() {
                return id;
            }
        }
    }
    session.to_owned()
}

/// Where a chat stands in one `session info` answer: `None` while its move still runs, else
/// whether it is where the move sent it.
fn settled(info: &serde_json::Value, on: &str) -> Option<bool> {
    let info = info.get("result").unwrap_or(info);
    let auto = &info["autoSession"];
    let moving = &auto["moving"];
    if !(moving.is_null() || moving == false) || !info["moveProgress"].is_null() {
        return None;
    }
    let here = auto["here"].as_bool().unwrap_or(true);
    Some(match on.to_ascii_lowercase().as_str() {
        "cloud" => !here,
        "local" | "here" => here,
        _ => true,
    })
}

/// `--wait` after a `moving` answer: reads the chat every `poll` until its move is over, at most
/// `limit`. A chat that landed answers its last state; one that stayed, or that is still on its
/// way at the limit, is an error that says so.
fn wait_landed(
    first: &serde_json::Value,
    on: &str,
    limit: Duration,
    poll: Duration,
    mut info: impl FnMut() -> Result<serde_json::Value, serde_json::Value>,
) -> Result<serde_json::Value, serde_json::Value> {
    let start = std::time::Instant::now();
    let mut last = first.clone();
    loop {
        if let Ok(now) = info() {
            last = now;
            match settled(&last, on) {
                Some(true) => {
                    let state = last.get("result").unwrap_or(&last);
                    let mut answer = first.clone();
                    answer["status"] = "moved".into();
                    answer["autoSession"] = state["autoSession"].clone();
                    answer["waitedMs"] = (start.elapsed().as_millis() as u64).into();
                    return Ok(answer);
                }
                Some(false) => {
                    return Err(serde_json::json!({
                        "code": "chat_move.not_moved",
                        "message": format!("The chat did not move to {on}: it is still where it was. Its log says why."),
                        "details": {"move": first, "state": last.get("result").unwrap_or(&last)},
                        "retryable": true,
                    }));
                }
                None => {}
            }
        }
        if start.elapsed() + poll > limit {
            return Err(serde_json::json!({
                "code": "chat_move.still_moving",
                "message": format!("The chat is still moving to {on} after {} s.", limit.as_secs()),
                "details": {"move": first, "state": last.get("result").unwrap_or(&last)},
                "retryable": true,
            }));
        }
        std::thread::sleep(poll);
    }
}

/// How many times a move runs once a Cloud machine is there, and the wait between them.
const MACHINE_TRIES: usize = 4;
const MACHINE_LOOK: Duration = Duration::from_secs(11);

/// Whether `on` names AutoCloud.
fn is_auto(on: &str) -> bool {
    matches!(on.to_ascii_lowercase().as_str(), "auto" | "autocloud" | "auto-cloud" | "auto_cloud")
}

/// Whether `on` takes the chat off the Mac (cloud or auto), where it needs a Cloud machine.
fn goes_off_the_mac(on: &str) -> bool {
    matches!(
        on.to_ascii_lowercase().as_str(),
        "cloud" | "auto" | "autocloud" | "auto-cloud" | "auto_cloud"
    )
}

/// Whether the move failed because the person has no Cloud machine (the store's
/// `auto.no_machine`, in the error's data or in acpmux's message that carries it).
fn no_machine(error: &serde_json::Value) -> bool {
    error.to_string().contains("auto.no_machine")
}

/// Whether `cmux setup cloud-machine` left a machine to move to.
fn machine_ready(report: &serde_json::Value) -> bool {
    matches!(report["state"].as_str(), Some("ok" | "changed"))
}

/// The answer when there is still no machine: what the person must do, from setup's report.
fn needs_machine(first: &serde_json::Value, setup: serde_json::Value) -> serde_json::Value {
    let step = setup
        .pointer("/user_action/text")
        .and_then(serde_json::Value::as_str)
        .or_else(|| setup.get("message").and_then(serde_json::Value::as_str))
        .unwrap_or("run `cmux setup cloud-machine`");
    serde_json::json!({
        "code": "chat_move.no_machine",
        "message": format!("There is no Cloud machine to move this chat to yet: {step}. Then run the move again."),
        "details": {"needs_person": true, "reason": "auto.no_machine", "fix": "cmux setup cloud-machine",
                    "setup": setup, "move_error": first},
        "retryable": true,
    })
}

#[cfg(test)]
#[path = "chat_move_tests.rs"]
mod tests;
