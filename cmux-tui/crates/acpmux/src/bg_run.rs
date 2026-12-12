//! `__bg-run`: one background task an agent started through the daemon (`hub/bg_tasks.rs`,
//! docs/hibernation.md). Leo, 2026-10-27: "also when it comes to hibernation...can't you
//! hibernate the agent but not hibernate the bg tasks?" A harness's own background shells end
//! with the harness (Claude Code's exit cleanup, Codex's `terminate_all_processes`), so a task
//! that must outlive a hibernated agent runs here instead: the daemon starts this runner in a
//! session of its own, never under the harness, and it outlives the harness and the daemon.
//!
//! Where it runs: a daemon that can reach its build's `__bg-supervisor` starts the task there
//! (`bg_supervisor.rs`): one process and one event loop for every task of that build, so a task
//! costs no process of its own. `__bg-run` is the fallback (no socket, `ACPMUX_BG_SUPERVISOR=0`,
//! an older daemon) and runs the same engine for its one task. Everything below holds for both;
//! "the runner" is whichever holds the task.
//!
//! The runner reads its [`Spec`] as one JSON line on stdin. Before the task starts it holds
//! `<id>.lock` (the lock, not a pid, says it runs), opens its stop FIFO `<id>.ctl` and creates the
//! task's first output segment. Then it starts `bash -c COMMAND` (`/bin/sh` where there is no
//! `/bin/bash`), the shell the agent's Bash tool means, as the leader of a new session
//! (setsid), writes `<id>.json` and answers one line on stdout; if either fails it stops the task.
//!
//! Output: segment files `<id>.out.<start>`, named by where they start in the task's whole output,
//! so the files alone say what is kept (a crash never leaves them disagreeing with a record). At
//! `segment` bytes a new file starts and the one before the previous is deleted: at most two are
//! kept, the newest 8 MiB by default. Workflow tasks opt into one unrotated file so their
//! final result retains every byte. A reader opens the files first and reads its descriptors.
//!
//! Stop: the folder's generation and a newline written to `<id>.ctl` in one write. A writer's open
//! fails (ENXIO) unless this runner holds the FIFO open, so a stop never reaches anything but this
//! runner; nothing signals its pid. The runner stops only for its own [`Spec::generation`]: a
//! runner whose FIFO landed in a later folder of the same chat id (a purge moved its folder aside
//! while it started) ignores that folder's stops, so a chat never stops another chat's task. Before
//! the task starts, SIGTERM or SIGINT ends the runner; after, it stops the task like a stop line
//! does: SIGTERM to the task's whole tree, then SIGKILL to it after [`GRACE`]. The tree is the
//! task's own group and every process that left it: what still runs under this runner, and what
//! carries the task's [`TASK_MARK`] in its environment, so a process whose parent exited is found
//! too. GNU `timeout` (setpgid) and a shell with job control move their children out of the group,
//! and a group signal alone left those running (a `glaeda-gh wait; gh ...` loop polled GitHub
//! after its bg_stop). Each such process is known by pid and start time, so a reused pid is
//! never signalled. Only the runner signals the group, and only before it reaps the leader, so the
//! group id is still the task's. SIGHUP is ignored. The runner learns the leader's exit with
//! `waitid(WNOWAIT)` and reaps it only once the pipe ends, so output a child it left writes later
//! is kept and a stop still reaches that child. Once a stop began, the reap also waits for its SIGKILL: a member that
//! ignores SIGTERM and holds no pipe (its output sent elsewhere) is killed too, never left once
//! the pipe ends. A stop whose SIGKILL leaves the pipe open (a process that left the group holds
//! it) ends the wait after one more grace. Then the runner writes the exit and exits.
//!
//! So a task runs while anything it started still holds its output, a daemon that left its group
//! (`setsid cmd &`) included: that output is still the task's, and the task shows as running
//! until it ends or a stop ends the wait. Ordinary jobs such as dev servers have no deadline.
//! A bounded wait carries its own deadline in the runner spec.

#[path = "bg_wait_command.rs"]
pub(crate) mod wait_command;

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

pub const RUN_ARG: &str = "__bg-run";
/// The default segment: two of them, 8 MiB, are the most a task keeps.
pub const SEGMENT: u64 = 4 << 20;
/// The variable each task runs with, valued with its own mark (`<runner pid>-<start ms>`): a stop
/// finds by it the processes that left the task's group and whose parent exited.
pub const TASK_MARK: &str = "ACPMUX_BG_TASK";
/// From SIGTERM to SIGKILL on a stop.
pub const GRACE: std::time::Duration = std::time::Duration::from_secs(5);
/// Whether child `pid` exited, without reaping it (its pid keeps the group id the task's);
/// `Err` when it cannot be waited for.
#[cfg(unix)]
pub(crate) fn leader_state(pid: u32) -> Result<bool, ()> {
    loop {
        // SAFETY: waitid into a zeroed siginfo this function owns; WNOWAIT leaves the child
        // unreaped.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let r = unsafe {
            libc::waitid(
                libc::P_PID,
                pid as libc::id_t,
                &mut info,
                libc::WEXITED | libc::WNOWAIT | libc::WNOHANG,
            )
        };
        if r != 0 {
            if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return Err(());
        }
        // SAFETY: si_pid is set by waitid when a child changed state, else left zero.
        return Ok(unsafe { info.si_pid() } != 0);
    }
}

/// The default upper bound on a background wait. Other tasks may run indefinitely.
pub(crate) const MAX_TIMEOUT_SECONDS: u64 = 1800;

/// What the daemon hands the runner.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Spec {
    pub dir: PathBuf,
    pub id: String,
    pub session_id: String,
    pub command: String,
    pub cwd: PathBuf,
    /// The task's whole environment (the runner's own is not passed on).
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    pub segment: u64,
    /// Stable workflow tasks need their complete final result, rather than a bounded tail.
    #[serde(default)]
    pub retain_all: bool,
    /// A wait's deadline, enforced by the supervisor even if the daemon restarts.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
    /// The chat folder's generation (`hub/bg_tasks.rs`): its records carry it, so a runner that
    /// outlived a purge never shows in a later folder of the same name.
    #[serde(default)]
    pub generation: String,
    /// What the task is for, in a few words (`bg_start`'s `description`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Its chat gets one message when it ends (`hub/bg_tasks.rs` `bg_notify`).
    #[serde(default)]
    pub notify: bool,
    /// Its last output line is its summary once it ended (`run_wait` prints its outcome last).
    #[serde(default)]
    pub result_line: bool,
    /// The Claude Code subagent whose MCP call started it, `{id, type}` (`subagent_call.rs`):
    /// its end goes to that subagent while it runs (`hub/bg_notify.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent: Option<serde_json::Value>,
    /// The harness tool call that started it (Claude Code's Bash call the hook rewrote,
    /// `bg_hook.rs`): the process registry lists the task under that call (`hub/bg_registry.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
    /// The task's shell waits for the daemon's `go` before it runs the command
    /// (`bg_supervisor.rs`): the daemon places its pid in its scope first.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub gate: bool,
}

/// `<id>.json`, written whole (to a temporary file, then renamed) each time it changes.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Record {
    pub id: String,
    pub session_id: String,
    pub command: String,
    pub cwd: String,
    pub pid: u32,
    pub started_at: u64,
    pub ended_at: Option<u64>,
    pub exit_code: Option<i32>,
    pub signal: Option<i32>,
    /// A stop asked for its end.
    #[serde(default)]
    pub stopped: bool,
    /// Why its output stopped being kept (a full disk); the task ran on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_error: Option<String>,
    /// [`Spec::generation`].
    #[serde(default)]
    pub generation: String,
    /// [`Spec::description`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// [`Spec::notify`].
    #[serde(default)]
    pub notify: bool,
    /// [`Spec::result_line`].
    #[serde(default)]
    pub result_line: bool,
    /// [`Spec::subagent`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent: Option<serde_json::Value>,
    /// [`Spec::tool_call_id`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
}

fn file(dir: &Path, id: &str, ext: &str) -> PathBuf {
    dir.join(format!("{id}.{ext}"))
}
pub fn lock_path(dir: &Path, id: &str) -> PathBuf {
    file(dir, id, "lock")
}
pub fn ctl_path(dir: &Path, id: &str) -> PathBuf {
    file(dir, id, "ctl")
}
/// The mark that the task's end reached its chat (`hub/bg_notify.rs`): written once the chat took
/// the message, or once it was left for the subagent that started the task, so a restarted
/// daemon never sends it again.
pub fn notified_path(dir: &Path, id: &str) -> PathBuf {
    file(dir, id, "notified")
}
pub(crate) fn segment_path(dir: &Path, id: &str, start: u64) -> PathBuf {
    file(dir, id, &format!("out.{start}"))
}

/// One writer at a time: the runner writes its record from one lock (`main`).
pub fn write_record(dir: &Path, record: &Record) -> std::io::Result<()> {
    let tmp = file(dir, &record.id, "json.tmp");
    crate::home_fs::write(&tmp, serde_json::to_vec(record)?)?;
    crate::home_fs::rename(&tmp, file(dir, &record.id, "json"))
}

pub fn read_record(dir: &Path, id: &str) -> Option<Record> {
    serde_json::from_slice(&std::fs::read(file(dir, id, "json")).ok()?).ok()
}

/// The task's segments, oldest first, by the start in their names.
/// The task's segment starts, oldest first; none when the folder is gone.
fn segments(dir: &Path, id: &str) -> std::io::Result<Vec<u64>> {
    let prefix = format!("{id}.out.");
    let entries = match std::fs::read_dir(dir) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        r => r?,
    };
    let mut starts = Vec::new();
    for e in entries {
        if let Some(s) = e?.file_name().to_str().and_then(|n| n.strip_prefix(&prefix)?.parse().ok())
        {
            starts.push(s);
        }
    }
    starts.sort_unstable();
    Ok(starts)
}

/// Output retained as either a bounded rotating tail or one complete workflow file.
pub struct Spool {
    dir: PathBuf,
    id: String,
    segment: u64,
    retain_all: bool,
    file: std::fs::File,
    prev: Option<u64>,
    start: u64,
    len: u64,
}

impl Spool {
    pub fn create(dir: &Path, id: &str, segment: u64) -> std::io::Result<Self> {
        Self::create_with_retention(dir, id, segment, false)
    }

    pub fn create_with_retention(
        dir: &Path,
        id: &str,
        segment: u64,
        retain_all: bool,
    ) -> std::io::Result<Self> {
        let file = crate::home_fs::create_file(segment_path(dir, id, 0))?;
        let (dir, id) = (dir.to_owned(), id.to_owned());
        Ok(Self {
            dir,
            id,
            segment: segment.max(1),
            retain_all,
            file,
            prev: None,
            start: 0,
            len: 0,
        })
    }

    pub fn write(&mut self, mut data: &[u8]) -> std::io::Result<()> {
        use std::io::Write;
        if self.retain_all {
            self.file.write_all(data)?;
            self.len += data.len() as u64;
            return Ok(());
        }
        while !data.is_empty() {
            if self.len >= self.segment {
                let start = self.start + self.len;
                self.file = crate::home_fs::create_file(segment_path(&self.dir, &self.id, start))?;
                // A segment that will not go is an error: the spool stops (`outputError`)
                // rather than keep more than two.
                if let Some(old) = self.prev.replace(self.start) {
                    match crate::home_fs::remove_file(segment_path(&self.dir, &self.id, old)) {
                        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
                        _ => {}
                    }
                }
                (self.start, self.len) = (start, 0);
            }
            let n = data.len().min((self.segment - self.len) as usize);
            let Some((head, rest)) = data.split_at_checked(n) else { break };
            self.file.write_all(head)?;
            self.len += n as u64;
            data = rest;
        }
        Ok(())
    }
}

/// What [`read_output`] read.
#[derive(Debug, Default)]
pub struct Output {
    pub data: Vec<u8>,
    /// Where `data` starts in the whole output.
    pub start: u64,
    /// The whole output's length.
    pub total: u64,
    /// The oldest byte still kept.
    pub kept_from: u64,
}

/// Up to `max` bytes of a task's output from `from` (`None`: its last `max`). A start before the
/// oldest kept byte reads from it. A spool that rotated under every try is an error, never an
/// empty read (a reader would take it for no output and start again from 0).
pub fn read_output(dir: &Path, id: &str, from: Option<u64>, max: u64) -> std::io::Result<Output> {
    read_output_at(dir, id, from, max, None)
}

/// [`read_output`], first trying the segment starts a listing of the folder found (`known`), so
/// a list of many tasks lists their folder once, not once per task. A segment gone since then
/// lists the folder as before.
pub fn read_output_at(
    dir: &Path,
    id: &str,
    from: Option<u64>,
    max: u64,
    known: Option<&[u64]>,
) -> std::io::Result<Output> {
    use std::io::{Read, Seek, SeekFrom};
    // The newest two segments, opened before anything is measured: a rotation meanwhile deletes
    // a name but not an open file, and every segment but the newest no longer grows.
    let mut open = None;
    for attempt in 0..3 {
        let starts = match known {
            Some(known) if attempt == 0 => known.to_vec(),
            _ => segments(dir, id)?,
        };
        let opened: std::io::Result<Vec<_>> = starts
            .get(starts.len().saturating_sub(2)..)
            .unwrap_or_default()
            .iter()
            .map(|&s| std::fs::File::open(segment_path(dir, id, s)).map(|f| (s, f)))
            .collect();
        match opened {
            Ok(files) => {
                open = Some(files);
                break;
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        }
    }
    let mut open = open.ok_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::Interrupted,
            "the task's output rotated while it was read; read again",
        )
    })?;
    let Some((last, last_file)) = open.last() else { return Ok(Output::default()) };
    let total = last + last_file.metadata()?.len();
    let kept_from = open.first().map_or(*last, |(s, _)| *s);
    let start = from.map_or(total.saturating_sub(max), |f| f.min(total)).max(kept_from);
    let end = total.min(start.saturating_add(max));
    let starts: Vec<u64> = open.iter().map(|(s, _)| *s).collect();
    let mut data = Vec::new();
    for (i, (base, f)) in open.iter_mut().enumerate() {
        let seg_end = starts.get(i + 1).copied().unwrap_or(end).min(end);
        let at = start + data.len() as u64;
        if at >= seg_end || at < *base {
            continue;
        }
        f.seek(SeekFrom::Start(at - *base))?;
        f.take(seg_end - at).read_to_end(&mut data)?;
    }
    Ok(Output { data, start, total, kept_from })
}

/// The longest label a summary line shows of a task's description or command, in characters.
const LABEL_MAX: usize = 120;

/// What a summary line calls a task: its description, else its command, on one line of at most
/// [`LABEL_MAX`] characters (control and format characters become spaces).
pub fn label(description: Option<&str>, command: &str) -> String {
    let raw = description.map(str::trim).filter(|d| !d.is_empty()).unwrap_or(command);
    let shown: String = raw
        .chars()
        .map(|c| {
            let format = matches!(
                c,
                '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}' | '\u{FEFF}'
            );
            if c.is_control() || c.is_whitespace() || format { ' ' } else { c }
        })
        .collect();
    let one = shown.split(' ').filter(|w| !w.is_empty()).collect::<Vec<_>>().join(" ");
    if one.chars().count() <= LABEL_MAX {
        return one;
    }
    let mut cut: String = one.chars().take(LABEL_MAX - 1).collect();
    cut.push('…');
    cut
}

/// Why a task's exit may not be its command's own (`bg_exit_masking`), e.g. `last stage is
/// echo`; never for a task that prints its own outcome last (`resultLine`, `run_wait`).
pub fn exit_warning(view: &serde_json::Value) -> Option<String> {
    if view.get("resultLine") == Some(&serde_json::Value::Bool(true)) {
        return None;
    }
    crate::bg_exit_masking::check_end(view.get("command")?.as_str()?)
}

/// The bytes of an ended task's output end that [`receipt_exit_code`] reads: a receipt line is
/// about 300 bytes and cmux-ci prints at most a few lines after it.
pub const RECEIPT_TAIL: u64 = 4 << 10;

/// The exit of the last cmux-ci verdict in TEXT, when it is a nonzero integer: a
/// `CMUX_CI_FLEET_RECEIPT={...}` line's `exit_code`, or (a run with `receipt=none`,
/// bg-bd6b2a03e1ac) a `cmux-ci test: exit N: ...` or `cmux-ci test: FAILURE ... exit=N` line.
/// None for no verdict, an unreadable one, or exit 0.
pub fn receipt_exit_code(text: &str) -> Option<i64> {
    for line in text.lines().rev() {
        let line = line.trim_end();
        if let Some(body) = line.strip_prefix("CMUX_CI_FLEET_RECEIPT=") {
            let Ok(receipt) = serde_json::from_str::<serde_json::Value>(body) else { continue };
            return receipt
                .get("exit_code")
                .and_then(serde_json::Value::as_i64)
                .filter(|n| *n != 0);
        }
        let Some(rest) = line.strip_prefix("cmux-ci test: ") else { continue };
        let code = if let Some(after) = rest.strip_prefix("exit ") {
            after.split(':').next()
        } else if rest.starts_with("FAILURE ") {
            rest.split_whitespace()
                .find_map(|w| w.strip_prefix("exit="))
                .map(|w| w.trim_end_matches(':'))
        } else {
            continue;
        };
        let Some(Ok(code)) = code.map(str::parse::<i64>) else { continue };
        return Some(code).filter(|n| *n != 0);
    }
    None
}

/// A task's view (`hub/bg_tasks.rs` `bg_view`) as one summary line and a status: `running`,
/// `ok` (exit 0) or `failed` (any other end). The condensed-tool contract: the line is the first
/// line of every `bg_*` result and its `summary`, the status its `status`. An exit 0 whose
/// command may hide a failure ([`exit_warning`]) says so: `(exit 0; this command's exit may not
/// be its own: last stage is echo)`.
pub fn outcome(view: &serde_json::Value) -> (String, &'static str) {
    use serde_json::Value;
    let s = |k: &str| view.get(k).and_then(Value::as_str).unwrap_or_default();
    let int = |k: &str| view.get(k).and_then(Value::as_i64);
    // A task that prints its own outcome last (`resultLine`) is summed up by that line once
    // it ended.
    let last = s("lastLine").trim();
    if s("state") != "running"
        && view.get("resultLine") == Some(&Value::Bool(true))
        && !last.is_empty()
    {
        let status = match (s("state"), int("exitCode")) {
            ("exited", Some(0)) => "ok",
            _ => "failed",
        };
        return (label(Some(last), ""), status);
    }
    let label = label(view.get("description").and_then(Value::as_str), s("command"));
    let (verb, end, status) = match s("state") {
        "running" => ("running", String::new(), "running"),
        "stopped" => ("stopped", String::new(), "failed"),
        "killed" => (
            "killed",
            int("signal").map(|n| format!(" (signal {n})")).unwrap_or_default(),
            "failed",
        ),
        "lost" => ("lost", " (its runner ended without recording an exit)".to_owned(), "failed"),
        _ => match int("exitCode") {
            // The command ended 0 above a cmux-ci receipt whose job failed: its exit was lost after
            // cmux-ci (`cmux-ci test ... > log; echo rc=$?; grep ... | tail`, bg-3fb93cf126f0,
            // 2026-12-10: receipt exit_code 1, task exit 0). The job's verdict wins.
            Some(0) if int("receiptExitCode").is_some_and(|n| n != 0) => (
                "finished",
                format!(
                    " (exit 0, but its cmux-ci verdict says exit {}: the job failed and the command lost that exit after cmux-ci)",
                    int("receiptExitCode").unwrap_or_default()
                ),
                "failed",
            ),
            Some(0) => match exit_warning(view) {
                Some(why) => (
                    "finished",
                    format!(" (exit 0; this command's exit may not be its own: {why})"),
                    "ok",
                ),
                None => ("finished", " (exit 0)".to_owned(), "ok"),
            },
            Some(n) => ("finished", format!(" (exit {n})"), "failed"),
            None => ("finished", String::new(), "failed"),
        },
    };
    (format!("Background command {verb}: {label}{end}"), status)
}

/// The longest stop line a runner reads; a longer one is dropped, never kept growing.
pub(crate) const STOP_LINE_MAX: usize = 128;

/// Asks the task's runner to stop it, for the folder's `generation` (a runner of another
/// generation ignores it); false when no runner holds its FIFO (the task ended).
#[cfg(unix)]
pub fn request_stop(dir: &Path, id: &str, generation: &str) -> bool {
    use std::io::Write;
    use std::os::unix::fs::FileTypeExt;
    let path = ctl_path(dir, id);
    if !std::fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_fifo()) {
        return false;
    }
    let opened = crate::home_fs::OpenOptions::new()
        .write(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(&path);
    // One write under PIPE_BUF, so lines from writers at once never interleave.
    let line = format!("{generation}\n");
    if line.len() > STOP_LINE_MAX {
        return false;
    }
    opened.and_then(|mut f| f.write_all(line.as_bytes())).is_ok()
}
#[cfg(not(unix))]
pub fn request_stop(_dir: &Path, _id: &str, _generation: &str) -> bool {
    false
}

/// The runner process: one task, on the same loop as the supervisor's (`bg_supervisor.rs`);
/// never returns while the task runs.
#[cfg(unix)]
pub fn main() -> anyhow::Result<()> {
    crate::bg_supervisor::run_one()
}

#[cfg(not(unix))]
pub fn main() -> anyhow::Result<()> {
    Err(crate::platform::unsupported("background tasks"))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "bg_run_tests.rs"]
mod tests;
