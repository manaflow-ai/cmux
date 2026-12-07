//! Shared CLI helpers for Cloud/VM commands, running-chat exec operations, and step runners
//! extracted from the removed Cloud v1 `cloud_start_chat` implementation.

#![cfg(unix)]

use std::collections::HashMap;
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::{GlobalArgs, OutputMode, UsageError};

/// An exec may run without a login profile: the work user's home holds the acpmux socket
/// (`~/.acpmux/acpmux.sock`).
pub(super) const GUEST_PRELUDE: &str = "export HOME=\"${HOME:-/home/cmux}\"; c=cmux-tui; \
    [ -x \"$HOME/.cmux/bin/cmux-tui\" ] && c=\"$HOME/.cmux/bin/cmux-tui\"; ";

/// The longest `--wait` takes by default, and at most.
const DEFAULT_TIMEOUT: Duration = Duration::from_secs(900);
const MAX_TIMEOUT: Duration = Duration::from_secs(4 * 60 * 60);
/// `cmux-tui acp wait`'s own timeout inside one `cloud exec` (the exec stops after 25 s).
const WAIT_SLICE_SECONDS: u64 = 20;
/// The longest one [`status`] waits on the machine (`acp wait` inside one `cloud exec`).
pub(super) const MAX_STATUS_WAIT_SECONDS: u64 = WAIT_SLICE_SECONDS;
/// The newest records `cmux chat read` reads of a chat on a Cloud VM, in one exec.
const READ_EVENTS: u64 = 2000;
/// The pause before asking again when a turn has not started yet.
const NOT_STARTED_PAUSE: Duration = Duration::from_secs(2);
/// The send's read of where the chat runs on the machine, bounded so it never holds the send.
const SESSION_CWD: &str = "echo @@cwd; timeout 5 \"$c\" acp ls --live --machine local --json --fields sessionId,cwd 2>/dev/null; ";

/// Which machine a Cloud chat targets.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Machine {
    /// `--name`: that machine, created when none has the name.
    Named(String),
    /// `--target machine:ID`.
    Target(String),
    /// Neither: a new machine.
    New,
}

/// What a Cloud chat command or MCP tool answers: the result object, or an error object and exit.
#[derive(Debug, PartialEq)]
pub(super) enum Outcome {
    Done(Value),
    Failed { error: Value, exit: i32 },
}

/// One run of this binary: its exit code and what it printed.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Ran {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
}

/// How CLI steps run: this binary in a child process, or a fake in tests.
pub(super) trait Runner {
    fn cmux(&mut self, args: &[String]) -> Ran;
    fn pause(&mut self, duration: Duration);
    fn now(&mut self) -> Instant;
    /// Up to `max` for `id`'s pushed state to settle (`vm_ready/state_push.rs`): its status, else None.
    fn wait_state(&mut self, id: &str, team: Option<&str>, max: Duration) -> Option<String> {
        let _ = (id, team);
        self.pause(max);
        None
    }
    /// [`Runner::cmux`], ended at `until`: a child still running then is killed.
    fn cmux_by(&mut self, args: &[String], until: Instant) -> Ran {
        let _ = until;
        self.cmux(args)
    }
}

pub(super) struct SelfRunner {
    globals: Vec<String>,
    global: GlobalArgs,
}

impl SelfRunner {
    pub(super) fn new(global: &GlobalArgs) -> Self {
        Self { globals: forwarded_globals(global), global: global.clone() }
    }

    fn step(&self, args: &[String]) -> Result<cmux_process::Command, Ran> {
        let exe = std::env::current_exe().map_err(|error| Ran {
            code: 127,
            stdout: String::new(),
            stderr: error.to_string(),
        })?;
        // A step reads the app's own words (vm_words.rs), whatever the command prints.
        let mut command = cmux_process::Command::new(exe);
        command.env(super::vm_words::STEP_ENV, "1").args(&self.globals).args(args);
        Ok(command)
    }
}

/// This binary as the runner of another command's steps, reaching the same app.
pub(super) fn self_runner(global: &GlobalArgs) -> impl Runner {
    SelfRunner::new(global)
}

impl Runner for SelfRunner {
    fn cmux(&mut self, args: &[String]) -> Ran {
        let mut command = match self.step(args) {
            Ok(command) => command,
            Err(ran) => return ran,
        };
        match command.output() {
            Ok(output) => Ran {
                code: output.status.code().unwrap_or(1),
                stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
                stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
            },
            Err(error) => Ran { code: 127, stdout: String::new(), stderr: error.to_string() },
        }
    }

    fn cmux_by(&mut self, args: &[String], until: Instant) -> Ran {
        match self.step(args) {
            Ok(command) => output_by(command, until),
            Err(ran) => ran,
        }
    }

    fn pause(&mut self, duration: Duration) {
        std::thread::sleep(duration);
    }

    fn wait_state(&mut self, id: &str, team: Option<&str>, max: Duration) -> Option<String> {
        super::vm_ready::state_push::wait(&self.global, id, team, max)
    }

    fn now(&mut self) -> Instant {
        Instant::now()
    }
}

/// A new machine's generated name.
pub(in crate::cli) fn fresh_machine_name() -> String {
    cmux_cloud_machine::record::chat_machine_name(&uuid::Uuid::new_v4().simple().to_string())
}

/// The globals a step needs to reach the same app.
pub(in crate::cli) fn forwarded_globals(global: &GlobalArgs) -> Vec<String> {
    let mut words = Vec::new();
    if let Some(socket) = &global.app_socket {
        words.extend(["--app-socket".to_owned(), socket.display().to_string()]);
    }
    if let Some(socket) = &global.socket {
        words.extend(["--socket".to_owned(), socket.display().to_string()]);
    }
    words
}

/// Every global a step run as the caller is given: [`forwarded_globals`], `--session`, `--machine` and the key.
pub(super) fn caller_globals(global: &GlobalArgs) -> Vec<String> {
    let mut globals = forwarded_globals(global);
    if let Some(session) = &global.session {
        globals.extend(["--session".to_owned(), session.clone()]);
    }
    if let Some(machine) = &global.machine {
        globals.extend(["--machine".to_owned(), machine.clone()]);
    }
    if let Some(key) = &global.idempotency_key {
        globals.extend(["--idempotency-key".to_owned(), key.clone()]);
    }
    globals
}

/// The app's machine list this process read last with [`app_machines`], and when it asked.
static LAST_LIST: Mutex<Option<(Instant, Ran)>> = Mutex::new(None);
const LIST_REUSE: Duration = Duration::from_secs(2);

fn lock_list() -> std::sync::MutexGuard<'static, Option<(Instant, Ran)>> {
    LAST_LIST.lock().unwrap_or_else(PoisonError::into_inner)
}

fn list_machines_args() -> Vec<String> {
    ["cloud", "list-machines", "--json"].into_iter().map(str::to_owned).collect()
}

/// Whether the app is signed in to cmux Cloud now, as its own machine list answers.
pub(super) fn app_signed_in(global: &GlobalArgs) -> bool {
    app_machines(global)
        .is_ok_and(|listed| listed.pointer("/account/signed_in") != Some(&Value::Bool(false)))
}

/// The app's `cloud list-machines` answer, or its error. Reuses a reading taken within [`LIST_REUSE`].
pub(super) fn app_machines(global: &GlobalArgs) -> Result<Value, Value> {
    let now = Instant::now();
    if let Some(ran) = lock_list()
        .as_ref()
        .filter(|(asked, _)| now.saturating_duration_since(*asked) < LIST_REUSE)
        .map(|(_, ran)| ran.clone())
    {
        return step_result(&ran);
    }
    let mut runner = SelfRunner::new(global);
    let ran = runner.cmux(&list_machines_args());
    if ran.code == 0 {
        *lock_list() = Some((now, ran.clone()));
    }
    step_result(&ran)
}

/// One app Cloud verb run as this binary's own `--json` step: its `result`, or its error object.
pub(super) fn app_step(global: &GlobalArgs, args: &[String]) -> Result<Value, Value> {
    app_step_with_options(global, args, false)
}

/// Runs one app verb, optionally asking `action.run` to join an existing keyed run without
/// claiming a missing key.
pub(super) fn app_step_with_options(
    global: &GlobalArgs,
    args: &[String],
    join_only: bool,
) -> Result<Value, Value> {
    let mut globals = forwarded_globals(global);
    if let Some(key) = &global.idempotency_key {
        globals.extend(["--idempotency-key".to_owned(), key.clone()]);
    }
    let mut runner = SelfRunner { globals, global: global.clone() };
    let mut args = args.to_vec();
    if join_only {
        args.push("--join-only".to_owned());
    }
    args.push("--json".to_owned());
    step_result(&runner.cmux(&args))
}

/// One app Cloud verb run as this binary's own `--json` step with every one of the caller's globals.
pub(super) fn app_step_as_caller(global: &GlobalArgs, args: &[String]) -> Ran {
    let mut runner = SelfRunner { globals: caller_globals(global), global: global.clone() };
    let mut args = args.to_vec();
    args.push("--json".to_owned());
    runner.cmux(&args)
}

/// A step's printed JSON: the whole text, or else its last line that is JSON.
pub(super) fn step_json(text: &str) -> Option<Value> {
    let text = text.trim();
    serde_json::from_str::<Value>(text).ok().or_else(|| {
        text.lines().rev().find_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
    })
}

/// The app's answer to one `--json` step: its `result`, or its error object.
pub(super) fn step_result(ran: &Ran) -> Result<Value, Value> {
    if ran.code == 0
        && let Some(value) = step_json(&ran.stdout)
    {
        return Ok(value.get("result").cloned().unwrap_or(value));
    }
    let error = step_json(&ran.stderr)
        .or_else(|| step_json(&ran.stdout))
        .filter(|value| value.get("code").is_some() || value.get("message").is_some())
        .unwrap_or_else(|| {
            let text = if ran.stderr.trim().is_empty() { &ran.stdout } else { &ran.stderr };
            json!({"code": "step.failed", "message": text.trim()})
        });
    Err(error)
}

/// Lifts `--json`, `--jsonl`, and `--quiet` out of `rest` into `output`, leaving flag values
/// (for flags in `takes_value`) and words after `--` untouched.
pub(super) fn lift_output_of(
    rest: &[String],
    output: &mut OutputMode,
    takes_value: &[&str],
) -> Vec<String> {
    let mut words = Vec::new();
    let mut value_next = false;
    let mut text = false;
    for word in rest {
        if text || value_next {
            value_next = false;
            words.push(word.clone());
            continue;
        }
        match word.as_str() {
            "--json" => *output = OutputMode::Json,
            "--jsonl" => *output = OutputMode::JsonLines,
            "--quiet" => *output = OutputMode::Quiet,
            _ => {
                text = word == "--";
                value_next = takes_value.contains(&word.as_str());
                words.push(word.clone());
            }
        }
    }
    words
}

/// `--effort`'s or `--mode`'s word: 1 to 64 letters, digits, `.`, `_` or `-`, not starting with `-`.
pub(in crate::cli) fn setting_word(flag: &str, word: &str) -> Result<String, UsageError> {
    let value = word.trim();
    let ok = (1..=64).contains(&value.len())
        && !value.starts_with('-')
        && value.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c));
    if ok {
        Ok(value.to_owned())
    } else {
        let example = if flag == "--effort" { "low, medium, high, xhigh or max" } else { "plan" };
        Err(UsageError::new(format!("{flag} {word:?}: a value such as {example}")))
    }
}

/// `--size`: a Cloud size ladder name (`sm`, `md`, `lg`, `xl`, or `2xl`).
pub(in crate::cli) fn size_word(word: &str) -> Result<String, UsageError> {
    match word.trim() {
        size @ ("sm" | "md" | "lg" | "xl" | "2xl") => Ok(size.to_owned()),
        value => Err(UsageError::new(format!("--size {value:?}: use sm, md, lg, xl or 2xl"))),
    }
}

/// `--snapshot ID` and `--team ID`: 1 to 128 ASCII letters, digits, `_`, `-` and `.`.
pub(in crate::cli) fn option_id(flag: &str, word: &str) -> Result<String, UsageError> {
    let word = word.trim();
    if (1..=128).contains(&word.len())
        && word.chars().all(|ch| ch.is_ascii_alphanumeric() || "_-.".contains(ch))
    {
        Ok(word.to_owned())
    } else {
        Err(UsageError::new(format!("{flag} {word:?}: an id (letters, digits, _, - and .)")))
    }
}

/// One word for a POSIX shell. A word that starts with `=` is quoted too:
/// zsh expands a bare `=name` to the path of `name`.
pub(in crate::cli) fn shell_quote(text: &str) -> String {
    if !text.is_empty()
        && !text.starts_with('=')
        && text.chars().all(|ch| ch.is_ascii_alphanumeric() || "-_./:@=+,".contains(ch))
    {
        return text.to_owned();
    }
    format!("'{}'", text.replace('\'', "'\\''"))
}

/// The `@@name` sections a step's script printed: `@@exit 0` is the section `exit` with `0`.
pub(in crate::cli) fn sections(stdout: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let mut current: Option<String> = None;
    for line in stdout.lines() {
        if let Some(header) = line.strip_prefix("@@") {
            let (name, rest) = header.split_once(' ').unwrap_or((header, ""));
            out.insert(name.to_owned(), rest.to_owned());
            current = Some(name.to_owned());
            continue;
        }
        if let Some(name) = &current {
            let text: &mut String = out.entry(name.clone()).or_default();
            if !text.is_empty() {
                text.push('\n');
            }
            text.push_str(line);
        }
    }
    out
}

/// The follow-up commands for a Cloud VM chat.
pub(super) fn follow_ups(machine: &str, session: &str) -> Value {
    let on = |verb: &str| {
        format!(
            "cmux cloud chat {verb} --target machine:{machine} --session {}",
            shell_quote(session)
        )
    };
    json!({
        "send": format!("cmux chat send {session} 'PROMPT' --wait"),
        "cd": format!("cmux chat cd {session} DIR|--repo OWNER/NAME"),
        "status": format!("{} --wait {WAIT_SLICE_SECONDS}", on("status")),
        "last": on("last"),
    })
}

/// `cloud exec` of `script` on `machine`: its stdout, or the error.
pub(super) fn exec(runner: &mut dyn Runner, machine: &str, script: &str) -> Result<String, Value> {
    let args = vec![
        "cloud".to_owned(),
        "exec".to_owned(),
        "--target".to_owned(),
        format!("machine:{machine}"),
        "--command".to_owned(),
        script.to_owned(),
        "--json".to_owned(),
    ];
    let result = step_result(&runner.cmux(&args))?;
    Ok(result.get("stdout").and_then(Value::as_str).unwrap_or_default().to_owned())
}

fn at<'a>(value: &'a Value, key: &str) -> &'a Value {
    const NULL: &Value = &Value::Null;
    value.get(key).unwrap_or(NULL)
}

fn failed(code: &str, message: impl Into<String>, details: Value, exit: i32) -> Outcome {
    Outcome::Failed {
        error: json!({"code": code, "message": message.into(), "details": details,
                      "retryable": false}),
        exit,
    }
}

struct Turn {
    seq: u64,
    ended: bool,
    status: String,
    value: Value,
}

impl Turn {
    fn failed(&self) -> bool {
        matches!(self.status.as_str(), "failed" | "error" | "cancelled" | "outcome_unknown")
            || self.value.get("error").is_some_and(|error| !error.is_null())
    }
}

fn last_turn(history: Option<&String>) -> Option<Turn> {
    let value: Value = serde_json::from_str(history?.trim()).ok()?;
    let turn = at(&value, "turns").as_array()?.last()?.clone();
    Some(Turn {
        seq: at(&turn, "seq").as_u64().unwrap_or(0),
        ended: turn.get("endedAt").is_some_and(|at| !at.is_null()),
        status: at(&turn, "status").as_str().unwrap_or("completed").to_owned(),
        value: turn,
    })
}

fn reply(last: Option<&String>) -> Option<String> {
    let value: Value = serde_json::from_str(last?.trim()).ok()?;
    at(&value, "replies").as_array()?.last()?.as_str().map(str::to_owned)
}

fn session_cwd(listed: Option<&String>, session: &str) -> Option<String> {
    let value: Value = serde_json::from_str(listed?.trim()).ok()?;
    let rows = value.get("sessions").unwrap_or(&value).as_array()?;
    rows.iter()
        .find(|row| ["sessionId", "id"].iter().any(|key| at(row, key).as_str() == Some(session)))
        .and_then(|row| at(row, "cwd").as_str())
        .filter(|cwd| cwd.starts_with('/'))
        .map(str::to_owned)
}

fn turn_failure_message(turn: &Turn) -> String {
    let error = turn.value.get("error");
    let detail = error
        .and_then(Value::as_str)
        .or_else(|| error.and_then(|error| error.get("message")).and_then(Value::as_str))
        .map(str::trim)
        .filter(|text| !text.is_empty());
    match detail {
        Some(detail) => super::wire::sanitize_remote_text(detail),
        None => format!("the chat's turn ended with status {}", turn.status),
    }
}

/// `cloud chat send` / `cloud_chat_send`: sends the next prompt to a running chat without waiting.
pub(super) fn send(
    runner: &mut dyn Runner,
    machine_id: &str,
    session: &str,
    prompt: &str,
) -> Outcome {
    super::last_chat::remember(session, Some(machine_id));
    let mut answer = json!({
        "machine_id": machine_id,
        "target": format!("machine:{machine_id}"),
        "session_id": session,
        "follow_up": follow_ups(machine_id, session),
    });
    let sid = shell_quote(session);
    let quoted = shell_quote(prompt);
    let script = format!(
        "{GUEST_PRELUDE}echo @@history; \"$c\" acp history {sid} --json -n 1 2>&1; \
         echo @@send; printf '%s' {quoted} | \"$c\" acp send --no-wait {sid} - 2>&1; \
         x=$?; echo \"@@exit $x\"; {SESSION_CWD}"
    );
    let stdout = match exec(runner, machine_id, &script) {
        Ok(stdout) => stdout,
        Err(error) => {
            let message = at(&error, "message").as_str().unwrap_or("cloud exec failed");
            return failed(
                "chat.unreachable",
                format!("the chat's machine did not answer: {message}"),
                json!({"answer": answer, "app": error}),
                1,
            );
        }
    };
    let reported = sections(&stdout);
    let baseline = last_turn(reported.get("history")).map_or(0, |turn| turn.seq);
    if reported.get("exit").map(String::as_str).map(str::trim) != Some("0") {
        let output = reported.get("send").cloned().unwrap_or_default();
        return failed(
            "chat.send_failed",
            format!("the prompt did not reach the chat: {}", output.trim()),
            json!({"answer": answer}),
            1,
        );
    }
    answer.set("sent", json!(true));
    answer.set("after", json!(baseline));
    if let Some(cwd) = session_cwd(reported.get("cwd"), session) {
        answer.set("cwd", json!(cwd));
    }
    if let Some(delivery) = reported.get("send").map(|text| text.trim()).filter(|t| !t.is_empty()) {
        answer.set("delivery", json!(delivery));
    }
    Outcome::Done(answer)
}

/// `cloud chat status|last`: the newest turn after `after` (any without it), waited on up to
/// `wait_seconds`.
pub(super) fn status(
    runner: &mut dyn Runner,
    machine_id: &str,
    session: &str,
    after: Option<u64>,
    wait_seconds: u64,
) -> Outcome {
    let sid = shell_quote(session);
    let wait = match wait_seconds.min(MAX_STATUS_WAIT_SECONDS) {
        0 => String::new(),
        slice => {
            format!("\"$c\" acp wait {sid} --timeout {slice} >/dev/null 2>&1; echo \"@@wait $?\"; ")
        }
    };
    let script = format!(
        "{GUEST_PRELUDE}{wait}echo @@history; \"$c\" acp history {sid} --json -n 1 2>&1; \
         echo @@last; \"$c\" acp last {sid} --json 2>&1; echo \"@@lastexit $?\""
    );
    let mut answer = json!({
        "machine_id": machine_id,
        "target": format!("machine:{machine_id}"),
        "session_id": session,
        "follow_up": follow_ups(machine_id, session),
    });
    let polled = match exec(runner, machine_id, &script) {
        Ok(stdout) => sections(&stdout),
        Err(error) => {
            let message = at(&error, "message").as_str().unwrap_or("cloud exec failed");
            return failed(
                "chat.unreachable",
                format!("the chat's machine did not answer: {message}"),
                json!({"answer": answer, "app": error}),
                1,
            );
        }
    };
    let newest = last_turn(polled.get("history"));
    if newest.is_none() && !polled.get("history").is_some_and(|text| text.contains("\"turns\"")) {
        return failed(
            "chat.lost",
            "the chat's session on the machine does not answer",
            json!({"answer": answer, "history": polled.get("history")}),
            1,
        );
    }
    let turn = newest.filter(|turn| after.is_none_or(|after| turn.seq > after));
    let waited = polled.get("wait").map(|code| code.trim().to_owned()).unwrap_or_default();
    let state = match &turn {
        Some(turn) if turn.ended && turn.failed() => "failed",
        Some(turn) if turn.ended => "ended",
        _ if waited == "2" => "permission_waiting",
        Some(_) => "running",
        None => "starting",
    };
    answer.set("state", json!(state));
    if let Some(turn) = &turn {
        answer.set("turn", turn.value.clone());
        if state == "failed" {
            answer.set("message", json!(turn_failure_message(turn)));
        }
        if turn.ended
            && polled.get("lastexit").map(|code| code.trim()) == Some("0")
            && let Some(text) = reply(polled.get("last"))
        {
            answer.set("reply", json!(text));
        }
    }
    Outcome::Done(answer)
}

/// `cmux chat send SESSION` for a chat on a Cloud VM (`chat_send.rs`).
pub(super) fn send_existing(
    global: &GlobalArgs,
    machine_id: &str,
    session: &str,
    prompt: String,
    wait: bool,
    timeout: Option<Duration>,
) -> i32 {
    let mut runner = SelfRunner::new(global);
    let outcome = match send(&mut runner, machine_id, session, &prompt) {
        Outcome::Done(answer) if wait => {
            let after = answer.get("after").and_then(Value::as_u64);
            let limit = timeout.unwrap_or(DEFAULT_TIMEOUT).min(MAX_TIMEOUT);
            wait_on(&mut runner, machine_id, session, after, limit)
        }
        other => other,
    };
    report(&outcome, global.output)
}

/// `cmux chat read SESSION` for a chat on a Cloud VM (`chat_send.rs`).
pub(super) fn read_existing(
    global: &GlobalArgs,
    machine_id: &str,
    session: &str,
    after: u64,
    limit: usize,
) -> i32 {
    let mut runner = SelfRunner::new(global);
    let script = format!(
        "{GUEST_PRELUDE}echo @@events; \"$c\" acp tail {sid} --last {READ_EVENTS} 2>&1; echo \"@@exit $?\"",
        sid = shell_quote(session),
    );
    let outcome = match exec(&mut runner, machine_id, &script) {
        Err(error) => Outcome::Failed { error, exit: 1 },
        Ok(stdout) => {
            let found = sections(&stdout);
            let text = found.get("events").map_or("", String::as_str);
            if found.get("exit").map(|code| code.trim()) != Some("0") {
                failed(
                    "chat.read_failed",
                    format!(
                        "chat {session} on vm:{machine_id} could not be read: {}",
                        super::wire::sanitize_remote_text(text.trim())
                    ),
                    json!({"machine_id": machine_id, "session_id": session}),
                    1,
                )
            } else {
                let events: Vec<Value> = text
                    .lines()
                    .filter_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
                    .filter(|event| event.get("seq").and_then(Value::as_u64).is_some())
                    .collect();
                let first =
                    events.first().and_then(|event| event.get("seq")).and_then(Value::as_u64);
                let more_before =
                    events.len() as u64 >= READ_EVENTS && first.is_some_and(|seq| seq > 1);
                let mut page = super::agents::chat::page_of_events(
                    session,
                    &events,
                    after,
                    limit,
                    more_before,
                );
                page.set("machine_id", json!(machine_id));
                Outcome::Done(page)
            }
        }
    };
    match outcome {
        Outcome::Done(page) => super::wire::print_local_success(&page, global.output),
        Outcome::Failed { error, exit } => {
            super::wire::print_local_error(&error, global.output, exit)
        }
    }
}

/// `cmux chat wait SESSION` for a chat on a Cloud VM (`chat_send.rs`).
pub(super) fn wait_existing(
    global: &GlobalArgs,
    machine_id: &str,
    session: &str,
    timeout: Duration,
) -> i32 {
    let mut runner = SelfRunner::new(global);
    let outcome = wait_on(&mut runner, machine_id, session, Some(0), timeout.min(MAX_TIMEOUT));
    report(&outcome, global.output)
}

fn wait_on(
    runner: &mut dyn Runner,
    machine_id: &str,
    session: &str,
    after: Option<u64>,
    timeout: Duration,
) -> Outcome {
    let began = runner.now();
    let deadline = began.checked_add(timeout).unwrap_or(began);
    loop {
        let left = deadline.saturating_duration_since(runner.now());
        let slice = left.as_secs().min(WAIT_SLICE_SECONDS);
        if slice == 0 {
            return failed(
                "chat.wait_timeout",
                format!("the chat did not finish within {} s", timeout.as_secs()),
                json!({
                    "answer": {
                        "machine_id": machine_id,
                        "target": format!("machine:{machine_id}"),
                        "session_id": session,
                        "timed_out": true,
                        "follow_up": follow_ups(machine_id, session),
                    }
                }),
                3,
            );
        }
        match status(runner, machine_id, session, after, slice) {
            Outcome::Failed { error, exit } => return Outcome::Failed { error, exit },
            Outcome::Done(answer) => match answer.get("state").and_then(Value::as_str) {
                Some("ended") => return Outcome::Done(answer),
                Some("failed") => {
                    let message = answer
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or("the chat's turn failed")
                        .to_string();
                    return failed("chat.turn_failed", message, answer, 1);
                }
                Some("permission_waiting") => {
                    return failed(
                        "chat.permission_waiting",
                        "the agent is waiting on a permission in the cmux app",
                        json!({"answer": answer}),
                        2,
                    );
                }
                Some("starting") => {
                    let pause =
                        deadline.saturating_duration_since(runner.now()).min(NOT_STARTED_PAUSE);
                    if !pause.is_zero() {
                        runner.pause(pause);
                    }
                }
                _ => {}
            },
        }
    }
}

fn report(outcome: &Outcome, output: OutputMode) -> i32 {
    match outcome {
        Outcome::Done(answer) => match output {
            OutputMode::Human => {
                if let Some(reply) = answer.get("reply").and_then(Value::as_str) {
                    println!("{}", super::wire::sanitize_remote_text(reply));
                } else {
                    let session = answer.get("session_id").and_then(Value::as_str).unwrap_or("");
                    let machine = answer.get("machine_id").and_then(Value::as_str).unwrap_or("");
                    println!("sent to {session} on vm:{machine}");
                }
                0
            }
            OutputMode::Quiet => 0,
            _ => super::wire::print_local_success(answer, output),
        },
        Outcome::Failed { error, exit } => super::wire::print_local_error(error, output, *exit),
    }
}

/// Runs `command` in its own process group, bounded by `until`: a child still running past
/// `until` is killed with its whole group and answers exit 124.
fn output_by(mut command: cmux_process::Command, until: Instant) -> Ran {
    const PAST_DEADLINE: i32 = 124;
    const EXIT_CHECK_SLICE: Duration = Duration::from_millis(50);

    let timed_out = || Ran {
        code: PAST_DEADLINE,
        stdout: String::new(),
        stderr:
            json!({"code": "step.timeout", "message": "--timeout ran out: the step was stopped"})
                .to_string(),
    };

    if Instant::now() >= until {
        return timed_out();
    }
    keep_children();
    command
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::piped())
        .process_group(0);
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(error) => return Ran { code: 127, stdout: String::new(), stderr: error.to_string() },
    };
    let mut pipes: Vec<Pipe> =
        [child.stdout.take().map(Pipe::of), child.stderr.take().map(Pipe::of)]
            .into_iter()
            .flatten()
            .collect();
    let mut exited = false;
    loop {
        if !exited && child.exited_within(Duration::ZERO).unwrap_or(false) {
            exited = true;
            kill_group(&mut child);
        }
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() || pipes.iter().all(|pipe| pipe.ended) {
            break;
        }
        read_ready(&mut pipes, left.min(EXIT_CHECK_SLICE));
    }
    if !exited {
        let left = until.saturating_duration_since(Instant::now());
        exited = child.exited_within(left).unwrap_or(false);
    }
    kill_group(&mut child);
    let status = child.wait().ok().filter(|_| exited);
    let ended = pipes.iter().all(|pipe| pipe.ended);
    let mut text = pipes.into_iter().map(|pipe| String::from_utf8_lossy(&pipe.read).into_owned());
    let (stdout, stderr) = (text.next().unwrap_or_default(), text.next().unwrap_or_default());
    match status {
        Some(status) if ended => Ran { code: status.code().unwrap_or(1), stdout, stderr },
        _ if Instant::now() < until => {
            let error = json!({
                "code": "step.unwaited",
                "message": format!("the step ended but its exit could not be read: {stderr}"),
            });
            Ran { code: 1, stdout, stderr: error.to_string() }
        }
        _ => timed_out(),
    }
}

fn keep_children() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        if !cmux_tui_platform::ended_children::keep_their_ids() {
            let _ = crate::carrier::tunnel::reap_own_children();
        }
    });
}

struct Pipe {
    fd: std::os::fd::OwnedFd,
    read: Vec<u8>,
    ended: bool,
}

impl Pipe {
    fn of(pipe: impl Into<std::os::fd::OwnedFd>) -> Self {
        Self { fd: pipe.into(), read: Vec::new(), ended: false }
    }
}

fn read_ready(pipes: &mut [Pipe], wait: Duration) {
    use std::os::fd::AsRawFd as _;
    let mut open: Vec<&mut Pipe> = pipes.iter_mut().filter(|pipe| !pipe.ended).collect();
    let mut polled: Vec<libc::pollfd> = open
        .iter()
        .map(|pipe| libc::pollfd { fd: pipe.fd.as_raw_fd(), events: libc::POLLIN, revents: 0 })
        .collect();
    let millis = libc::c_int::try_from(wait.as_millis()).unwrap_or(libc::c_int::MAX);
    let count = libc::nfds_t::try_from(polled.len()).unwrap_or(0);
    // SAFETY: `polled` holds `count` live pollfds for descriptors `pipes` owns.
    if unsafe { libc::poll(polled.as_mut_ptr(), count, millis) } <= 0 {
        return;
    }
    let mut buffer = [0u8; 16 * 1024];
    for (polled, pipe) in polled.iter().zip(open.iter_mut()) {
        if polled.revents == 0 {
            continue;
        }
        // SAFETY: a read into a live buffer of its own length from a descriptor `pipe` owns.
        let read =
            unsafe { libc::read(pipe.fd.as_raw_fd(), buffer.as_mut_ptr().cast(), buffer.len()) };
        match usize::try_from(read) {
            Ok(0) => pipe.ended = true,
            Ok(read) => pipe.read.extend_from_slice(buffer.get(..read).unwrap_or(&buffer)),
            Err(_) if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted => {
            }
            Err(_) => pipe.ended = true,
        }
    }
}

fn kill_group(child: &mut cmux_process::Child) {
    if let Ok(pid) = libc::pid_t::try_from(child.id())
        && pid > 0
    {
        // SAFETY: killpg on a group this runner made for a child it has not reaped.
        unsafe {
            libc::killpg(pid, libc::SIGKILL);
        }
    }
    let _ = child.kill();
}
