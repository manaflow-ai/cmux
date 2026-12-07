//! What a respawned terminal (cx-6so.49 L2) does with what it ran:
//! - the resume command a person set for the terminal (`resume-command`,
//!   `terminal_resume_store`) wins over anything the daemon would offer. It
//!   is typed without Return, so they decide whether to run it, and only on
//!   a prompt shell integration marks with the shell in the foreground, so
//!   it never lands in a program the shell's startup files started;
//! - else an agent session whose harness is known resumes, started as it was
//!   (its launcher, flags and account directory, `relaunch_store::agent_launch`):
//!   `CLAUDE_CONFIG_DIR=<dir> claude --resume <id> <flags>`,
//!   `sr2 claude --resume <id> <flags>` for one a launcher started,
//!   `CODEX_HOME=<dir> codex resume <id> <flags>`,
//!   `muse resume <id> <flags>` or
//!   `agy --conversation <id> --model <label> <flags>`, on the model and
//!   effort its conversation last ran (`agy_model`): agy itself would start
//!   on its global default, which any session's `/model` pick rewrites. It runs (Return after it), with the flags
//!   the person started it with, approvals included: a restored agent
//!   resumes by itself, and a resume opens the session at its prompt and
//!   starts no turn (https://github.com/manaflow-ai/cmux/issues/55601), when all of these hold:
//!   - `sessions.resumeAgents` in the settings file is on (the default;
//!     "Resume Agents After Restart");
//!   - the new shell is a POSIX shell (sh, bash, zsh, dash, ksh), the
//!     quoting it is written in;
//!   - when it is written, shell integration itself marks the prompt (OSC
//!     133), the shell holds the terminal's foreground (no program its
//!     startup files started, such as tmux or ssh) and nothing was typed on
//!     the prompt: the Return reaches the shell, with only this command;
//!   - the agent was at work when its terminal was lost ([`AgentAtLoss`]):
//!     an agent that had sat idle, blocked on a question or finished for
//!     longer than [`RESUME_IDLE_GRACE_MS`] before the loss gets its resume
//!     typed without Return instead, so the person decides whether it comes
//!     back (Lawrence, 2026-12-07: a crash brought back agents he had left
//!     finished hours before, and they started work again).
//!
//!   Otherwise nothing is typed; the marker line shows the resume command.
//! - else a program in the terminal that reported its own resume command
//!   (OSC 7577, docs/program-resume.md) runs again in this same tab, as the
//!   new shell's foreground job, with `sessions.resumeAgents` on (the
//!   default) and on the same marked, empty, foreground POSIX prompt. What
//!   is typed is `<daemon> __resume-exec <file>`: the argv and directory go
//!   through a one-time private file, so no element is ever shell source;
//! - else a shell the freeing tier parked (`park-tabs`, `relaunch.on_show`)
//!   gets its last finished command (`kept_tabs.last_command_json`) typed
//!   without Return, one line only, on the same marked, empty, foreground
//!   prompt: the person runs it again with one key;
//! - any other command never runs again and is never typed: the marker line
//!   shows its command line (the full argv when this daemon process
//!   launched it, else the relaunch record's argv without credential-like
//!   arguments, `relaunch_store::stored_argv`), else its program name.

use std::time::{Duration, Instant};

use super::*;
use crate::terminal_loss_log::Prefilled;
use crate::terminal_respawn_text::Ran;
use crate::workspace_registry::program_resume_store::ProgramResumeRecord;
use crate::workspace_registry::relaunch_store::{
    AgentLaunch, RelaunchKind, StoredRelaunch, harness_program, resumable_session_id,
};

/// The longest wait for the new shell's prompt.
const PROMPT_WAIT: Duration = Duration::from_secs(10);
/// How long a respawned shell that is not at its own prompt yet is watched
/// for one ([`Prefill::type_on_prompt`]).
pub(in crate::mux) const PROMPT_RETRY_WAIT: Duration = Duration::from_secs(120);
/// The longest wait between two looks at a shell not at its prompt yet.
const PROMPT_RETRY_BEAT: Duration = Duration::from_secs(2);
/// How long before its terminal was lost an agent may have gone idle (or
/// blocked, or done) and still resume by itself: a turn that ended seconds
/// before a crash is mid-loop (background tasks wake it), one that ended
/// minutes before is the person's to restart.
pub(in crate::mux) const RESUME_IDLE_GRACE_MS: u64 = 60_000;
/// Clock skew allowed between an agent report and the loss record: a report
/// stamped later than this after the loss came from after it (the respawned
/// screen), and says nothing of the agent before.
const AT_LOSS_SLACK_MS: u64 = 1_000;

/// What this owner knew of a lost terminal's agent: its state and since
/// when, from a report made before the loss at `lost_at_ms`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::mux) struct AgentAtLoss {
    pub(in crate::mux) state: AgentState,
    pub(in crate::mux) since_ms: u64,
    pub(in crate::mux) lost_at_ms: u64,
}

impl AgentAtLoss {
    /// The agent's state from a report stamped `updated_at_ms`, held since
    /// `since_ms`: `None` when the report came after the loss.
    pub(in crate::mux) fn from_report(
        state: AgentState,
        since_ms: u64,
        updated_at_ms: u64,
        lost_at_ms: u64,
    ) -> Option<Self> {
        (updated_at_ms <= lost_at_ms.saturating_add(AT_LOSS_SLACK_MS))
            .then_some(Self { state, since_ms: since_ms.min(updated_at_ms), lost_at_ms })
    }

    /// The live state the agent roster last held for `terminal_id` before
    /// the loss at `lost_at_ms`, if it held one.
    pub(in crate::mux) fn of_roster(
        roster: &crate::journal_reducers::AgentRoster,
        terminal_id: &str,
        lost_at_ms: u64,
    ) -> Option<Self> {
        let entry =
            roster.live_before(terminal_id, lost_at_ms.saturating_add(AT_LOSS_SLACK_MS))?;
        Self::from_report(entry.agent_state(), entry.since_ms(), entry.updated_at_ms, lost_at_ms)
    }

    /// Whether the agent was at work when its terminal was lost: working,
    /// unknown, or idle, blocked or done for at most
    /// [`RESUME_IDLE_GRACE_MS`] before the loss.
    pub(in crate::mux) fn was_at_work(&self) -> bool {
        match self.state {
            AgentState::Working | AgentState::Unknown => true,
            AgentState::Idle | AgentState::Blocked | AgentState::Done => {
                self.since_ms.saturating_add(RESUME_IDLE_GRACE_MS) >= self.lost_at_ms
            }
        }
    }
}
/// Output quiet this long after the first byte counts as a prompt.
const QUIET: Duration = Duration::from_millis(400);

/// A command to type on the new prompt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::mux) struct Prefill {
    pub(in crate::mux) kind: Prefilled,
    text: String,
    /// Return after the text: it runs. Else it waits for the person.
    run: bool,
    /// What the session ledger records of this resume (an agent's or a
    /// program's), with how it went.
    pub(in crate::mux) note: Option<ResumeNote>,
}

/// One resume after a crash, as the session ledger names it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::mux) struct ResumeNote {
    /// The agent CLI (`claude`), or the program's name.
    pub(in crate::mux) harness: String,
    /// The agent session it resumes; none for a program.
    pub(in crate::mux) session: Option<String>,
    /// The command shown and run, escaped for reading.
    pub(in crate::mux) command: String,
    /// The one-time `__resume-exec` file of a program's resume, removed when
    /// the resume is not typed (it holds the program's argv and directory).
    pub(in crate::mux) exec_file: Option<std::path::PathBuf>,
}

impl Prefill {
    /// Wait for the new shell's prompt, then write the text there when the
    /// prompt is the shell's own and empty; else write nothing. `Err` names
    /// why nothing was written (the session ledger records it).
    ///
    /// A prompt that is not ready yet (the shell does not hold the
    /// foreground, or shell integration has not marked its prompt) is
    /// checked again at each burst of output, and at least every
    /// [`PROMPT_RETRY_BEAT`], for up to [`PROMPT_RETRY_WAIT`]: when a
    /// whole session's shells start at once the machine is slow, and a
    /// shell's startup files can take longer than [`PROMPT_WAIT`]
    /// (2026-12-07: 432 shells started in one second, and three agents
    /// that were at work got `shell_not_foreground` or `no_marked_prompt`
    /// and were never tried again). Text the person typed on the prompt
    /// ends the wait at once.
    pub(in crate::mux) fn type_on_prompt(
        &self,
        surface: &Surface,
        before_write: impl FnOnce(),
    ) -> Result<(), &'static str> {
        let mut before_write = Some(before_write);
        type_when_ready(Instant::now() + PROMPT_RETRY_WAIT, |wait| {
            self.type_once(surface, wait, || {
                if let Some(before_write) = before_write.take() {
                    before_write();
                }
            })
        })
    }

    fn type_once(
        &self,
        surface: &Surface,
        wait: Duration,
        before_write: impl FnOnce(),
    ) -> Result<(), &'static str> {
        let deadline = Instant::now() + wait;
        let Ok(mut seen) = surface.terminal_stream_revision() else { return Err("terminal_ended") };
        let mut output = false;
        loop {
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            if output
                && surface.try_with_terminal(|term| term.cursor_is_at_prompt()).unwrap_or(false)
            {
                break;
            }
            let until = if output { (now + QUIET).min(deadline) } else { deadline };
            match surface.wait_for_terminal_stream_change(seen, Some(until)) {
                Ok(Some(revision)) => {
                    seen = revision;
                    output = true;
                }
                Ok(None) if output => break,
                Ok(None) => {}
                Err(_) => return Err("terminal_ended"),
            }
        }
        // What the person typed while the shell started is echoed only after
        // the prompt is drawn: the prompt settles (one quiet interval) before
        // it is checked for input.
        let settle = Instant::now() + wait;
        while let Ok(Some(revision)) = surface
            .wait_for_terminal_stream_change(seen, Some((Instant::now() + QUIET).min(settle)))
        {
            seen = revision;
        }
        // The shell itself holds the terminal: not a job its startup files
        // started, nor a program one of them `exec`ed in its place (`exec ssh`).
        // A person's own resume command is theirs to quote for their shell.
        let shell_foreground = surface.process_id().is_some_and(|pid| {
            crate::platform::shell_holds_foreground(pid)
                && (self.kind == Prefilled::Resume
                    || crate::platform::foreground_process_name(pid)
                        .is_some_and(|name| posix_shell(&name)))
        });
        let typed = surface.try_with_terminal(|term| {
            self.input(term, shell_foreground).ok_or_else(|| skipped(term, shell_foreground))
        });
        let text = match typed {
            Ok(Ok(text)) => text,
            Ok(Err(why)) => {
                eprintln!("cmux-tui: respawned terminal not pre-filled ({:?}): {why}", self.kind);
                return Err(why);
            }
            Err(_) => return Err("terminal_ended"),
        };
        if surface.is_dead() {
            return Err("terminal_ended");
        }
        before_write();
        surface.write_bytes(text.as_bytes()).map_err(|error| {
            eprintln!("cmux-tui: could not pre-fill a respawned terminal: {error}");
            "write_failed"
        })
    }
}

impl Prefill {
    /// The bytes to write on screen `term`, only at the shell's own empty
    /// prompt: marked by shell integration, the shell in the foreground
    /// (`shell_foreground`), and no input on it (the person typed during the
    /// shell's startup). The text, and Return when it runs. Else none.
    fn input(&self, term: &mut ghostty_vt::Terminal, shell_foreground: bool) -> Option<String> {
        let at_empty_prompt = term.prompt_is_marked()
            && term.latest_input_text(0).is_none_or(|input| input.trim().is_empty());
        // A restored phase (the terminal was rebuilt from a replay) has no
        // input marks, so what the person typed since reads as an empty
        // prompt: a line run with Return first erases the line (^U, the
        // line kill of readline, zle and the tty), so it never runs joined
        // to their text.
        let erase = if self.run && term.prompt_phase_is_restored() { "\u{15}" } else { "" };
        (shell_foreground && at_empty_prompt)
            .then(|| if self.run { format!("{erase}{}\r", self.text) } else { self.text.clone() })
    }
}

/// Try `attempt` (given how long to wait for a prompt) until it types, or
/// fails for a reason that does not pass ([`prompt_not_ready_yet`]), or
/// `give_up` passes. The first try waits [`PROMPT_WAIT`]; each later one
/// [`PROMPT_RETRY_BEAT`], ended sooner by output.
pub(in crate::mux) fn type_when_ready(
    give_up: Instant,
    mut attempt: impl FnMut(Duration) -> Result<(), &'static str>,
) -> Result<(), &'static str> {
    let mut wait = PROMPT_WAIT;
    loop {
        match attempt(wait) {
            Err(why) if prompt_not_ready_yet(why) && Instant::now() < give_up => {
                wait = PROMPT_RETRY_BEAT.min(give_up.saturating_duration_since(Instant::now()));
            }
            done => return done,
        }
    }
}

/// Whether nothing was typed only because the new shell was not at its own
/// prompt yet: a later look may find it there. Text the person typed, a
/// terminal that ended or a write that failed are final.
pub(in crate::mux) fn prompt_not_ready_yet(why: &str) -> bool {
    matches!(why, "shell_not_foreground" | "no_marked_prompt")
}

/// Why [`Prefill::input`] wrote nothing on `term`.
fn skipped(term: &mut ghostty_vt::Terminal, shell_foreground: bool) -> &'static str {
    if !shell_foreground {
        "shell_not_foreground"
    } else if !term.prompt_is_marked() {
        "no_marked_prompt"
    } else {
        "input_on_prompt"
    }
}

/// `exe` (this process's executable, as the OS names it) as a path a shell
/// can run: on Linux an executable replaced in place (an update) reads as
/// `PATH (deleted)`, and its replacement at PATH is what runs. `None` when
/// no file is there.
pub(in crate::mux) fn runnable_exe(exe: std::path::PathBuf) -> Option<std::path::PathBuf> {
    let exe = match exe.to_str().and_then(|path| path.strip_suffix(" (deleted)")) {
        Some(path) => std::path::PathBuf::from(path),
        None => exe,
    };
    exe.is_file().then_some(exe)
}

/// Whether `shell` (a path or name) is a POSIX shell, the quoting of
/// [`shell_quoted`] and the `KEY=value command` form.
pub(in crate::mux) fn posix_shell(shell: &str) -> bool {
    let name = Path::new(shell).file_name().and_then(|name| name.to_str());
    let name = name.unwrap_or_default().trim_start_matches('-');
    matches!(name, "sh" | "bash" | "zsh" | "dash" | "ksh" | "mksh" | "ksh93")
}

/// The session ledger line of the resume `prefill` types on `surface` at
/// `at_ms`; with `typed`, how it went. `None` for a prefill that is no
/// resume (a person's resume command, a last command).
fn resume_line(
    surface: &Surface,
    prefill: &Prefill,
    typed: Option<Result<(), &'static str>>,
    at_ms: u64,
) -> Option<Value> {
    let note = prefill.note.as_ref()?;
    Some(serde_json::json!({
        "v": 1,
        "event": "resume",
        "harness": note.harness,
        "session": note.session,
        "at_ms": at_ms,
        "machine": crate::session_ledger::machine(),
        "cmux": {"terminal": surface.terminal_public_id().map(|id| id.as_str().to_owned())},
        "source": "daemon",
        "kind": prefill.kind.as_str(),
        "command": note.command,
        "run": prefill.run,
        "outcome": typed.map(|typed| if typed.is_ok() { "typed" } else { "not_typed" }),
        "why": typed.and_then(Result::err),
    }))
}

impl Mux {
    /// Record in the session ledger how resume `prefill` went on the new
    /// prompt of `surface` (`typed`: written, or why not), so a resume that
    /// was never typed or ended at once is visible after the fact. One not
    /// typed is no longer watched ([`Self::arm_resume_watch`]) and its
    /// one-time exec file is removed.
    pub(in crate::mux) fn note_resume_outcome(
        &self,
        surface: &Surface,
        prefill: &Prefill,
        typed: Result<(), &'static str>,
        at_ms: u64,
    ) {
        let Some(line) = resume_line(surface, prefill, Some(typed), at_ms) else { return };
        if let Err(error) = crate::session_ledger::append(&line) {
            eprintln!("cmux-tui: the session ledger did not take a resume: {error}");
        }
        if typed.is_err() {
            if let Some(identity) = surface.terminal_host_identity() {
                self.forget_resume_watch(&identity.terminal_id);
            }
            if let Some(file) = prefill.note.as_ref().and_then(|note| note.exec_file.as_ref()) {
                let _ = std::fs::remove_file(file);
            }
        }
    }

    /// Watch the resume `prefill` is about to type on `surface` until the
    /// shell's next prompt after its command starts (`resume_exit`).
    pub(in crate::mux) fn arm_resume_watch(
        &self,
        surface: &Surface,
        prefill: &Prefill,
        at_ms: u64,
    ) {
        if let (Some(line), Some(identity)) =
            (resume_line(surface, prefill, None, at_ms), surface.terminal_host_identity())
        {
            self.watch_resume(identity.terminal_id, line, at_ms);
        }
    }

    /// What respawned terminal `terminal_id` ran, for its marker line: the
    /// resume command of its agent session, else its command line, else
    /// its program name.
    pub(in crate::mux) fn respawn_ran(
        &self,
        terminal_id: &str,
        record: Option<&StoredRelaunch>,
        program: Option<&ProgramResumeRecord>,
    ) -> Option<RanText> {
        if let Some(text) = record.and_then(agent_resume) {
            return Some(RanText::Agent(text));
        }
        if let Some(program) = program {
            return Some(RanText::Agent(crate::program_resume::display_command(&program.argv)));
        }
        let record = record?;
        if record.kind != RelaunchKind::Command {
            return None;
        }
        let argv = self.terminal_respawns.argv(terminal_id).or_else(|| record.argv.clone());
        argv.and_then(|argv| shell_quoted(&argv))
            .or_else(|| record.program.clone())
            .map(RanText::Command)
    }

    /// What respawned terminal `terminal_id` types on its new prompt, if
    /// anything: the resume command a person set for it, else its agent's
    /// resume, only with `resume_agents` (the setting) and a POSIX shell,
    /// else the last command of a freed shell (`freed_last`), without Return.
    /// An agent that was not at work at the loss (`at_loss`) gets its resume
    /// typed without Return.
    pub(in crate::mux) fn respawn_prefill(
        &self,
        terminal_id: &str,
        record: Option<&StoredRelaunch>,
        resume_agents: bool,
        program: Option<&ProgramResumeRecord>,
        freed_last: Option<&str>,
        at_loss: Option<AgentAtLoss>,
    ) -> Option<Prefill> {
        match self.terminal_resume_command(terminal_id) {
            Ok(Some(text)) => {
                return Some(Prefill { kind: Prefilled::Resume, text, run: false, note: None });
            }
            Ok(None) => {}
            Err(error) => {
                eprintln!(
                    "cmux-tui: could not read the resume command of {terminal_id}: {error:#}"
                );
            }
        }
        record
            .and_then(|record| agent_prefill(record, resume_agents, at_loss))
            .or_else(|| {
                let program = program?;
                (posix_shell(&launch::respawn_shell(record)))
                    .then(|| self.program_prefill(program))
                    .flatten()
            })
            .or_else(|| freed_last.and_then(last_command_prefill))
    }

    /// The command that resumes `program` on the new prompt: this daemon's
    /// executable running `__resume-exec` on a one-time private file that
    /// holds the argv and directory. `None` when the file cannot be written.
    fn program_prefill(&self, program: &ProgramResumeRecord) -> Option<Prefill> {
        let Some(exe) = std::env::current_exe().ok().and_then(runnable_exe) else {
            eprintln!("cmux-tui: no program resume: this daemon's executable is gone");
            return None;
        };
        let dir = self.terminal_host_root()?.parent()?.join("resume-exec");
        let file = crate::program_resume::write_exec_file(&dir, program)
            .inspect_err(|error| eprintln!("cmux-tui: could not prepare a program resume: {error}"))
            .ok()?;
        // A leading space keeps the line out of the shell's history
        // (HISTCONTROL=ignorespace, HIST_IGNORE_SPACE): the file it names is
        // gone once run.
        let Some(quoted) = shell_quoted(&[
            exe.to_string_lossy().into_owned(),
            "__resume-exec".to_string(),
            file.to_string_lossy().into_owned(),
        ]) else {
            let _ = std::fs::remove_file(&file);
            return None;
        };
        let text = format!(" {quoted}");
        let name = program.argv.first().map(|program| {
            Path::new(program)
                .file_name()
                .map_or_else(|| program.clone(), |name| name.to_string_lossy().into_owned())
        });
        let note = ResumeNote {
            harness: name.unwrap_or_default(),
            session: None,
            command: crate::program_resume::display_command(&program.argv),
            exec_file: Some(file),
        };
        Some(Prefill { kind: Prefilled::Program, text, run: true, note: Some(note) })
    }

    /// Set (`Some`) or clear (`None`) the resume command of one hosted
    /// terminal (`terminal_id` is the stable host id) and return the stored
    /// command. A respawn of the terminal types it on the new prompt.
    pub fn set_terminal_resume_command(
        &self,
        terminal_id: &str,
        command: Option<&str>,
    ) -> anyhow::Result<Option<String>> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .set_terminal_resume_command(terminal_id, command)
    }

    /// The resume command of one hosted terminal, if one is set.
    pub fn terminal_resume_command(&self, terminal_id: &str) -> anyhow::Result<Option<String>> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .terminal_resume_command(terminal_id)
    }
}

/// A freed shell's last command, typed on its new prompt without Return, so
/// the person runs it again with one key. One line only: a command with a
/// newline (a heredoc, a pasted script) would run its first lines by itself.
fn last_command_prefill(command: &str) -> Option<Prefill> {
    let text = command.trim();
    (!text.is_empty() && !text.contains(['\n', '\r'])).then(|| Prefill {
        kind: Prefilled::LastCommand,
        text: text.to_owned(),
        run: false,
        note: None,
    })
}

/// The agent resume `record` types on its new prompt, if any: only with
/// `resume_agents` and a POSIX shell. It runs when the agent was at work at
/// the loss (`at_loss`; no report before the loss counts as at work), else
/// it waits for the person's Return.
fn agent_prefill(
    record: &StoredRelaunch,
    resume_agents: bool,
    at_loss: Option<AgentAtLoss>,
) -> Option<Prefill> {
    let text = agent_resume(record)?;
    let (harness, session) = record.agent.as_ref()?;
    let note = ResumeNote {
        harness: harness.clone(),
        session: Some(session.clone()),
        command: text.clone(),
        exec_file: None,
    };
    let run = at_loss.is_none_or(|at_loss| at_loss.was_at_work());
    (resume_agents && posix_shell(&launch::respawn_shell(Some(record)))).then_some(Prefill {
        kind: Prefilled::Harness,
        text,
        run,
        note: Some(note),
    })
}

/// What a respawned terminal ran, as its marker line names it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::mux) enum RanText {
    Command(String),
    Agent(String),
    /// A freed shell's last command (`kept_tabs.last_command_json`).
    Last {
        command: String,
        exit_code: Option<i32>,
    },
}

impl RanText {
    pub(in crate::mux) fn as_ran(&self) -> Ran<'_> {
        match self {
            Self::Command(command) => Ran::Command(command),
            Self::Agent(command) => Ran::Agent(command),
            Self::Last { command, exit_code } => Ran::Last { command, exit_code: *exit_code },
        }
    }
}

/// The resume command of `record`'s agent session, when it has one.
fn agent_resume(record: &StoredRelaunch) -> Option<String> {
    let (harness, session_id) = record.agent.as_ref()?;
    resume_command(harness, session_id, record.agent_launch.as_ref())
}

/// The resume command of a known harness, with how its CLI was started
/// (`launch`): the account directory as a variable before it, its launcher
/// words (`sr2`) before the harness's name, the flags around the resume
/// words as each CLI takes them. An agy conversation resumes on the model
/// its newest turn ran, read from its conversation file.
pub(in crate::mux) fn resume_command(
    harness: &str,
    session_id: &str,
    launch: Option<&AgentLaunch>,
) -> Option<String> {
    if !resumable_session_id(session_id) {
        return None;
    }
    let model =
        (harness == "antigravity").then(|| crate::agy_model::last_model_of(session_id)).flatten();
    resume_command_on(harness, session_id, launch, model.as_deref())
}

/// [`resume_command`] with agy's conversation model `agy_model` given: it
/// goes in place of any `--model` or `--effort` the CLI started with (its
/// label carries the effort, `Gemini 4 Neon (High)`).
pub(in crate::mux) fn resume_command_on(
    harness: &str,
    session_id: &str,
    launch: Option<&AgentLaunch>,
    agy_model: Option<&str>,
) -> Option<String> {
    if !resumable_session_id(session_id) {
        return None;
    }
    let flags = launch.map(|launch| launch.args.clone()).unwrap_or_default();
    // A launcher that started the CLI by name (`sr2 claude`) starts it again.
    let mut argv = launch.map(|launch| launch.wrapper.clone()).unwrap_or_default();
    argv.push(harness_program(harness).to_string());
    match harness {
        "claude" => {
            // The session first: no flag can take it as its value.
            argv.extend(["--resume".to_string(), session_id.to_string()]);
            argv.extend(flags);
        }
        "codex" | "muse" => {
            argv.extend(["resume".to_string(), session_id.to_string()]);
            argv.extend(flags);
        }
        "antigravity" => {
            argv.extend(["--conversation".to_string(), session_id.to_string()]);
            match agy_model {
                Some(model) => {
                    argv.extend(["--model".to_string(), model.to_string()]);
                    argv.extend(without_model_flags(flags));
                }
                None => argv.extend(flags),
            }
        }
        _ => return None,
    }
    let command = shell_quoted(&argv)?;
    let account = launch
        .into_iter()
        .flat_map(|launch| launch.env.iter())
        .map(|(key, value)| Some(format!("{key}={}", shell_quoted(std::slice::from_ref(value))?)))
        .collect::<Option<Vec<_>>>()?;
    Some(account.into_iter().chain([command]).collect::<Vec<_>>().join(" "))
}

/// agy's `flags` without `--model` and `--effort` and their values (given
/// as the next word or after `=`).
fn without_model_flags(flags: Vec<String>) -> Vec<String> {
    let mut kept = Vec::with_capacity(flags.len());
    let mut flags = flags.into_iter();
    while let Some(flag) = flags.next() {
        match flag.split_once('=').map_or(flag.as_str(), |(name, _)| name) {
            "--model" | "--effort" if !flag.contains('=') => {
                flags.next();
            }
            "--model" | "--effort" => {}
            _ => kept.push(flag),
        }
    }
    kept
}

/// `argv` as one POSIX shell line, or `None` when an argument holds a
/// control character (a newline would run part of it).
pub(in crate::mux) fn shell_quoted(argv: &[String]) -> Option<String> {
    if argv.is_empty() || argv.iter().any(|arg| arg.chars().any(char::is_control)) {
        return None;
    }
    let quote = |arg: &String| {
        let plain = !arg.is_empty()
            && arg
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || b"_./=:@%+,-".contains(&byte));
        if plain { arg.clone() } else { format!("'{}'", arg.replace('\'', "'\\''")) }
    };
    Some(argv.iter().map(quote).collect::<Vec<_>>().join(" "))
}

#[cfg(test)]
#[path = "prefill_tests.rs"]
mod tests;
