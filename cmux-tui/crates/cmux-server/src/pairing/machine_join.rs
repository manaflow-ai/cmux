//! The paired box's machine credential. Leo, 2026-11-05: "I don't want to deal
//! with SSH keys. I just want the app to handle the thing for me." An approval
//! pushes a single-use join token minted for the approver (the backend's
//! pair-machine-join.ts) with the result; this box redeems it exactly as a
//! pasted join line does: `acpmux host join` with the token on stdin, never in
//! argv. So a box paired with a code and one joined with `cmux machine add`
//! end in the same `cmm_` machine record (`~/.acpmux/machine-credential.json`
//! and `meshRelay` in its config), listed by `cmux machine list` and revoked by
//! `cmux machine revoke` or `acpmux machine leave`.
//!
//! The pairing stands whatever happens here: a join that fails is reported in
//! the result's `machine` field, with a code and no secret.

use std::io::{Read as _, Write as _};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use cmux_server_core::pairing::enrollment::MachineJoin;
use serde_json::{Value, json};

const PRODUCTION_API: &str = "https://cloud-api.cmux.dev";
const STAGING_API: &str = "https://cloud-api-staging.cmux.dev";
const DEVELOPMENT_API: &str = "https://cmux-api-development.debussy.workers.dev";
const PRODUCTION_PLATFORM: &str = "https://cmux-platform-production.debussy.workers.dev";
const STAGING_PLATFORM: &str = "https://cmux-platform-staging.debussy.workers.dev";
const DEVELOPMENT_PLATFORM: &str = "https://cmux-platform-development.debussy.workers.dev";

/// The cmux platform that redeems the API's join tokens: each API's own.
pub fn platform_for(api: &str) -> Option<&'static str> {
    match api.trim_end_matches('/') {
        PRODUCTION_API => Some(PRODUCTION_PLATFORM),
        STAGING_API => Some(STAGING_PLATFORM),
        DEVELOPMENT_API => Some(DEVELOPMENT_PLATFORM),
        _ => None,
    }
}

/// acpmux next to this binary (one install ships both), else on PATH.
fn acpmux() -> PathBuf {
    std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join("acpmux")))
        .filter(|path| path.is_file())
        .unwrap_or_else(|| PathBuf::from("acpmux"))
}

/// What the result's `machine` field says when nothing could be joined.
pub fn failed(code: &str) -> Value {
    json!({"state":"failed","code":code})
}

const JOIN_DEADLINE: Duration = Duration::from_secs(90);

/// The start of the line `acpmux host join` prints on stderr when it leaves the box without its
/// update timer (`acpmux/src/cli/run/extra.rs`); the rest of the line says why.
const TIMER_NOTE: &str = "acpmux update timer: ";

/// The most stderr read from one acpmux call.
const STDERR_MAX: u64 = 16 * 1024;

/// What one acpmux call answered: its JSON on stdout and its stderr.
struct Answer {
    value: Value,
    stderr: String,
}

/// A file the child writes its stderr to, so a full pipe never holds it and no reader thread
/// runs beside it; read (bounded) once the child exits, then removed.
struct StderrFile {
    path: PathBuf,
    file: std::fs::File,
}

impl StderrFile {
    fn new() -> Option<Self> {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or_default();
        let path = std::env::temp_dir()
            .join(format!("cmux-machine-join-{}-{nanos}.stderr", std::process::id()));
        let file =
            std::fs::OpenOptions::new().read(true).write(true).create_new(true).open(&path).ok()?;
        Some(Self { path, file })
    }

    fn stdio(&self) -> Stdio {
        self.file.try_clone().map_or_else(|_| Stdio::null(), Stdio::from)
    }

    fn read(mut self) -> String {
        use std::io::Seek as _;
        let mut text = Vec::new();
        if self.file.rewind().is_ok() {
            let _ = (&self.file).take(STDERR_MAX).read_to_end(&mut text);
        }
        String::from_utf8_lossy(&text).into_owned()
    }
}

impl Drop for StderrFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

fn run(args: &[&str], stdin: Option<&str>) -> Result<Answer, &'static str> {
    let stderr = StderrFile::new();
    let mut child = Command::new(acpmux())
        .args(args)
        .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(stderr.as_ref().map_or_else(Stdio::null, StderrFile::stdio))
        .spawn()
        .map_err(|_| "server.pair.machine_join_no_acpmux")?;
    if let Some(text) = stdin {
        let mut pipe = child.stdin.take().ok_or("server.pair.machine_join_failed")?;
        let written = pipe.write_all(text.as_bytes()).and_then(|()| pipe.write_all(b"\n"));
        drop(pipe);
        if written.is_err() {
            let _ = child.kill();
            let _ = child.wait();
            return Err("server.pair.machine_join_failed");
        }
    }
    let started = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if started.elapsed() < JOIN_DEADLINE => {
                std::thread::sleep(Duration::from_millis(50));
            }
            _ => {
                // Our own child only.
                let _ = child.kill();
                let _ = child.wait();
                return Err("server.pair.machine_join_timeout");
            }
        }
    };
    let mut out = Vec::new();
    if let Some(mut stdout) = child.stdout.take() {
        let _ = stdout.by_ref().take(64 * 1024).read_to_end(&mut out);
    }
    let value: Value = serde_json::from_slice(&out).unwrap_or(Value::Null);
    let stderr = stderr.map(StderrFile::read).unwrap_or_default();
    if status.success() {
        Ok(Answer { value, stderr })
    } else {
        Err("server.pair.machine_join_refused")
    }
}

/// Why the join left the box without its update timer, from acpmux's stderr: the last
/// [`TIMER_NOTE`] line, one line of at most 300 bytes with no secret-shaped text.
fn timer_note(stderr: &str) -> Option<String> {
    let note = stderr.lines().rev().find_map(|line| line.trim().strip_prefix(TIMER_NOTE))?.trim();
    let clean = !note.is_empty()
        && note.len() <= 300
        && !note.contains("cmj_")
        && !note.contains("cmm_")
        && !note.chars().any(char::is_control);
    clean.then(|| format!("acpmux-update.timer: {note}"))
}

/// Redeems `join` with acpmux for the platform of `api`, as `name`. A machine
/// whose earlier credential was revoked rejoins with `--replace`, as join.sh
/// does; a live one stays as it is.
pub fn redeem(join: &MachineJoin, api: &str, name: &str) -> Value {
    let Some(hub) = platform_for(api) else {
        return failed("server.pair.machine_join_unknown_api");
    };
    let revoked = run(&["host", "join", "--status", "--hub", hub, "--json"], None)
        .ok()
        .map(|answer| answer.value)
        .is_some_and(|status| {
            ["revoked", "cloned"]
                .iter()
                .any(|k| status.get(k).and_then(Value::as_bool) == Some(true))
        });
    let mut args = vec!["host", "join", "--hub", hub, "--json"];
    // acpmux's own name rule (1 to 63 bytes); a longer one takes acpmux's default, the host name.
    if !name.is_empty() && name.len() <= 63 {
        args.extend(["--name", name]);
    }
    if revoked {
        args.push("--replace");
    }
    match run(&args, Some(join.token())) {
        Ok(Answer { value, stderr }) => {
            let mut out = serde_json::Map::new();
            out.insert("state".into(), "joined".into());
            // Joined, but not keeping itself on the newest build: the person sees why.
            if let Some(note) = timer_note(&stderr) {
                out.insert("note".into(), note.into());
            }
            for (from, to) in [
                ("machineId", "machine_id"),
                ("teamId", "team"),
                ("alreadyJoined", "already_joined"),
            ] {
                if let Some(v) = value.get(from).filter(|v| v.is_string() || v.is_boolean()) {
                    out.insert(to.into(), v.clone());
                }
            }
            Value::Object(out)
        }
        Err(code) => failed(code),
    }
}

#[cfg(test)]
#[path = "machine_join_tests.rs"]
mod tests;
