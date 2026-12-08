//! `cmux machine keep-warm --hours N --for WHY [--json]`: the agent on a cmux Cloud machine keeps
//! it awake for N hours (at most 24; `--hours 0` ends it): no idle or backstop pause until then,
//! billed at its size while it runs. A person's pause still pauses it.
//!
//! Leo, 2026-11-29: "i hope we keep hill climbing the speed and reliability and the agent being
//! able to know it can just not care about the size of the machine it uses by default, but that it
//! has a few break in case of glass type things if it needs".
//!
//! The ask goes over this machine's agent socket (`cmux-host` `cloud/keep_warm.rs`), which sends
//! `cloud.vm.machine.keep_warm` as the machine's own `vm` install, as `cmux machine request` does:
//! no person's token, and the machine is always this one. The platform writes one break-glass
//! audit row (who, why, until, $/h). A person's own verb, with their token, is `cmux vm keep-warm`
//! (`breakglass.rs`).

use std::io::Write;

use serde_json::{Map, Value, json};

use super::{OutputMode, machine_request};

pub(super) const USAGE: &str = "usage: cmux machine keep-warm --hours N --for \"why\" [--json]\n\n\
Keep this cmux Cloud machine awake for N hours (at most 24; --hours 0 ends it): no idle pause\n\
until then, billed at its size while it runs (the answer says the $/h). A person's pause still\n\
pauses it. Run it on the Cloud machine itself: it speaks as the machine, with no sign-in.";

#[derive(Debug, PartialEq)]
pub(super) struct Ask(pub Map<String, Value>);

/// `4`, `4h`, `90m`, `1d` as hours.
fn hours(raw: &str) -> Option<f64> {
    let raw = raw.trim().to_ascii_lowercase();
    let (number, per_hour) = if let Some(n) = raw.strip_suffix('m') {
        (n, 60.0)
    } else if let Some(n) = raw.strip_suffix('d') {
        (n, 1.0 / 24.0)
    } else {
        (raw.strip_suffix('h').unwrap_or(&raw), 1.0)
    };
    number.parse::<f64>().ok().filter(|n| n.is_finite() && *n >= 0.0).map(|n| n / per_hour)
}

/// The words after `machine keep-warm`.
pub(super) fn parse(rest: &[String]) -> Result<Ask, String> {
    let mut ask = Map::new();
    let mut words = rest.iter();
    while let Some(word) = words.next() {
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word.as_str(), None),
        };
        let mut value = |name: &str| {
            inline
                .clone()
                .or_else(|| words.next().cloned())
                .ok_or_else(|| format!("--{name} needs a value"))
        };
        match flag {
            "--hours" | "--for-hours" => {
                let raw = value("hours")?;
                let h = hours(&raw)
                    .filter(|h| *h <= 24.0)
                    .ok_or_else(|| format!("--hours takes 0 to 24 (4, 90m, 1d), not `{raw}`"))?;
                ask.insert("hours".into(), json!(h));
            }
            "--for" | "--why" => {
                ask.insert("for".into(), json!(value("for")?));
            }
            other => return Err(format!("unknown option `{other}`\n\n{USAGE}")),
        }
    }
    if !ask.contains_key("hours") {
        return Err(format!("--hours is required (0 ends it)\n\n{USAGE}"));
    }
    if !ask.contains_key("for") {
        return Err(format!("--for is required: say what must keep running\n\n{USAGE}"));
    }
    Ok(Ask(ask))
}

/// The exit code for an answer: 0 when the hold is set or ended, 3 otherwise.
pub(super) fn exit_code(reply: &Value) -> i32 {
    match reply.get("outcome").and_then(Value::as_str) {
        Some("kept" | "ended") => 0,
        _ => 3,
    }
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command_args.as_slice() else { return None };
    // `cmux vm keep-warm` is the person's verb (breakglass.rs); this is the machine's.
    if scope != "machine" || verb != "keep-warm" {
        return None;
    }
    Some(machine_request::run(
        rest,
        global.output,
        USAGE,
        "machine_keep_warm",
        "run `cmux machine keep-warm` on a cmux Cloud machine (`cmux vm keep-warm NAME` from here)",
        |words| parse(words).map(|ask| ask.0),
        |_, reply, output, out| print(reply, output, out),
    ))
}

pub(super) fn print(reply: &Value, output: OutputMode, out: &mut dyn Write) -> i32 {
    machine_request::print_reply(reply, output, out, exit_code)
}

#[cfg(test)]
#[path = "machine_keep_warm_tests.rs"]
mod tests;
