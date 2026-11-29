//! `cmux machine replace --for WHY [--json]`: the agent on a wedged cmux Cloud machine asks for a
//! fresh one.
//!
//! Leo, 2026-11-29: "i hope we keep hill climbing the speed and reliability and the agent being
//! able to know it can just not care about the size of the machine it uses by default, but that
//! it has a few break in case of glass type things if it needs". RFD 0214 sections 9 and 13.
//!
//! The ask goes over this machine's agent socket (`cmux-host` `cloud/machine_replace.rs`), which
//! sends `cloud.vm.machine.replace` as the machine's own `vm` install: no person's token, and the
//! machine replaced is always this one. The platform makes a fresh VM from this machine's disk at
//! the same size, then stops this one (kept, not deleted); the answer names the new machine.

use std::io::Write;
use std::time::Duration;

use serde_json::{Map, Value, json};

use super::OutputMode;

/// A snapshot plus a create is longer than a resize; the answer still comes in one op.
const ASK_BOUND: Duration = Duration::from_secs(180);

pub(super) const USAGE: &str = "usage: cmux machine replace --for \"what is wedged\" [--json]\n\n\
Replace this wedged cmux Cloud machine: a fresh one is made from this machine's disk, the same\n\
size, and this one is stopped (kept, not deleted). The answer names the new machine. Your files\n\
come along; running processes and this session do not. Run it on the Cloud machine itself: it\n\
speaks as the machine, with no sign-in.";

#[derive(Debug, PartialEq)]
pub(super) struct Ask(pub Map<String, Value>);

/// The words after `machine replace`.
pub(super) fn parse(rest: &[String]) -> Result<Ask, String> {
    let mut ask = Map::new();
    let mut words = rest.iter();
    while let Some(word) = words.next() {
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word.as_str(), None),
        };
        match flag {
            "--for" | "--why" => {
                let value =
                    inline.or_else(|| words.next().cloned()).ok_or("--for needs a value")?;
                ask.insert("for".into(), json!(value));
            }
            other => return Err(format!("unknown option `{other}`\n\n{USAGE}")),
        }
    }
    if !ask.contains_key("for") {
        return Err(format!("--for is required: say what is wedged\n\n{USAGE}"));
    }
    Ok(Ask(ask))
}

/// The human line for an answer.
pub(super) fn human(reply: &Value) -> String {
    let message = reply.get("message").and_then(Value::as_str).unwrap_or("");
    let outcome = reply.get("outcome").and_then(Value::as_str).unwrap_or("");
    match outcome {
        "" => message.to_owned(),
        _ => format!("{outcome}: {message}"),
    }
}

/// 0 when the machine was replaced, 3 otherwise (the agent reads the message for what to do).
pub(super) fn exit_code(reply: &Value) -> i32 {
    match reply.get("outcome").and_then(Value::as_str) {
        Some("replaced") => 0,
        _ => 3,
    }
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command_args.as_slice() else { return None };
    if !matches!(scope.as_str(), "machine" | "vm") || verb != "replace" {
        return None;
    }
    if rest.iter().any(|w| w == "--help" || w == "-h") {
        println!("{USAGE}");
        return Some(0);
    }
    let fail = |code: &str, message: &str, exit: i32| {
        super::app::failure(code, &format!("cmux: {message}"), global.output, exit)
    };
    let ask = match parse(rest) {
        Ok(ask) => ask,
        Err(message) => return Some(fail("usage", &message, 2)),
    };
    Some(send(&ask, global.output, &mut std::io::stdout(), &fail))
}

#[cfg(unix)]
fn send(
    ask: &Ask,
    output: OutputMode,
    out: &mut dyn Write,
    fail: &dyn Fn(&str, &str, i32) -> i32,
) -> i32 {
    let line = json!({ "machine_replace": Value::Object(ask.0.clone()) });
    let agent = cmux_apps::system::AgentSocket::default();
    match agent.ask(&line, ASK_BOUND) {
        Ok(reply) => print(&reply, output, out),
        Err(refused) => fail(&refused.code, &refused.message, 1),
    }
}

#[cfg(not(unix))]
fn send(_: &Ask, _: OutputMode, _: &mut dyn Write, fail: &dyn Fn(&str, &str, i32) -> i32) -> i32 {
    fail("machine.unavailable", "run `cmux machine replace` on a cmux Cloud machine", 1)
}

pub(super) fn print(reply: &Value, output: OutputMode, out: &mut dyn Write) -> i32 {
    let written = match output {
        OutputMode::Human => writeln!(out, "{}", human(reply)),
        OutputMode::Json | OutputMode::JsonLines => {
            let mut value = reply.clone();
            if let Some(map) = value.as_object_mut() {
                map.remove("ok");
            }
            writeln!(out, "{value}")
        }
        OutputMode::Quiet => Ok(()),
    };
    if written.is_err() {
        return 1;
    }
    exit_code(reply)
}

#[cfg(test)]
#[path = "machine_replace_tests.rs"]
mod tests;
