//! `cmux dev faults set|show|clear`: the terminal daemon's injected faults (cmux-tui-core
//! `server/dev_faults.rs`), for the Dev Knobs' Daemon section and for a person or an agent at a
//! terminal. It reaches the daemon the way every command does (`--socket`, `--session`, the
//! environment); only a DEV build's daemon takes `set`.
//!
//! ```text
//! cmux dev faults set [--delay-ms N] [--fail-pct N] [--stall] [--log info|debug|trace] [--json]
//! cmux dev faults show [--json]
//! cmux dev faults clear [--json]
//! ```
//!
//! `set` replaces every fault: one it does not name goes back to none.

use serde_json::{Value, json};

use super::super::safe_mode::{Answer, ask};
use super::super::{GlobalArgs, OutputMode, parse_globals};

const USAGE: &str =
    "usage: cmux dev faults set [--delay-ms N] [--fail-pct N] [--stall] [--log info|debug|trace]
       cmux dev faults show | clear
  the terminal daemon's injected faults (a DEV build's daemon only): each request waits
  --delay-ms, fails --fail-pct in 100, or with --stall is never answered. set replaces every
  fault; clear removes them. ping, identify and shutdown-daemon are never touched. --json for JSON";

/// The longest delay the daemon takes (cmux-tui-core `dev_faults::MAX_DELAY_MS`).
const MAX_DELAY_MS: u64 = 60_000;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Verb {
    /// The `dev.faults.set` line's fields.
    Set(Value),
    Show,
    Help,
}

/// The words after `dev faults`.
pub(super) fn parse(words: &[String]) -> Result<Verb, String> {
    let Some((verb, rest)) = words.split_first() else {
        return Err("give set, show or clear".to_owned());
    };
    match verb.as_str() {
        "-h" | "--help" | "help" => Ok(Verb::Help),
        "show" | "clear" if !rest.is_empty() => {
            Err(format!("{verb} takes no options, not {:?}", rest[0]))
        }
        "show" => Ok(Verb::Show),
        "clear" => {
            Ok(Verb::Set(json!({"delay_ms": 0, "fail_pct": 0, "stall": false, "log": null})))
        }
        "set" => parse_set(rest).map(Verb::Set),
        other => Err(format!("unknown verb {other:?}: give set, show or clear")),
    }
}

fn parse_set(words: &[String]) -> Result<Value, String> {
    let mut fields = json!({"delay_ms": 0, "fail_pct": 0, "stall": false, "log": null});
    let mut words = words.iter();
    while let Some(word) = words.next() {
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word.as_str(), None),
        };
        let mut value = || {
            inline
                .clone()
                .or_else(|| words.next().cloned())
                .ok_or_else(|| format!("{flag} takes a value"))
        };
        let number = |text: String, max: u64| {
            text.parse::<u64>()
                .ok()
                .filter(|n| *n <= max)
                .ok_or_else(|| format!("{flag} takes 0 to {max}, not {text:?}"))
        };
        match flag {
            "--delay-ms" => fields["delay_ms"] = json!(number(value()?, MAX_DELAY_MS)?),
            "--fail-pct" => fields["fail_pct"] = json!(number(value()?, 100)?),
            "--stall" if inline.is_none() => fields["stall"] = json!(true),
            "--log" => {
                let level = value()?;
                fields["log"] = match level.as_str() {
                    "off" | "default" => Value::Null,
                    "info" | "debug" | "trace" => json!(level),
                    _ => {
                        return Err(format!(
                            "--log takes info, debug, trace or off, not {level:?}"
                        ));
                    }
                };
            }
            _ => return Err(format!("unknown option {word:?}")),
        }
    }
    Ok(fields)
}

/// `cmux [global options] dev faults ...`; None for any other command.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    // Every command passes here: the global options are read only for one that names faults.
    if !args.iter().any(|word| word == "faults") {
        return None;
    }
    let (mut global, words) = parse_globals(args).ok()?;
    let rest = words.strip_prefix(&["dev".to_owned(), "faults".to_owned()])?;
    let mut rest = rest.to_vec();
    // `--json` after the verb too, as every other command takes it.
    rest.retain(|word| {
        let json = word == "--json";
        if json {
            global.output = OutputMode::Json;
        }
        !json
    });
    Some(match parse(&rest) {
        Ok(Verb::Help) => {
            println!("{USAGE}");
            0
        }
        Ok(verb) => run(&global, verb),
        Err(message) => {
            eprintln!("cmux dev faults: {message}\n{USAGE}");
            2
        }
    })
}

fn run(global: &GlobalArgs, verb: Verb) -> i32 {
    let frame = match verb {
        Verb::Set(mut fields) => {
            fields["id"] = json!("cmux-dev-faults");
            fields["cmd"] = json!("dev.faults.set");
            fields
        }
        Verb::Show | Verb::Help => json!({"id": "cmux-dev-faults", "cmd": "dev.faults.get"}),
    };
    match ask(global, frame) {
        Answer::Ok(faults) => {
            match global.output {
                OutputMode::Json | OutputMode::JsonLines => println!("{faults}"),
                OutputMode::Quiet => {}
                OutputMode::Human => println!("{}", describe(&faults)),
            }
            0
        }
        Answer::Refused { code, message } => {
            eprintln!("cmux dev faults: the daemon refused ({code}): {message}");
            1
        }
        Answer::NoDaemon(message) => {
            eprintln!("cmux dev faults: no daemon answered: {message}");
            1
        }
    }
}

/// The faults as a person reads them.
pub(super) fn describe(faults: &Value) -> String {
    let number = |key: &str| faults.get(key).and_then(Value::as_u64).unwrap_or(0);
    let stall = faults.get("stall").and_then(Value::as_bool).unwrap_or(false);
    let log = faults.get("log").and_then(Value::as_str).unwrap_or("off");
    let mut parts = Vec::new();
    if stall {
        parts.push("every request stalls".to_owned());
    }
    if number("delay_ms") > 0 {
        parts.push(format!("{} ms delay", number("delay_ms")));
    }
    if number("fail_pct") > 0 {
        parts.push(format!("{}% fail", number("fail_pct")));
    }
    let mut text = if parts.is_empty() { "no faults".to_owned() } else { parts.join(", ") };
    text.push_str(&format!(" (log {log})"));
    if faults.get("allowed") == Some(&Value::Bool(false)) {
        text.push_str("; this daemon is not a DEV build's, so set has no effect");
    }
    text
}

#[cfg(test)]
#[path = "faults_tests.rs"]
mod tests;
