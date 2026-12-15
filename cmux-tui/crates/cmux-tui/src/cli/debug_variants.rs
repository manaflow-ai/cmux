//! `cmux debug variants`: the variant switches of a DEV build (Swift `VariantSwitch`,
//! plans/cmux-next/debug-settings.md "Variants"), so the person, or an agent for them, flips which
//! of two competing implementations runs, in the running app and without a relaunch when the switch
//! is read live.
//!
//! Each switch is a choice tunable `variants.<name>` in the app's tunable store. This drives the
//! app's `debug.tunables` method (DEBUG builds; `section: "variants"`), the same store Debug Settings >
//! Variants edits, so both show every change at once. Like `cmux app call`, it asks
//! `system.identify` first and refuses any app that is not a debug build before it sends anything
//! else.
//!
//! The CLI owns the checks a person needs a sentence for: a switch that does not exist names the
//! ones that do, a variant the switch does not have names the ones it has (nothing is written), and
//! a launch-time switch says the change waits for a relaunch.

use std::os::unix::net::UnixStream;

use serde_json::{Value, json};

use crate::cli::app::{READ_TIMEOUT, action_origin, call, connect_command, exchange, failure};
use crate::cli::{GlobalArgs, OutputMode};

pub(super) const USAGE: &str = "Usage: cmux debug variants [list] | set <name> <variant> | reset <name> | reset --all | open\n\nVariant switches pick between competing implementations in one DEV build. Each switch has named variants and a default; a change applies at the call site's next read, unless the switch says it needs a relaunch.\n\n  cmux debug variants                       Every switch: the variant in force, the default and the others\n  cmux debug variants set <name> <variant>  Run <variant> of switch <name> (motion.splitInset b)\n  cmux debug variants reset <name>          Back to the switch's default\n  cmux debug variants reset --all           Every switch back to its default\n  cmux debug variants open                  Debug Settings > Variants\n\nDEV builds only (the app's debug socket). Add `--json` for the app's rows. A lane adds a switch in\nPackages/macOS/CmuxNext/Sources/CmuxNextDesignTokens/Tunables/VariantSwitch+Registry.swift.";

/// The Debug Settings section and tunable key prefix of every switch (Swift `VariantSwitch.keyPrefix`).
const SECTION: &str = "variants";
const PREFIX: &str = "variants.";

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Command {
    Help,
    List,
    Set { name: String, variant: String },
    Reset { name: String },
    ResetAll,
    Open,
}

/// The words after `cmux debug variants`; an error is the usage.
pub(super) fn parse(rest: &[String]) -> Result<Command, &'static str> {
    let words: Vec<&str> = rest.iter().map(String::as_str).collect();
    Ok(match words.as_slice() {
        [] | ["list"] => Command::List,
        _ if words.iter().any(|word| matches!(*word, "help" | "-h" | "--help")) => Command::Help,
        ["set", name, variant] => {
            Command::Set { name: switch_name(name)?, variant: (*variant).to_owned() }
        }
        ["reset", "--all"] => Command::ResetAll,
        ["reset" | "unset", name] => Command::Reset { name: switch_name(name)? },
        ["open"] => Command::Open,
        _ => return Err(USAGE),
    })
}

/// A switch name as the CLI takes it, with or without the `variants.` key prefix.
fn switch_name(word: &str) -> Result<String, &'static str> {
    let name = word.strip_prefix(PREFIX).unwrap_or(word);
    if name.is_empty() || name.starts_with('-') {
        return Err(USAGE);
    }
    Ok(name.to_owned())
}

/// `cmux debug variants <rest>` (debug_perf.rs routes it): the usage needs no app; everything else
/// connects to the app this CLI talks to.
pub(super) fn run_args(global: &GlobalArgs, rest: &[String]) -> i32 {
    let command = match parse(rest) {
        Ok(Command::Help) => {
            println!("{USAGE}");
            return 0;
        }
        Ok(command) => command,
        Err(usage) => {
            eprintln!("{usage}");
            return 2;
        }
    };
    match connect_command(global) {
        Ok(mut stream) => run(global, &mut stream, command),
        Err(error) => crate::cli::wire::print_local_error(&error, global.output, 3),
    }
}

/// Runs `command` against the app on `stream` (a debug build, checked first).
pub(super) fn run(global: &GlobalArgs, stream: &mut UnixStream, command: Command) -> i32 {
    if let Err(code) = call::require_debug_build(global, stream) {
        return code;
    }
    let output = global.output;
    match execute(command, &mut |params| tunables(stream, params)) {
        Ok((value, text)) => match output {
            OutputMode::Human => {
                println!("{text}");
                0
            }
            _ => crate::cli::wire::print_local_success(&value, output),
        },
        Err(Failure { code, message, exit }) => failure(code, &message, output, exit),
    }
}

/// What `command` answers: the JSON for `--json` and the human text.
fn execute(
    command: Command,
    tunables: &mut impl FnMut(Value) -> Result<Value, Failure>,
) -> Result<(Value, String), Failure> {
    match command {
        Command::Help => Ok((Value::Null, USAGE.to_owned())),
        Command::List => {
            let rows = list(tunables)?;
            let text = list_text(&rows);
            Ok((json!({"variants": rows}), text))
        }
        Command::Set { name, variant } => set(tunables, &name, &variant),
        Command::Reset { name } => {
            let before = row(tunables, &name)?;
            tunables(json!({"action": "reset", "key": key(&name)}))?;
            let after = row_of(tunables, &name, &before)?;
            let text = format!("{name} back to its default\n{}", row_text(&after));
            Ok((after, text))
        }
        Command::ResetAll => {
            tunables(json!({"action": "reset", "section": SECTION}))?;
            let rows = list(tunables)?;
            let text = format!("every switch back to its default\n{}", list_text(&rows));
            Ok((json!({"variants": rows}), text))
        }
        Command::Open => {
            let state = tunables(json!({"action": "open", "section": SECTION}))?;
            Ok((state, "Debug Settings > Variants is open".to_owned()))
        }
    }
}

/// Why a command did not do what it says: its error code, sentence and exit code.
#[derive(Debug)]
struct Failure {
    code: &'static str,
    message: String,
    exit: i32,
}

impl Failure {
    fn new(code: &'static str, message: impl Into<String>, exit: i32) -> Self {
        Self { code, message: message.into(), exit }
    }
}

/// `debug.tunables` with `params`; its `{"error"}` answer (an unknown key, a value that does not
/// fit) is a failure too.
fn tunables(stream: &mut UnixStream, mut params: Value) -> Result<Value, Failure> {
    if !params.is_object() {
        params = json!({});
    }
    if let Some(fields) = params.as_object_mut() {
        fields.insert("origin".to_owned(), json!(action_origin()));
    }
    match exchange(stream, "debug.tunables", params, READ_TIMEOUT) {
        Ok(Ok(value)) => match value.get("error").and_then(Value::as_str) {
            Some(error) => Err(Failure::new("variants.refused", error, 1)),
            None => Ok(value),
        },
        Ok(Err(error)) => Err(Failure::new(
            "variants.unavailable",
            format!(
                "this app has no variant switches ({}); they need a DEV build",
                error.get("message").and_then(Value::as_str).unwrap_or("debug.tunables refused")
            ),
            1,
        )),
        Err(error) => Err(Failure::new("app.transport", error, 3)),
    }
}

fn key(name: &str) -> String {
    format!("{PREFIX}{name}")
}

fn list(tunables: &mut impl FnMut(Value) -> Result<Value, Failure>) -> Result<Vec<Value>, Failure> {
    let value = tunables(json!({"action": "list", "section": SECTION}))?;
    Ok(value.get("tunables").and_then(Value::as_array).cloned().unwrap_or_default())
}

/// Switch `name`'s row, or a failure that names the switches there are.
fn row(
    tunables: &mut impl FnMut(Value) -> Result<Value, Failure>,
    name: &str,
) -> Result<Value, Failure> {
    let rows = list(tunables)?;
    rows.iter().find(|row| row["key"] == key(name)).cloned().ok_or_else(|| {
        let names: Vec<&str> = rows.iter().filter_map(|row| row_name(row)).collect();
        let known = if names.is_empty() {
            "this build has none".to_owned()
        } else {
            format!("there are {}", names.join(", "))
        };
        Failure::new("variants.unknown_switch", format!("no variant switch {name}: {known}"), 1)
    })
}

/// The row of switch `name` after a write, read again; `before` when the app answers no row.
fn row_of(
    tunables: &mut impl FnMut(Value) -> Result<Value, Failure>,
    name: &str,
    before: &Value,
) -> Result<Value, Failure> {
    let row = tunables(json!({"action": "get", "key": key(name)}))?;
    Ok(if row.get("key").is_some() { row } else { before.clone() })
}

fn set(
    tunables: &mut impl FnMut(Value) -> Result<Value, Failure>,
    name: &str,
    variant: &str,
) -> Result<(Value, String), Failure> {
    let before = row(tunables, name)?;
    let options = options(&before);
    if !options.contains(&variant) {
        return Err(Failure::new(
            "variants.unknown_variant",
            format!("{name} has no variant {variant}: its variants are {}", options.join(", ")),
            1,
        ));
    }
    let after = tunables(json!({"action": "set", "key": key(name), "value": variant}))?;
    let was = before.get("value").and_then(Value::as_str).unwrap_or("?");
    Ok((after.clone(), format!("{name}: {was} -> {variant}\n{}", row_text(&after))))
}

fn row_name(row: &Value) -> Option<&str> {
    row.get("key").and_then(Value::as_str).map(|key| key.strip_prefix(PREFIX).unwrap_or(key))
}

fn options(row: &Value) -> Vec<&str> {
    row.get("options")
        .and_then(Value::as_array)
        .map(|options| options.iter().filter_map(|option| option["value"].as_str()).collect())
        .unwrap_or_default()
}

/// The human list: one block per switch, or the sentence that there are none.
pub(super) fn list_text(rows: &[Value]) -> String {
    if rows.is_empty() {
        return "No variant switches in this build. A lane adds one in Packages/macOS/CmuxNext/Sources/CmuxNextDesignTokens/Tunables/VariantSwitch+Registry.swift.".to_owned();
    }
    rows.iter().map(row_text).collect::<Vec<_>>().join("\n")
}

/// `motion.splitInset = b (default a)`, then each variant (`*` the one in force) and, when the
/// stored variant waits for a relaunch, why.
pub(super) fn row_text(row: &Value) -> String {
    let name = row_name(row).unwrap_or("?");
    let value = row["value"].as_str().unwrap_or("?");
    let default = row["default"].as_str().unwrap_or("?");
    let mut text = format!("{name} = {value} (default {default})");
    if let Some(help) = row.get("help").and_then(Value::as_str).filter(|help| !help.is_empty()) {
        text.push_str(&format!("\n  {help}"));
    }
    for option in row.get("options").and_then(Value::as_array).into_iter().flatten() {
        let option_value = option["value"].as_str().unwrap_or("?");
        let mark = if option_value == value { "*" } else { " " };
        let title = option["title"].as_str().unwrap_or_default();
        text.push_str(&format!("\n  {mark} {option_value:<12} {title}"));
    }
    if row["applies"] == json!(false) {
        let why = row["applies_why"].as_str().unwrap_or("relaunch to use it");
        text.push_str(&format!("\n  needs a relaunch: {why}"));
    } else if row["read_cadence"] == json!("launch") {
        text.push_str("\n  read once at launch: a change needs a relaunch");
    }
    text
}

#[cfg(test)]
#[path = "debug_variants_tests.rs"]
mod tests;
