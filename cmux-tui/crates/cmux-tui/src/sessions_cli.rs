//! `cmux sessions`: every agent session the ledger knows on this machine
//! (docs/program-resume.md, "Session ledger"), from the hooks and from a
//! backfill of each CLI's own session store.
//!
//! ```text
//! cmux sessions list [--live|--ended] [--since 2h|30m|7d] [--harness NAME] [--json]
//! cmux sessions show ID [--json]
//! cmux sessions resume ID [--print]
//! cmux sessions backfill
//! ```

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use crate::hook_helper::session_ledger::{
    self, AGENT_CLIS, SessionModel, agent_cli, usable_session_id,
};

const USAGE: &str =
    "usage: cmux sessions list [--live|--ended] [--since 2h|30m|7d] [--harness NAME] [--json]
       cmux sessions show ID [--json]
       cmux sessions resume ID [--print]
       cmux sessions backfill

Every agent session started on this machine (Claude Code, Codex, Gemini CLI,
Antigravity, Cursor Agent, OpenCode, Pi, Amp, Muse), in cmux or not: when it
started and ended, its directory and the command that resumes it.";

/// `cmux sessions …` (a leading `--json`, `cmux --json sessions`, goes to it
/// as typed): its exit code; `None` for any other command line.
pub(crate) fn from_args(raw_args: &[String]) -> Option<i32> {
    let json_words = raw_args.iter().take_while(|word| *word == "--json").count();
    if raw_args.get(json_words).map(String::as_str) != Some("sessions") {
        return None;
    }
    let mut words = raw_args.get(json_words + 1..).unwrap_or_default().to_vec();
    if json_words > 0 {
        words.push("--json".to_owned());
    }
    Some(run(&words))
}

/// Runs `cmux sessions ARGS`; the process exit code.
pub(crate) fn run(args: &[String]) -> i32 {
    match run_inner(args) {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("cmux sessions: {error:#}");
            2
        }
    }
}

fn run_inner(args: &[String]) -> anyhow::Result<()> {
    // A bare `cmux sessions` or `cmux sessions --json …` (a hoisted `--json` lands first) lists.
    let (verb, rest) = match args.split_first() {
        Some((verb, rest)) if !verb.starts_with("--") || verb == "--help" => (verb.as_str(), rest),
        _ => ("list", args),
    };
    let flag = |name: &str| rest.iter().any(|arg| arg == name);
    let value = |name: &str| {
        rest.iter().position(|arg| arg == name).and_then(|at| rest.get(at + 1)).map(String::as_str)
    };
    let positional = rest.iter().find(|arg| !arg.starts_with("--")).map(String::as_str);
    match verb {
        "-h" | "--help" | "help" => {
            println!("{USAGE}");
            Ok(())
        }
        "list" | "ls" => {
            let since = value("--since").map(parse_age).transpose()?;
            let rows = rows()?
                .into_iter()
                .filter(|row| !flag("--live") || *field(row, "state") == "live")
                .filter(|row| !flag("--ended") || *field(row, "state") == "ended")
                .filter(|row| {
                    value("--harness").is_none_or(|harness| *field(row, "harness") == harness)
                })
                .filter(|row| {
                    since.is_none_or(|since| {
                        let last =
                            field(row, "ended_at").as_u64().or(field(row, "started_at").as_u64());
                        last.is_some_and(|last| last >= now_ms().saturating_sub(since))
                    })
                })
                .collect::<Vec<_>>();
            if flag("--json") {
                println!("{}", Value::Array(rows));
            } else {
                for row in &rows {
                    println!(
                        "{:<6} {:<12} {:<38} {}",
                        field(row, "state").as_str().unwrap_or_default(),
                        field(row, "harness").as_str().unwrap_or_default(),
                        field(row, "session").as_str().unwrap_or_default(),
                        field(row, "cwd").as_str().unwrap_or_default()
                    );
                }
            }
            Ok(())
        }
        "show" => {
            let id = positional.ok_or_else(|| anyhow::anyhow!("{USAGE}"))?;
            let row = find(id)?;
            if flag("--json") {
                println!("{row}");
            } else {
                println!("{}", serde_json::to_string_pretty(&row)?);
            }
            Ok(())
        }
        "resume" => {
            let id = positional.ok_or_else(|| anyhow::anyhow!("{USAGE}"))?;
            let row = find(id)?;
            // The argv comes from cmux's own list of agent CLIs, never from a
            // ledger line (any file in the folder can hold one): of the line
            // only the model, effort and permission flag pass, each checked
            // again (session_model.rs). Only a session of this machine runs
            // here.
            let machine = field(&row, "machine").as_str().unwrap_or_default();
            if machine != session_ledger::machine() {
                anyhow::bail!("session {id} ran on {machine}: resume it there");
            }
            let argv = field(&row, "harness")
                .as_str()
                .and_then(agent_cli)
                .zip(field(&row, "session").as_str())
                .and_then(|(cli, session)| {
                    cli.resume_argv(session, &SessionModel::from_ledger_line(cli.id, &row))
                })
                .unwrap_or_default();
            let Some((program, args)) = argv.split_first() else {
                anyhow::bail!("session {id} has no resume command");
            };
            if flag("--print") {
                println!("{}", argv.iter().map(|arg| quote(arg)).collect::<Vec<_>>().join(" "));
                return Ok(());
            }
            if let Some(cwd) = field(&row, "cwd").as_str() {
                std::env::set_current_dir(cwd)
                    .map_err(|error| anyhow::anyhow!("{cwd}: {error}"))?;
            }
            exec(program, args)
        }
        "backfill" => {
            let added = backfill()?;
            println!("{added} sessions added");
            Ok(())
        }
        other => anyhow::bail!("unknown verb {other}\n{USAGE}"),
    }
}

#[cfg(unix)]
fn exec(program: &str, args: &[String]) -> anyhow::Result<()> {
    let path = crate::resume_exec::find_program(program)
        .ok_or_else(|| anyhow::anyhow!("{program} is not on PATH"))?;
    let error = cmux_process::exec_replace(&path, args, std::env::vars_os());
    anyhow::bail!("could not run {program}: {error}")
}

#[cfg(not(unix))]
fn exec(program: &str, args: &[String]) -> anyhow::Result<()> {
    let status = cmux_process::Command::new(program).args(args).status()?;
    anyhow::ensure!(status.success(), "{program} ended with {status}");
    Ok(())
}

fn quote(arg: &str) -> String {
    if !arg.is_empty()
        && arg.bytes().all(|b| b.is_ascii_alphanumeric() || b"_./=:@%+,-".contains(&b))
    {
        arg.to_string()
    } else {
        format!("'{}'", arg.replace('\'', "'\\''"))
    }
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or_default()
}

/// `30m`, `2h`, `7d` (or plain seconds) in milliseconds.
fn parse_age(text: &str) -> anyhow::Result<u64> {
    let (number, unit) = text
        .split_at_checked(text.find(|c: char| !c.is_ascii_digit()).unwrap_or(text.len()))
        .ok_or_else(|| anyhow::anyhow!("bad --since {text}"))?;
    let number: u64 = number.parse().map_err(|_| anyhow::anyhow!("bad --since {text}"))?;
    let seconds = match unit {
        "" | "s" => 1,
        "m" => 60,
        "h" => 3600,
        "d" => 86_400,
        _ => anyhow::bail!("bad --since {text}"),
    };
    Ok(number.saturating_mul(seconds).saturating_mul(1000))
}

/// Every ledger line of every machine's file in the ledger folder.
fn lines() -> Vec<Value> {
    let Some(dir) = session_ledger::ledger_dir() else { return Vec::new() };
    std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|entry| entry.path().extension().is_some_and(|ext| ext == "jsonl"))
        .flat_map(|entry| {
            std::fs::read_to_string(entry.path())
                .unwrap_or_default()
                .lines()
                .filter_map(|line| serde_json::from_str::<Value>(line).ok())
                .collect::<Vec<_>>()
        })
        .collect()
}

/// The ledger folded by (machine, harness, session): first start, last end,
/// and the state.
fn rows() -> anyhow::Result<Vec<Value>> {
    let local = session_ledger::machine();
    let mut folded: BTreeMap<(String, String, String), Value> = BTreeMap::new();
    for line in &lines() {
        let (Some(machine), Some(harness), Some(session)) = (
            field(line, "machine").as_str(),
            field(line, "harness").as_str(),
            field(line, "session").as_str(),
        ) else {
            continue;
        };
        let key = (machine.to_string(), harness.to_string(), session.to_string());
        let row = folded.entry(key).or_insert_with(|| {
            json!({"session": session, "harness": harness, "machine": machine, "started_at": null,
                   "ended_at": null, "end_reason": null, "pid": null, "cwd": null, "tty": null,
                   "cmux": null, "resume": null, "model": null, "effort": null,
                   "permission": null, "source": field(line, "source")})
        });
        let at = field(line, "at_ms").as_u64();
        match field(line, "event").as_str() {
            Some("start" | "seen") => {
                let earlier = field(row, "started_at")
                    .as_u64()
                    .is_none_or(|known| at.is_some_and(|at| at < known));
                if earlier {
                    set(row, "started_at", json!(at));
                }
                for key in ["pid", "cwd", "tty", "cmux", "resume", "model", "effort", "permission"]
                {
                    if !field(line, key).is_null() {
                        set(row, key, field(line, key).clone());
                    }
                }
                if *field(line, "event") == "seen"
                    && !field(line, "last_at_ms").is_null()
                    && field(row, "ended_at").is_null()
                {
                    set(row, "last_seen_at", field(line, "last_at_ms").clone());
                }
            }
            Some("end") => {
                if field(row, "ended_at")
                    .as_u64()
                    .is_none_or(|known| at.is_some_and(|at| at > known))
                {
                    set(row, "ended_at", json!(at));
                    set(row, "end_reason", field(line, "reason").clone());
                }
            }
            // How the daemon's last resume of it after a crash went.
            Some("resume") => {
                set(
                    row,
                    "last_resume",
                    json!({"at": at, "outcome": field(line, "outcome"), "why": field(line, "why"), "ran_ms": null}),
                );
            }
            Some("resume_exit") => {
                if field(row, "last_resume").is_object() {
                    if let Some(last) = row.get_mut("last_resume") {
                        set(last, "ran_ms", field(line, "ran_ms").clone());
                    }
                }
            }
            _ => {}
        }
    }
    Ok(folded
        .into_values()
        .map(|mut row| {
            let alive = field(&row, "machine").as_str() == Some(local.as_str())
                && field(&row, "pid")
                    .as_u64()
                    .and_then(|pid| u32::try_from(pid).ok())
                    .is_some_and(alive);
            let state = if !field(&row, "ended_at").is_null() {
                "ended"
            } else if alive && *field(&row, "source") == "hook" {
                "live"
            } else {
                "unknown"
            };
            set(&mut row, "state", json!(state));
            row
        })
        .collect())
}

fn alive(pid: u32) -> bool {
    cmux_tui_core::process_resources::process_start(pid).is_some()
}

/// The one session whose id is `id` or starts with it.
fn find(id: &str) -> anyhow::Result<Value> {
    let rows = rows()?;
    let mut matches =
        rows.iter().filter(|row| field(row, "session").as_str().is_some_and(|s| s.starts_with(id)));
    let first = matches.next().ok_or_else(|| anyhow::anyhow!("no session {id}"))?;
    if matches.next().is_some() {
        anyhow::bail!("{id} names more than one session");
    }
    Ok(first.clone())
}

/// One `seen` line for each session on disk the ledger does not have yet.
fn backfill() -> anyhow::Result<usize> {
    let known: std::collections::BTreeSet<(String, String)> = lines()
        .iter()
        .filter_map(|line| {
            Some((
                field(line, "harness").as_str()?.to_string(),
                field(line, "session").as_str()?.to_string(),
            ))
        })
        .collect();
    let home =
        std::env::var_os("HOME").map(PathBuf::from).ok_or_else(|| anyhow::anyhow!("no HOME"))?;
    let mut found = Vec::new();
    backfill_claude(&home, &mut found);
    backfill_codex(&home, &mut found);
    backfill_by_name(
        &home.join(".gemini/antigravity-cli/conversations"),
        "antigravity",
        &mut found,
    );
    backfill_by_name(&home.join(".cursor/chats"), "cursor", &mut found);
    backfill_opencode(&home, &mut found);
    backfill_by_name(&home.join(".pi/agent/sessions"), "pi", &mut found);
    let machine = session_ledger::machine();
    let mut added = 0;
    for (harness, session, cwd, first, last) in found {
        if known.contains(&(harness.to_string(), session.clone())) || !usable_session_id(&session) {
            continue;
        }
        let resume =
            agent_cli(harness).and_then(|cli| cli.resume_argv(&session, &SessionModel::default()));
        session_ledger::append(&json!({
            "v": 1, "event": "seen", "harness": harness, "session": session, "at_ms": first,
            "last_at_ms": last, "pid": null, "cwd": cwd, "tty": null, "machine": machine,
            "cmux": null, "source": "backfill", "reason": null, "resume": resume,
        }))?;
        added += 1;
    }
    let _ = AGENT_CLIS;
    Ok(added)
}

type Found = Vec<(&'static str, String, Option<String>, Option<u64>, Option<u64>)>;

fn times(path: &Path) -> (Option<u64>, Option<u64>) {
    let meta = std::fs::metadata(path).ok();
    let ms = |time: std::io::Result<std::time::SystemTime>| {
        time.ok()
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .and_then(|elapsed| u64::try_from(elapsed.as_millis()).ok())
    };
    (
        meta.as_ref().and_then(|meta| ms(meta.created())),
        meta.as_ref().and_then(|meta| ms(meta.modified())),
    )
}

/// The `cwd` of the first transcript line that has one (first 64 lines).
fn first_cwd(path: &Path) -> Option<String> {
    use std::io::BufRead as _;
    let file = std::fs::File::open(path).ok()?;
    std::io::BufReader::new(file).lines().take(64).map_while(Result::ok).find_map(|line| {
        let value: Value = serde_json::from_str(&line).ok()?;
        value
            .get("cwd")
            .and_then(Value::as_str)
            .or(value.pointer("/payload/cwd").and_then(Value::as_str))
            .map(str::to_string)
    })
}

/// Claude Code: `<config>/projects/<dir>/<session>.jsonl`, for `~/.claude`
/// and every `CLAUDE_CONFIG_DIR`-style account folder beside it.
fn backfill_claude(home: &Path, found: &mut Found) {
    let mut roots = vec![home.join(".claude")];
    if let Some(dir) = std::env::var_os("CLAUDE_CONFIG_DIR") {
        roots.push(PathBuf::from(dir));
    }
    for root in roots {
        for project in std::fs::read_dir(root.join("projects")).into_iter().flatten().flatten() {
            for file in std::fs::read_dir(project.path()).into_iter().flatten().flatten() {
                let path = file.path();
                if path.extension().is_none_or(|ext| ext != "jsonl") {
                    continue;
                }
                let Some(session) = path.file_stem().and_then(|stem| stem.to_str()) else {
                    continue;
                };
                let (first, last) = times(&path);
                found.push(("claude", session.to_string(), first_cwd(&path), first, last));
            }
        }
    }
}

/// Codex: `~/.codex/sessions/YYYY/MM/DD/rollout-<time>-<session>.jsonl`.
fn backfill_codex(home: &Path, found: &mut Found) {
    let root = std::env::var_os("CODEX_HOME").map_or_else(|| home.join(".codex"), PathBuf::from);
    let mut stack = vec![root.join("sessions")];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                stack.push(path);
                continue;
            }
            let Some(stem) = path.file_stem().and_then(|stem| stem.to_str()) else { continue };
            if !stem.starts_with("rollout-") || stem.len() < 36 {
                continue;
            }
            let Some(session) = stem.get(stem.len() - 36..) else { continue };
            let (first, last) = times(&path);
            found.push(("codex", session.to_string(), first_cwd(&path), first, last));
        }
    }
}

/// OpenCode: reads the SQLite store (`$XDG_DATA_HOME/opencode/opencode.db`, or
/// `~/.local/share/opencode/opencode.db`) for active top-level sessions, and also checks the
/// legacy `storage/session` directory layout.
fn backfill_opencode(home: &Path, found: &mut Found) {
    let mut roots = Vec::new();
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        roots.push(PathBuf::from(xdg).join("opencode"));
    }
    let default_root = home.join(".local/share/opencode");
    if !roots.contains(&default_root) {
        roots.push(default_root);
    }
    for root in roots {
        backfill_opencode_db(&root.join("opencode.db"), found);
        backfill_by_name(&root.join("storage/session"), "opencode", found);
    }
}

fn backfill_opencode_db(db_path: &Path, found: &mut Found) {
    use rusqlite::{Connection, OpenFlags};

    if !db_path.is_file() {
        return;
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let Ok(conn) = Connection::open_with_flags(db_path, flags) else {
        return;
    };
    let _ = conn.busy_timeout(std::time::Duration::from_millis(200));
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, directory, time_created, time_updated \
         FROM session \
         WHERE parent_id IS NULL AND time_archived IS NULL",
    ) else {
        return;
    };
    let Ok(rows) = stmt.query_map([], |row| {
        let id: String = row.get(0)?;
        let directory: Option<String> = row.get(1)?;
        let created: Option<i64> = row.get(2)?;
        let updated: Option<i64> = row.get(3)?;
        Ok((id, directory, created, updated))
    }) else {
        return;
    };
    for (id, directory, created, updated) in rows.flatten() {
        let cwd = directory.filter(|dir| !dir.trim().is_empty());
        let first = created.and_then(|ms| u64::try_from(ms).ok());
        let last = updated.and_then(|ms| u64::try_from(ms).ok());
        found.push(("opencode", id, cwd, first, last));
    }
}

/// A CLI whose session store names each session by a file or folder name
/// (its stem) somewhere below `root`.
fn backfill_by_name(root: &Path, harness: &'static str, found: &mut Found) {
    let mut stack = vec![(root.to_path_buf(), 0)];
    while let Some((dir, depth)) = stack.pop() {
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            let Some(stem) = path.file_stem().and_then(|stem| stem.to_str()) else { continue };
            let looks_like_id =
                stem.len() >= 8 && usable_session_id(stem) && stem.contains(['-', '_']);
            if looks_like_id && (harness != "cursor" || path.is_dir()) {
                let (first, last) = times(&path);
                found.push((harness, stem.to_string(), None, first, last));
            } else if path.is_dir() && depth < 3 {
                stack.push((path, depth + 1));
            }
        }
    }
}

/// `value`'s `key`, or null: the ledger's lines and rows are JSON objects read by name.
fn field<'a>(value: &'a Value, key: &str) -> &'a Value {
    value.get(key).unwrap_or(&Value::Null)
}

/// Sets `key` on a row (always an object, built by `json!({...})` in [`rows`]).
fn set(row: &mut Value, key: &str, to: Value) {
    if let Some(fields) = row.as_object_mut() {
        fields.insert(key.to_owned(), to);
    }
}

#[cfg(test)]
#[path = "sessions_cli_tests.rs"]
mod tests;
