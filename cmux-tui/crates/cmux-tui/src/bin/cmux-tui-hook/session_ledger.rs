//! The agent session ledger (docs/program-resume.md, "Session ledger"): one
//! append-only line per agent session start and end, written by the hook
//! helper for every agent CLI whose hooks cmux installed, inside a cmux pane
//! or not, and the OSC 7577 report of the session's resume command to the
//! pane the CLI runs in when that pane gave it a token.
//!
//! The store is `~/.cmux/sessions/<machine>.jsonl` (`CMUX_SESSIONS_DIR`
//! overrides the folder): the folder 0700, the file 0600, each line one
//! `write` on an `O_APPEND` descriptor, so hooks of concurrent sessions never
//! interleave. A line holds ids, times, the directory and the resume argv;
//! never a prompt, an environment or a token.

#![allow(dead_code)] // the standalone helper uses the writer only

use base64::Engine as _;
use serde_json::{Value, json};
use sha2::Digest as _;

#[path = "session_model.rs"]
mod session_model;
pub(crate) use session_model::SessionModel;

/// One agent CLI: how its hooks name it, the programs that run it, how its
/// session resumes, and which hook events start and end a session.
#[derive(Debug, Clone, Copy)]
pub(crate) struct AgentCli {
    /// The hook source (`cmux-tui-hooks` provider id).
    pub(crate) id: &'static str,
    /// The person-facing name.
    pub(crate) name: &'static str,
    /// The program names that run it.
    pub(crate) programs: &'static [&'static str],
    /// The resume argv before the session id, and after it.
    resume: (&'static [&'static str], &'static [&'static str]),
    start_events: &'static [&'static str],
    end_events: &'static [&'static str],
    /// End reasons that mean the person ended the session (then the OSC
    /// 7577 record is cleared; any other end keeps it for a resume).
    user_exit: &'static [&'static str],
}

impl AgentCli {
    /// The argv that resumes `session` on its model, effort and permission
    /// mode (`model`), when the id is usable.
    pub(crate) fn resume_argv(&self, session: &str, model: &SessionModel) -> Option<Vec<String>> {
        if !usable_session_id(session) {
            return None;
        }
        let (before, after) = self.resume;
        Some(
            before
                .iter()
                .map(|word| (*word).to_string())
                .chain([session.to_string()])
                .chain(after.iter().map(|word| (*word).to_string()))
                .chain(model.resume_flags(self.id))
                .collect(),
        )
    }
}

const START: &[&str] = &["SessionStart"];
const END: &[&str] = &["SessionEnd"];
const CLAUDE_USER_EXIT: &[&str] = &["prompt_input_exit", "logout"];
const GENERIC_USER_EXIT: &[&str] = &["prompt_input_exit", "logout", "exit", "user_exit", "quit"];

/// Every agent CLI cmux knows, with its resume command (checked against each
/// CLI's own help, 2026-12-02).
pub(crate) const AGENT_CLIS: &[AgentCli] = &[
    AgentCli {
        id: "claude",
        name: "Claude Code",
        programs: &["claude"],
        resume: (&["claude", "--resume"], &[]),
        start_events: START,
        end_events: END,
        user_exit: CLAUDE_USER_EXIT,
    },
    AgentCli {
        id: "codex",
        name: "Codex",
        programs: &["codex"],
        resume: (&["codex", "resume"], &[]),
        start_events: START,
        end_events: END,
        user_exit: GENERIC_USER_EXIT,
    },
    AgentCli {
        id: "gemini",
        name: "Gemini CLI",
        programs: &["gemini"],
        resume: (&["gemini", "--resume"], &[]),
        start_events: START,
        end_events: END,
        user_exit: GENERIC_USER_EXIT,
    },
    AgentCli {
        id: "antigravity",
        name: "Antigravity",
        programs: &["agy"],
        resume: (&["agy", "--conversation"], &[]),
        start_events: START,
        end_events: END,
        user_exit: GENERIC_USER_EXIT,
    },
    AgentCli {
        id: "cursor",
        name: "Cursor Agent",
        programs: &["cursor-agent"],
        resume: (&["cursor-agent", "--resume"], &[]),
        start_events: &["sessionStart"],
        end_events: &["sessionEnd"],
        user_exit: GENERIC_USER_EXIT,
    },
    AgentCli {
        id: "opencode",
        name: "OpenCode",
        programs: &["opencode"],
        resume: (&["opencode", "--session"], &[]),
        start_events: &["session.created", "SessionStart"],
        end_events: &["session.deleted", "SessionEnd"],
        user_exit: GENERIC_USER_EXIT,
    },
    AgentCli {
        id: "pi",
        name: "Pi",
        programs: &["pi"],
        resume: (&["pi", "--session"], &[]),
        start_events: &["session_start", "SessionStart"],
        end_events: &["session_shutdown", "SessionEnd"],
        user_exit: GENERIC_USER_EXIT,
    },
    AgentCli {
        id: "amp",
        name: "Amp",
        programs: &["amp"],
        resume: (&["amp", "threads", "continue"], &[]),
        start_events: &["session.start", "SessionStart"],
        end_events: &["session.end", "SessionEnd"],
        user_exit: GENERIC_USER_EXIT,
    },
    AgentCli {
        id: "muse",
        name: "Muse",
        programs: &["muse"],
        resume: (&["muse", "resume"], &[]),
        start_events: START,
        end_events: END,
        user_exit: GENERIC_USER_EXIT,
    },
];

/// The CLI of hook source `id`.
pub(crate) fn agent_cli(id: &str) -> Option<&'static AgentCli> {
    AGENT_CLIS.iter().find(|cli| cli.id == id || cli.programs.contains(&id))
}

/// An id a resume command may carry: 1-128 of `[A-Za-z0-9_.:-]`, not
/// starting with `-`.
pub(crate) fn usable_session_id(id: &str) -> bool {
    (1..=128).contains(&id.len())
        && !id.starts_with('-')
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.:-".contains(&b))
}

#[allow(unused_imports)] // `ledger_dir`: the `cmux sessions` CLI only
pub(crate) use cmux_tui_core::session_ledger::{append, dir as ledger_dir, machine, now_ms};

/// The CLI process a hook runs under: the first ancestor of this helper
/// that is not a shell.
fn cli_pid() -> Option<u32> {
    #[cfg(unix)]
    {
        // SAFETY: getppid has no preconditions.
        let mut pid = u32::try_from(unsafe { libc::getppid() }).ok()?;
        for _ in 0..8 {
            let name = cmux_tui_core::platform::process_executable(pid)?;
            let base = name.rsplit('/').next().unwrap_or(&name).trim_start_matches('-');
            if !matches!(base, "sh" | "bash" | "zsh" | "dash" | "ksh" | "fish" | "env") {
                return Some(pid);
            }
            pid = cmux_tui_core::process_resources::parent_process(pid)?;
        }
        None
    }
    #[cfg(not(unix))]
    {
        None
    }
}

/// The model, effort and permission mode of the session the hook of `cli`
/// reports, from its payload `native` and the argv of its process `pid`.
fn session_model_of(cli: &AgentCli, native: &Value, pid: Option<u32>) -> SessionModel {
    let argv = pid
        .and_then(|pid| cmux_tui_core::platform::process_launch(pid, &[]))
        .map(|job| job.argv)
        .unwrap_or_default();
    let settings = (cli.id == "antigravity").then(session_model::agy_settings).flatten();
    SessionModel::read(cli.id, native, &argv, settings.as_ref())
}

fn payload_str<'a>(native: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter().find_map(|key| native.get(*key).and_then(Value::as_str)).filter(|s| !s.is_empty())
}

const SESSION_KEYS: &[&str] =
    &["session_id", "sessionId", "conversation_id", "conversationId", "thread_id"];
const CWD_KEYS: &[&str] = &["cwd", "workspace_root", "project_dir", "directory", "worktree"];

fn has_parent_session(native: &Value) -> bool {
    native
        .get("context")
        .and_then(|ctx| ctx.get("parent_session_id"))
        .and_then(Value::as_str)
        .is_some_and(|s| !s.is_empty())
}

/// Extracts the resumable top-level session id from a one-shot hook payload or a plugin-stream
/// payload (`{ event, context: { session_id, root_session_id, parent_session_id, ... } }`).
pub(crate) fn payload_session(native: &Value) -> Option<&str> {
    if let Some(id) = payload_str(native, SESSION_KEYS) {
        return Some(id);
    }
    let ctx = native.get("context")?;
    if has_parent_session(native)
        && let Some(root) = payload_str(ctx, &["root_session_id"])
    {
        return Some(root);
    }
    payload_str(ctx, SESSION_KEYS).or_else(|| payload_str(ctx, &["root_session_id"]))
}

/// Extracts the working directory from a hook or plugin-stream payload.
pub(crate) fn payload_cwd(native: &Value) -> Option<&str> {
    payload_str(native, CWD_KEYS)
        .or_else(|| native.get("context").and_then(|ctx| payload_str(ctx, CWD_KEYS)))
}

/// What one hook event is to the ledger.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum LedgerEvent {
    Start,
    End,
}

/// Classifies one streaming plugin event (`opencode`, `pi`, `amp`), deduplicating `Start` per
/// session so both fresh sessions (`session.created`) and resumed sessions (first `session.status`
/// / `session.updated` / `session.idle` carrying a session id) record once without spamming.
pub(crate) fn classify_plugin_event<'a>(
    cli: &AgentCli,
    event: &str,
    native: &'a Value,
    started_session: &mut Option<String>,
) -> Option<(LedgerEvent, &'a str)> {
    let session = payload_session(native).filter(|id| usable_session_id(id))?;
    if cli.end_events.contains(&event) {
        if has_parent_session(native) {
            return None;
        }
        if started_session.as_deref() == Some(session) {
            *started_session = None;
        }
        return Some((LedgerEvent::End, session));
    }
    if started_session.as_deref() == Some(session) {
        return None;
    }
    *started_session = Some(session.to_string());
    Some((LedgerEvent::Start, session))
}

/// Record one plugin-stream event (`opencode`, `pi`, `amp`) in the session ledger and emit its
/// OSC 7577 resume record once per session.
pub(crate) fn record_plugin_event(
    source: &str,
    event: &str,
    native: &Value,
    started_session: &mut Option<String>,
    own_terminal: bool,
) {
    let Some(cli) = agent_cli(source) else { return };
    let Some((kind, session)) = classify_plugin_event(cli, event, native, started_session) else {
        return;
    };
    record_classified(cli, kind, session, native, own_terminal);
}

/// Record hook `event` of CLI `source` with payload `native`: the ledger
/// line, and the OSC 7577 report to this terminal when the pane gave a
/// token, the terminal is the session's own (`own_terminal`) and the run is
/// interactive (no `claude -p`, `codex exec`). Anything else (another event, a CLI cmux does not know, a payload
/// without a session id) records nothing. Errors are dropped: the agent
/// never waits on, or sees, the ledger.
pub(crate) fn record_hook_event(source: &str, event: &str, native: &Value, own_terminal: bool) {
    let Some(cli) = agent_cli(source) else { return };
    let kind = if cli.start_events.contains(&event) {
        LedgerEvent::Start
    } else if cli.end_events.contains(&event) {
        if has_parent_session(native) {
            return;
        }
        LedgerEvent::End
    } else {
        return;
    };
    let Some(session) = payload_session(native).filter(|id| usable_session_id(id)) else {
        return;
    };
    record_classified(cli, kind, session, native, own_terminal);
}

fn record_classified(
    cli: &AgentCli,
    kind: LedgerEvent,
    session: &str,
    native: &Value,
    own_terminal: bool,
) {
    let cwd = payload_cwd(native)
        .map(str::to_string)
        .or_else(|| std::env::current_dir().ok().map(|dir| dir.to_string_lossy().into_owned()));
    let reason = payload_str(native, &["reason", "source", "end_reason"]).map(str::to_string);
    let pid = cli_pid();
    let model = session_model_of(cli, native, pid);
    let resume = cli.resume_argv(session, &model);
    let (model_id, effort, permission) = model.ledger_fields();
    let terminal =
        std::env::var("CMUX_TUI_TERMINAL_ID").ok().filter(|id| own_terminal && !id.is_empty());
    let interactive =
        pid.is_none_or(|pid| !cmux_tui_core::session_ledger::non_interactive_agent(cli.id, pid));
    let line = json!({
        "v": 1,
        "event": if kind == LedgerEvent::Start { "start" } else { "end" },
        "harness": cli.id,
        "session": session,
        "at_ms": now_ms(),
        "pid": pid,
        "cwd": cwd,
        "tty": tty_name().or_else(|| agent_tty().map(|path| path.to_string_lossy().into_owned())),
        "machine": machine(),
        "cmux": terminal.map(|terminal| json!({"terminal": terminal})),
        "source": "hook",
        "reason": reason,
        "transcript": payload_str(native, &["transcript_path"]),
        "resume": resume,
        "model": model_id,
        "effort": effort,
        "permission": permission,
        "interactive": interactive,
    });
    let _ = append(&line);
    if !own_terminal || !interactive {
        return;
    }
    let token = std::env::var("OSC7577_TOKEN").unwrap_or_default();
    let Some(pid) = pid else { return };
    let body = match kind {
        LedgerEvent::Start => resume.map(|argv| report_body(pid, &argv, cwd.as_deref())),
        LedgerEvent::End
            if reason.as_deref().is_some_and(|reason| cli.user_exit.contains(&reason)) =>
        {
            Some(clear_body(pid))
        }
        LedgerEvent::End => None,
    };
    if let Some(body) = body
        && let Some(report) = signed_report(&body, &token)
    {
        write_tty(&report);
    }
}

/// `pid=…:time=…:argv=…[:cwd=…]` for `argv` run in `cwd`.
pub(crate) fn report_body(pid: u32, argv: &[String], cwd: Option<&str>) -> String {
    let b64 = |text: &str| base64::engine::general_purpose::STANDARD.encode(text);
    let argv = argv.iter().map(|arg| b64(arg)).collect::<Vec<_>>().join(",");
    let mut body = format!("pid={pid}:time={}:argv={argv}", now_ms() / 1000);
    if let Some(cwd) = cwd.filter(|cwd| cwd.starts_with('/')) {
        body.push_str(":cwd=");
        body.push_str(&b64(cwd));
    }
    body
}

pub(crate) fn clear_body(pid: u32) -> String {
    format!("pid={pid}:time={}:clear=1", now_ms() / 1000)
}

/// The OSC 7577 sequence for `body` signed with `token`; `None` without a
/// usable token (22-64 of `[A-Za-z0-9_-]`).
pub(crate) fn signed_report(body: &str, token: &str) -> Option<Vec<u8>> {
    if !(22..=64).contains(&token.len())
        || !token.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        return None;
    }
    let mut hasher = sha2::Sha256::new();
    hasher.update(body.as_bytes());
    hasher.update(b":");
    hasher.update(token.as_bytes());
    let digest = hasher.finalize();
    let mut out = Vec::with_capacity(b"\x1b]7577;".len() + body.len() + b":mac=".len() + 64 + 2);
    out.extend_from_slice(b"\x1b]7577;");
    out.extend_from_slice(body.as_bytes());
    out.extend_from_slice(b":mac=");
    for &byte in &digest {
        let hi = byte >> 4;
        let lo = byte & 0x0f;
        out.push(if hi < 10 { b'0' + hi } else { b'a' + (hi - 10) });
        out.push(if lo < 10 { b'0' + lo } else { b'a' + (lo - 10) });
    }
    out.extend_from_slice(b"\x1b\\");
    Some(out)
}

/// The agent's terminal as its cmux wrapper saw it (`CMUX_TUI_AGENT_TTY`,
/// agent_terminal_identity.rs): Claude Code runs its hooks in a new session,
/// with no controlling terminal, so `/dev/tty` cannot be opened there.
fn agent_tty() -> Option<std::ffi::OsString> {
    std::env::var_os("CMUX_TUI_AGENT_TTY").filter(|path| !path.is_empty())
}

/// Write `bytes` to the terminal, in one write: this helper's controlling
/// terminal, else the agent's (`agent_tty`), opened without becoming its
/// controlling terminal and used only when it is a terminal. The open does
/// not block (a FIFO named there has no reader); the write does, so a full
/// output queue never cuts the report short. Nothing when there is neither.
fn write_tty(bytes: &[u8]) {
    use std::io::Write as _;
    let tty: std::io::Result<std::fs::File> =
        std::fs::OpenOptions::new().write(true).open("/dev/tty").or_else(|_| {
            let Some(path) = agent_tty() else {
                return Err(std::io::ErrorKind::NotFound.into());
            };
            let mut options = std::fs::OpenOptions::new();
            options.write(true);
            #[cfg(unix)]
            std::os::unix::fs::OpenOptionsExt::custom_flags(
                &mut options,
                libc::O_NOCTTY | libc::O_NONBLOCK,
            );
            let file = options.open(path)?;
            #[cfg(unix)]
            {
                use std::os::fd::AsRawFd as _;
                let fd = file.as_raw_fd();
                // SAFETY: isatty and fcntl only read and set the open fd's
                // own state.
                let blocking = unsafe {
                    libc::isatty(fd) == 1 && {
                        let flags = libc::fcntl(fd, libc::F_GETFL);
                        flags >= 0 && libc::fcntl(fd, libc::F_SETFL, flags & !libc::O_NONBLOCK) == 0
                    }
                };
                if !blocking {
                    return Err(std::io::ErrorKind::InvalidInput.into());
                }
            }
            Ok(file)
        });
    if let Ok(mut tty) = tty {
        let _ = tty.write_all(bytes);
    }
}

fn tty_name() -> Option<String> {
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd as _;
        let tty = std::fs::OpenOptions::new().read(true).open("/dev/tty").ok()?;
        let mut buffer = [0 as libc::c_char; 128];
        // SAFETY: `buffer` is writable for its length; the fd is open.
        let rc = unsafe { libc::ttyname_r(tty.as_raw_fd(), buffer.as_mut_ptr(), buffer.len()) };
        if rc != 0 {
            return None;
        }
        // SAFETY: ttyname_r wrote a NUL-terminated string into `buffer`.
        let name = unsafe { std::ffi::CStr::from_ptr(buffer.as_ptr()) };
        Some(name.to_string_lossy().into_owned())
    }
    #[cfg(not(unix))]
    {
        None
    }
}

#[cfg(test)]
#[path = "session_ledger_tests.rs"]
mod tests;
