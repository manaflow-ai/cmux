//! `cmux doctor`: the running app's health in one report, where its frames, CPU and RAM go
//! (Leo, 2026-11-30: "we should be able to keep having opt in logs and whatever and have good tools
//! (hell even have cmux doctor or some shit) output useful logs and timing measurements and be able
//! to see where our frames and cpu/ram go").
//!
//! It reads only what the app already counts in every build, over the app socket, and ranks it
//! ([`report`]): the passes by main-thread ms (`perf.counters`), the worst stalls with their
//! symbol names (`app.hangs`: the build's own names, no dSYM), frames by source (the main
//! thread's missed frames and acpmux's visible-chat frame tally), CPU and RAM of each of the app's
//! processes (`perf.counters`), cache hit rates, counts, the build (`app.doctor`), and the lag-source
//! slots of the app's transport (`perf.counters` `named`) and of its daemon with the daemon's CPU by
//! thread (acpmux `_acpmux/status` `gauges.perfSlots`). A read the app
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

use super::super::app::APP_HANGS_METHOD;
use super::super::app::perf_doctor;
use super::super::{GlobalArgs, OutputMode};

/// `app.doctor` (AppDoctorControl.swift): the build, counts and caches.
pub(super) const APP_DOCTOR_METHOD: &str = "app.doctor";

const HELP: &str = "Usage: cmux doctor [--window [SECONDS]] [--json] [--bundle [PATH]]\n\nThe running app's health in one report: the passes that take the main thread's time, the worst\nstalls with their stacks, frames by source, CPU and RAM by process, cache hit rates, counts and\nthe build. Reads the app's always-on counters; changes nothing.\n\n  cmux doctor                 The report as a table\n  cmux doctor --json          The report as JSON (schema cmux.doctor/1)\n  cmux doctor --bundle [PATH] Write a redacted copy for a bug report (no tokens, chats or terminal text);\n                              PATH - prints it\n  cmux doctor --window [S]    Also measure S seconds (default 10, at most 120) with `cmux app perf doctor`:\n                              frames, input latency, layout callers, every process's CPU and RAM\n";

/// Each read's deadline; `app.doctor` runs on the main actor, so a stalled app times out to "missing".
const READ_DEADLINE: Duration = Duration::from_secs(4);

#[derive(Debug, PartialEq, Eq)]
pub(super) struct Command {
    pub json: bool,
    /// `--bundle`: where to write the redacted report (`None` inside: the default name).
    pub bundle: Option<Option<PathBuf>>,
    /// `--window [SECONDS]`: also measure one window with `cmux app perf doctor`.
    pub window: Option<u64>,
}

pub(super) fn parse(rest: &[String]) -> Result<Option<Command>, String> {
    let mut command = Command { json: false, bundle: None, window: None };
    let mut words = rest.iter().peekable();
    while let Some(word) = words.next() {
        match word.as_str() {
            "--json" => command.json = true,
            "--bundle" => {
                let path = words
                    .next_if(|next| next.as_str() == "-" || !next.starts_with('-'))
                    .map(PathBuf::from);
                command.bundle = Some(path);
            }
            "--window" => {
                let seconds = match words.next_if(|next| !next.starts_with("--")) {
                    None => perf_doctor::DEFAULT_SECONDS,
                    Some(text) => text
                        .parse::<u64>()
                        .ok()
                        .filter(|s| (1..=perf_doctor::MAX_SECONDS).contains(s))
                        .ok_or_else(|| {
                            format!("--window takes 1 to {} seconds", perf_doctor::MAX_SECONDS)
                        })?,
                };
                command.window = Some(seconds);
            }
            "-h" | "--help" | "help" => return Ok(None),
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(Some(command))
}

pub(super) fn run(global: &GlobalArgs, rest: &[String]) -> i32 {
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
    let inputs = match gather(global, command.window) {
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
        let redacted = report::redact(&built);
        let text = serde_json::to_string_pretty(&redacted).unwrap_or_default();
        // `--bundle -`: the redacted report on stdout (the Diagnostics pane's "Copy report").
        if path.as_deref() == Some(std::path::Path::new("-")) {
            println!("{text}");
            return 0;
        }
        let path = path.unwrap_or_else(|| default_bundle_path(&inputs.generated_at));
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
fn gather(global: &GlobalArgs, window: Option<u64>) -> Result<report::Inputs, String> {
    let mut stream = super::super::app::connect_command(global).map_err(|error| {
        error.get("message").and_then(Value::as_str).unwrap_or("connect failed").to_owned()
    })?;
    let mut read = |method: &str, params: Value| -> Result<Value, String> {
        match super::super::app::exchange(&mut stream, method, params, READ_DEADLINE) {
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
    let doctor = read(APP_DOCTOR_METHOD, json!({}));
    let hangs = read(APP_HANGS_METHOD, json!({"limit": 50}));
    let perf = read("perf.counters", json!({}));
    let chat_frames = super::frames(global);
    let daemon = super::daemon_status(global);
    // The always-on reads come first, so the window cannot change what they say.
    let window = window.map(|seconds| {
        let command = perf_doctor::Command { seconds, top: perf_doctor::DEFAULT_TOP, log: None };
        perf_doctor::measure(global, &mut stream, &command).map_err(|error| {
            error.get("message").and_then(Value::as_str).unwrap_or("window failed").to_owned()
        })
    });
    Ok(report::Inputs {
        generated_at: now_iso(),
        identify: Some(identify),
        doctor: Some(doctor),
        hangs: Some(hangs),
        perf: Some(perf),
        chat_frames: Some(chat_frames),
        daemon: Some(daemon),
        window,
    })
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
