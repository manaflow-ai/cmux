//! `cmux doctor`: the running app's health in one report, where its frames, CPU and RAM go
//! (Leo, 2026-11-30: "we should be able to keep having opt in logs and whatever and have good tools
//! (hell even have cmux doctor or some shit) output useful logs and timing measurements and be able
//! to see where our frames and cpu/ram go").
//!
//! It reads only what the app already counts in every build, over the app socket, and ranks it
//! ([`report`]): the passes by main-thread ms (`perf.counters`), the worst stalls with their
//! symbol names (`app.hangs`: the build's own names, no dSYM), frames by surface (the main
//! thread's missed frames and acpmux's visible-chat frame tally), CPU and RAM of every process
//! under the app (`ps`), cache hit rates, counts, and the build (`app.doctor`). A read the app
//! does not answer (an older build) leaves its section empty and is named under `sources`.
//!
//! `--json` prints the `cmux.doctor/1` object (the app's Diagnostics pane reads it). `--bundle
//! [PATH]` writes it redacted ([`report::redact`]): numbers and code names only, no tokens, no
//! chat or terminal contents, no home path, for a bug report.
//!
//! Exit 0 with a report, 3 when no app answered.

mod report;
#[cfg(test)]
mod tests;

use std::path::PathBuf;
use std::time::Duration;

use serde_json::{Value, json};

use super::{GlobalArgs, OutputMode, parse_globals};

const HELP: &str = "Usage: cmux doctor [--json] [--bundle [PATH]]\n\nThe running app's health in one report: the passes that take the main thread's time, the worst\nstalls with their stacks, frames by surface, CPU and RAM by process, cache hit rates, counts and\nthe build. Reads the app's always-on counters; changes nothing.\n\n  cmux doctor                 The report as a table\n  cmux doctor --json          The report as JSON (schema cmux.doctor/1)\n  cmux doctor --bundle [PATH] Write a redacted copy for a bug report (no tokens, chats or terminal text)\n";

/// Each read's deadline: the app answers these off its main thread, so a stalled app still does.
const READ_DEADLINE: Duration = Duration::from_secs(4);

/// Handles `cmux doctor` before the app scope.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = parse_globals(args).ok()?;
    match command_args.split_first() {
        Some((first, rest)) if first == "doctor" => Some(run(&global, rest)),
        _ => None,
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(super) struct Command {
    pub json: bool,
    /// `--bundle`: where to write the redacted report (`None` inside: the default name).
    pub bundle: Option<Option<PathBuf>>,
}

pub(super) fn parse(rest: &[String]) -> Result<Option<Command>, String> {
    let mut command = Command { json: false, bundle: None };
    let mut words = rest.iter().peekable();
    while let Some(word) = words.next() {
        match word.as_str() {
            "--json" => command.json = true,
            "--bundle" => {
                let path = words.next_if(|next| !next.starts_with("--")).map(PathBuf::from);
                command.bundle = Some(path);
            }
            "-h" | "--help" | "help" => return Ok(None),
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(Some(command))
}

fn run(global: &GlobalArgs, rest: &[String]) -> i32 {
    let command = match parse(rest) {
        Ok(Some(command)) => command,
        Ok(None) => {
            print!("{HELP}");
            return 0;
        }
        Err(error) => {
            eprintln!("cmux doctor: {error}\n");
            eprint!("{HELP}");
            return 2;
        }
    };
    let json_out = command.json || global.output != OutputMode::Human;
    let inputs = match gather(global) {
        Ok(inputs) => inputs,
        Err(error) => {
            if json_out {
                println!(
                    "{}",
                    json!({"ok": false, "error": {"code": "doctor.no_app", "message": error}})
                );
            } else {
                eprintln!("cmux doctor: no app answered: {error}");
            }
            return 3;
        }
    };
    let built = report::build(&inputs);
    if let Some(path) = command.bundle {
        let path = path.unwrap_or_else(|| default_bundle_path(&inputs.generated_at));
        let redacted = report::redact(&built);
        let text = serde_json::to_string_pretty(&redacted).unwrap_or_default();
        if let Err(error) = std::fs::write(&path, text + "\n") {
            eprintln!("cmux doctor: could not write {}: {error}", path.display());
            return 1;
        }
        if json_out {
            println!("{}", json!({"ok": true, "bundle": path}));
        } else {
            println!("wrote {} (redacted: numbers and code names only)", path.display());
        }
        return 0;
    }
    if json_out {
        println!("{built}");
    } else {
        print!("{}", report::table(&built));
    }
    0
}

fn default_bundle_path(generated_at: &str) -> PathBuf {
    let stamp: String = generated_at.chars().filter(char::is_ascii_alphanumeric).collect();
    PathBuf::from(format!("cmux-doctor-{stamp}.json"))
}

/// Reads the app: one connection, each method on its own deadline; a method the build lacks is
/// `missing`, not a failure.
fn gather(global: &GlobalArgs) -> Result<report::Inputs, String> {
    let mut stream = super::app::connect_command(global).map_err(|error| {
        error.get("message").and_then(Value::as_str).unwrap_or("connect failed").to_owned()
    })?;
    let mut read = |method: &str, params: Value| -> Result<Value, String> {
        match super::app::exchange(&mut stream, method, params, READ_DEADLINE) {
            Ok(Ok(value)) => Ok(value),
            Ok(Err(error)) => {
                let code = error.get("code").and_then(Value::as_str).unwrap_or("");
                if code == "method_not_found" || code == "unknown_method" || code == "not_found" {
                    Err("missing".to_owned())
                } else {
                    Err(error.get("message").and_then(Value::as_str).unwrap_or(code).to_owned())
                }
            }
            Err(transport) => Err(transport),
        }
    };
    let identify = read("system.identify", json!({}))?;
    let doctor = read(super::app::APP_DOCTOR_METHOD, json!({}));
    let hangs = read(super::app::APP_HANGS_METHOD, json!({"limit": 50}));
    let perf = read("perf.counters", json!({}));
    let app_pid = doctor
        .as_ref()
        .ok()
        .and_then(|d| d.get("pid"))
        .or_else(|| identify.get("pid"))
        .and_then(Value::as_u64)
        .and_then(|pid| u32::try_from(pid).ok());
    let chat_frames = super::debug_perf::frames(global);
    Ok(report::Inputs {
        generated_at: now_iso(),
        identify: Some(identify),
        doctor: Some(doctor),
        hangs: Some(hangs),
        perf: Some(perf),
        chat_frames: Some(chat_frames),
        ps: read_ps(),
        app_pid,
    })
}

fn read_ps() -> Option<String> {
    let output = std::process::Command::new("ps")
        .args(["-axo", "pid=,ppid=,rss=,time=,pcpu=,comm="])
        .output()
        .ok()?;
    output.status.success().then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

fn now_iso() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let (days, rem) = (secs / 86_400, secs % 86_400);
    let (y, m, d) = civil_from_days(days as i64);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z", rem / 3600, rem % 3600 / 60, rem % 60)
}

/// Days since 1970-01-01 to a calendar date (Howard Hinnant's algorithm).
pub(super) fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if m <= 2 { y + 1 } else { y }, m, d)
}
