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
//!   - the new shell reads the command as it is written ([`shell_reads`]):
//!     a POSIX shell (sh, bash, zsh, dash, ksh), fish, or for a command of
//!     plain words nu, elvish, tcsh and csh;
//!   - when it is written, shell integration itself marks the prompt (OSC
//!     133), the shell holds the terminal's foreground (no program its
//!     startup files started, such as tmux or ssh) and nothing was typed on
//!     the prompt: the Return reaches the shell, with only this command. A
//!     new shell that marks no prompt (macOS's /bin/bash, integration turned
//!     off) is at its prompt when its line editor reads the terminal
//!     ([`unmarked_prompt`]) and no client wrote input to it.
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

mod unmarked;

use self::unmarked::{empty_prompt_line, unmarked_prompt};
use super::*;
use crate::terminal_loss_log::Prefilled;
use crate::terminal_respawn_text::Ran;
use crate::workspace_registry::program_resume_store::ProgramResumeRecord;
use crate::workspace_registry::relaunch_store::{
    AgentLaunch, RelaunchKind, StoredRelaunch, harness_program, resumable_session_id,
};

/// The longest wait for a running shell's prompt, and for a prompt to settle.
const PROMPT_WAIT: Duration = Duration::from_secs(10);
/// The longest wait for a new shell's first marked prompt. A shell's startup
/// files can run silently for many seconds after login(1)'s "Last login"
/// line, longer when many terminals start at once (a classic import or a
/// respawn): 14 s for 8 oh-my-zsh shells on a busy Mac, and an upgrade can
/// bring over a hundred. Waiting is safe: a new shell runs nothing of the
/// person's before its first prompt.
const NEW_SHELL_WAIT: Duration = Duration::from_secs(5 * 60);
/// Output quiet this long counts as a settled prompt; for a running shell,
/// quiet after its first output also counts as its prompt.
const QUIET: Duration = Duration::from_millis(400);

/// Which shell [`Prefill::type_on_prompt`] waits for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::mux) enum PromptWait {
    /// A shell this daemon just started: its first marked prompt (OSC 133),
    /// however long its startup files run. It cannot run a command before
    /// that prompt, so the text never lands after one the person ran.
    NewShell,
    /// A new shell an earlier daemon started and did not type in: waited for
    /// as [`Self::NewShell`], but this daemon does not know what was typed
    /// there before, so the prompt's cells are always asked.
    AdoptedNewShell,
    /// A shell that was already running (adopted): the prompt it is at now,
    /// or the next quiet one. Waiting longer could type after a command the
    /// person ran meanwhile.
    Running,
}

/// Import uses the same empty-prompt and foreground checks as a daemon restart.
/// A saved session supplies only data for a known CLI, never an executable or arguments.
fn classic_prefill(agent: &cmux_classic_import::model::Agent, enabled: bool) -> Option<Prefill> {
    use cmux_classic_import::model::{TerminalResume, terminal_resume};
    let launch = classic_launch(agent)?;
    let id = &agent.session_id;
    let text = match terminal_resume(&agent.harness)? {
        TerminalResume::Native => resume_command(&agent.harness, id, Some(&launch))?,
        TerminalResume::Prefix(prefix) => format!("{prefix} {id}"),
    };
    // Classic import has already been explicitly accepted by the person. Once the
    // global resume setting allows agent restores, every imported session should
    // continue automatically. Classic's per-tab flag describes whether Classic
    // would resume it, and must not leave a migrated command waiting at a prompt.
    // The session ledger records how it went, as a restart's resume does.
    let note = ResumeNote {
        harness: agent.harness.clone(),
        session: Some(id.clone()),
        command: text.clone(),
        exec_file: None,
    };
    Some(Prefill { kind: Prefilled::Harness, text, run: enabled, note: Some(note) })
}

/// How an imported `agent` starts: on its account directory, with no flags.
/// `None` for a session no command may name.
fn classic_launch(agent: &cmux_classic_import::model::Agent) -> Option<AgentLaunch> {
    let id = &agent.session_id;
    // Gemini also accepts a history index or "latest", neither identifies a fixed session.
    if !resumable_session_id(id)
        || id.starts_with('-')
        || matches!(id.as_str(), "." | "..")
        || (agent.harness == "gemini"
            && (id.eq_ignore_ascii_case("latest") || id.bytes().all(|b| b.is_ascii_digit())))
    {
        return None;
    }
    let mut launch = AgentLaunch::default();
    if let Some(folder) = &agent.account_directory {
        let key = crate::workspace_registry::relaunch_store::account_env_key(&agent.harness)?;
        if !folder.starts_with('/') || folder.len() > 4096 {
            return None;
        }
        launch.env.push((key.to_string(), folder.clone()));
    }
    Some(launch)
}

impl Mux {
    /// Schedule only after the workspace's done record commits. A replay never starts it again.
    pub(crate) fn resume_classic_terminal(
        self: &Arc<Self>,
        workspace: &str,
        id: SurfaceId,
        agent: &cmux_classic_import::model::Agent,
    ) {
        if self.surface_workspace_key(id).as_deref() != Some(workspace) {
            return;
        }
        let Some(surface) = self.surface(id) else { return };
        let Some(prefill) = classic_prefill(agent, crate::user_settings::resume_agents()) else {
            return;
        };
        // Kept before it is typed: when the daemon or the Mac stops first, the
        // next one resumes this session, in the shell that lived on or a new
        // one. Its hooks replace the record once it runs.
        if prefill.run {
            self.keep_classic_agent(&surface, agent);
        }
        self.type_imported_resume(surface, prefill, PromptWait::NewShell);
    }

    /// Type an imported session's resume on the first prompt of `surface`'s
    /// new shell, and say so in its tab when that does not happen.
    fn type_imported_resume(
        self: &Arc<Self>,
        surface: Arc<Surface>,
        prefill: Prefill,
        wait: PromptWait,
    ) {
        let mux = Arc::clone(self);
        let started = std::thread::Builder::new().name("classic-resume".into()).spawn(move || {
            let at_ms = crate::session_ledger::now_ms();
            let typed = prefill.type_on_prompt(&surface, wait, || {});
            mux.note_resume_outcome(&surface, &prefill, typed, at_ms);
            let Err(why) = typed else { return };
            eprintln!("cmux-tui: classic terminal resume skipped: {why}");
            if why == "terminal_ended" {
                return;
            }
            // The person took the prompt: the tab is theirs, so no later
            // respawn starts the old session in it.
            if why == "input_on_prompt"
                && prefill.run
                && let Some(terminal_id) = surface.terminal_public_id()
            {
                mux.note_relaunch_agent(terminal_id, None, None, true, None);
            }
            if let Some(note) = &prefill.note {
                let (title, body) = classic_not_resumed_notice(note);
                mux.post_resume_notice(&surface, title, body);
            }
        });
        if let Err(error) = started {
            eprintln!("cmux-tui: classic terminal resume failed: {error}");
        }
    }

    /// Put imported `agent` in the relaunch record of `surface`'s terminal,
    /// pending until its resume is typed.
    fn keep_classic_agent(&self, surface: &Surface, agent: &cmux_classic_import::model::Agent) {
        use crate::workspace_registry::relaunch_store::AgentStart;
        let (Some(terminal_id), Some(launch)) =
            (surface.terminal_public_id(), classic_launch(agent))
        else {
            return;
        };
        let kept = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .record_terminal_relaunch_agent(
                terminal_id.as_str(),
                Some((&agent.harness, &agent.session_id)),
                AgentStart::Pending(&launch),
            );
        if let Err(error) = kept {
            eprintln!("cmux-tui: could not keep an imported agent session: {error:#}");
        }
    }

    /// A notification on `surface`'s tab about its agent's resume.
    fn post_resume_notice(&self, surface: &Surface, title: String, body: String) {
        let Some(public_id) = surface.terminal_public_id() else { return };
        let Some(target) = self.resource_surface_for_terminal(public_id) else { return };
        if let Err(error) = self.post_notification_as(
            &Actor::Daemon,
            title,
            body,
            NotificationLevel::Info,
            Some(target),
            NotificationSource::Daemon,
        ) {
            eprintln!("cmux-tui: could not post the agent resume notice: {error:#}");
        }
    }
}

/// The title and body of the notice that an imported session was not
/// resumed, with the command that does it.
fn classic_not_resumed_notice(note: &ResumeNote) -> (String, String) {
    let name = harness_program(&note.harness);
    (
        format!("{name} was not resumed"),
        format!("To continue its session, run this in the tab: {}", note.command),
    )
}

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
    pub(in crate::mux) fn type_on_prompt(
        &self,
        surface: &Surface,
        wait: PromptWait,
        before_write: impl FnOnce(),
    ) -> Result<(), &'static str> {
        let Ok(mut seen) = surface.terminal_stream_revision() else { return Err("terminal_ended") };
        match wait {
            PromptWait::NewShell | PromptWait::AdoptedNewShell => {
                seen = wait_for_first_prompt(surface, seen)?;
            }
            PromptWait::Running => seen = wait_for_quiet_prompt(surface, seen)?,
        }
        // What the person typed while the shell started is echoed only after
        // the prompt is drawn: the prompt settles (one quiet interval) before
        // it is checked for input.
        let settle = Instant::now() + PROMPT_WAIT;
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
                        .is_some_and(|name| shell_reads(&name, &self.text)))
        });
        let unmarked = wait != PromptWait::Running && shell_foreground && unmarked_prompt(surface);
        // Counted before the screen is read: input from here on keeps the resume away.
        let input = surface.input_starts();
        let untouched = input == 0 && surface.terminal_last_input().is_none();
        let typed = surface.try_with_terminal(|term| {
            if unmarked && !live_prompt(term) {
                return match (untouched, empty_prompt_line(term)) {
                    (false, _) => Err("input_on_prompt"),
                    (true, false) => Err("no_marked_prompt"),
                    (true, true) => Ok(self.bytes()),
                };
            }
            // Only this daemon's own shell: what an earlier daemon wrote is not counted here.
            let empty = untouched && wait == PromptWait::NewShell;
            self.input(term, shell_foreground, empty).ok_or_else(|| skipped(term, shell_foreground))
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
        surface
            .write_before_input(input, text.as_bytes(), before_write)
            .ok_or("input_on_prompt")?
            .map_err(|error| {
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
    ///
    /// `untouched`: no client wrote to the shell since it started, so the prompt is empty and the
    /// cells are not asked. They can be wrong: for a prompt its theme rebuilds (powerlevel10k)
    /// the integration marks the input's start (OSC 133 B) once, after the prompt, and the
    /// redraw of a resize then draws the prompt's own `❯` as input. Showing a freed tab resizes
    /// it, so its agent was never resumed and the tab stayed a bare shell (2026-12-24).
    fn input(
        &self,
        term: &mut ghostty_vt::Terminal,
        shell_foreground: bool,
        untouched: bool,
    ) -> Option<String> {
        if !shell_foreground || !live_prompt(term) {
            return None;
        }
        (untouched || term.latest_input_text(0).is_none_or(|input| input.trim().is_empty()))
            .then(|| self.bytes())
    }

    /// The text, and Return when it runs.
    fn bytes(&self) -> String {
        if self.run { format!("{}\r", self.text) } else { self.text.clone() }
    }
}

/// [`PromptWait::NewShell`]: until the new shell marks its prompt (OSC 133),
/// not until a quiet pause. A pause after its first output ("Last login")
/// while startup files still ran silently ended the wait before the prompt
/// came, and an imported agent was never resumed. A phase a replay restored
/// is not the new shell's: it waits too. A shell that marks no prompt is at
/// one once its line editor reads the terminal; nothing announces that, so it
/// is looked at again after each quiet interval. The stream revision last seen.
fn wait_for_first_prompt(surface: &Surface, mut seen: u64) -> Result<u64, &'static str> {
    let deadline = Instant::now() + NEW_SHELL_WAIT;
    while !surface.try_with_terminal(|term| live_prompt(term)).unwrap_or(false)
        && !unmarked_prompt(surface)
    {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        match surface.wait_for_terminal_stream_change(seen, Some((now + QUIET).min(deadline))) {
            Ok(Some(revision)) => seen = revision,
            Ok(None) => {}
            Err(_) => return Err("terminal_ended"),
        }
    }
    Ok(seen)
}

/// [`PromptWait::Running`]: the prompt the shell is at, else output quiet
/// after its first byte. The stream revision last seen.
fn wait_for_quiet_prompt(surface: &Surface, mut seen: u64) -> Result<u64, &'static str> {
    let deadline = Instant::now() + PROMPT_WAIT;
    let mut output = surface.try_with_terminal(|term| term.cursor_is_at_prompt()).unwrap_or(false);
    loop {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        if output && surface.try_with_terminal(|term| term.cursor_is_at_prompt()).unwrap_or(false) {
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
    Ok(seen)
}

/// Replay preserves the prompt phase but loses the cells' input marks.
/// Ctrl-U in Readline can leave the text after the cursor in place.
fn live_prompt(term: &ghostty_vt::Terminal) -> bool {
    term.prompt_is_marked() && !term.prompt_phase_is_restored()
}

/// Why [`Prefill::input`] wrote nothing on `term`.
fn skipped(term: &mut ghostty_vt::Terminal, shell_foreground: bool) -> &'static str {
    if !shell_foreground {
        "shell_not_foreground"
    } else if !live_prompt(term) {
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

/// Whether `shell` (a path or name) reads `line`, written by [`shell_quoted`]
/// and as `KEY=value command`, as a POSIX shell does. fish differs only in a
/// backslash inside quotes. nu, elvish, tcsh and csh take a line of plain
/// words with no variable before it.
fn shell_reads(shell: &str, line: &str) -> bool {
    let name = Path::new(shell).file_name().and_then(|name| name.to_str());
    match name.unwrap_or_default().trim_start_matches('-') {
        "fish" => !line.replace("'\\''", "").contains('\\'),
        "nu" | "elvish" | "tcsh" | "csh" => {
            line.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"_./:- ".contains(&byte))
        }
        _ => posix_shell(shell),
    }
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
        if typed.is_ok()
            && let Some(terminal_id) = surface.terminal_public_id()
            && let Err(error) = self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .settle_pending_relaunch_agent(terminal_id.as_str())
        {
            eprintln!("cmux-tui: terminal {terminal_id} keeps a pending resume: {error:#}");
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
    /// resume, only with `resume_agents` (the setting) and a shell that reads it,
    /// else the last command of a freed shell (`freed_last`), without Return.
    pub(in crate::mux) fn respawn_prefill(
        &self,
        terminal_id: &str,
        record: Option<&StoredRelaunch>,
        resume_agents: bool,
        program: Option<&ProgramResumeRecord>,
        freed_last: Option<&str>,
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
            .and_then(|record| agent_prefill(record, resume_agents))
            .or_else(|| self.program_prefill(program?, &launch::respawn_shell(record)))
            .or_else(|| freed_last.and_then(last_command_prefill))
    }

    /// The command that resumes `program` on the new prompt: this daemon's
    /// executable running `__resume-exec` on a one-time private file that
    /// holds the argv and directory. `None` when the file cannot be written
    /// or `shell` does not read the command.
    fn program_prefill(&self, program: &ProgramResumeRecord, shell: &str) -> Option<Prefill> {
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
        if !shell_reads(shell, &text) {
            let _ = std::fs::remove_file(&file);
            return None;
        }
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

/// How long after an owner daemon's stop its signal still names why an
/// adopted terminal's agent ended.
#[cfg(unix)]
const OWNER_STOP_WINDOW_MS: u64 = 10 * 60 * 1000;

impl Mux {
    /// Resume the agent of terminal `terminal_id` (its host id), just
    /// re-attached from the holder on `surface`, when the agent ended while
    /// no owner watched and its shell lived on.
    ///
    /// A relaunch of the app ends the owner daemon, and the quit can SIGTERM
    /// the agent CLI in the terminal too while its shell, which ignores
    /// SIGTERM, stays in the holder: on 2026-12-11, loginwindow's SIGTERM
    /// at an update's relaunch ended an opencode
    /// session 3 s after the daemon's, and the tab came back as a bare
    /// shell. A respawn after a reboot resumes such an agent; a terminal
    /// whose shell survived never respawns, so nothing did (Leo, 2026-12-12:
    /// "i was also noticing opencode cli unloaded and/or crashed and/or
    /// closed on itself!? but it should stay until tthe user exits...
    /// idk...").
    ///
    /// So the adoption does what a respawn does with the terminal's relaunch
    /// record: the agent's resume, run on the shell's own empty prompt, under
    /// the same `sessions.resumeAgents` setting and the same checks
    /// ([`Prefill::type_on_prompt`]). An agent that still runs holds the
    /// foreground, so nothing is typed and no thread starts. A record keeps
    /// an agent only until it ends its session or the person runs another
    /// command in the tab, as for a respawn. Once typed, the tab gets a
    /// notification naming the stop ("SIGTERM from loginwindow").
    #[cfg(unix)]
    pub(in crate::mux) fn resume_agent_lost_while_away(
        self: &Arc<Self>,
        terminal_id: &str,
        surface: &Arc<Surface>,
    ) {
        if !crate::user_settings::resume_agents() {
            return;
        }
        let Some(pid) = surface.process_id() else { return };
        // An imported session the last daemon had not typed yet: the shell may
        // still run its startup files.
        let pending = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .relaunch_agent_is_pending(terminal_id)
            .unwrap_or(false);
        if !pending && !crate::platform::shell_holds_foreground(pid) {
            return;
        }
        let record = match self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .terminal_relaunch_record(terminal_id)
        {
            Ok(Some(record)) => record,
            Ok(None) => return,
            Err(error) => {
                eprintln!(
                    "cmux-tui: no relaunch record for adopted terminal {terminal_id}: {error:#}"
                );
                return;
            }
        };
        let Some(prefill) = agent_prefill(&record, true) else { return };
        if pending {
            self.type_imported_resume(Arc::clone(surface), prefill, PromptWait::AdoptedNewShell);
            return;
        }
        let at_ms = crate::session_ledger::now_ms();
        let cause = self.terminal_host_root().and_then(|root| last_owner_stop(&root, at_ms));
        let mux = Arc::clone(self);
        let surface = Arc::clone(surface);
        let spawned =
            std::thread::Builder::new().name("agent-lost-resume".into()).spawn(move || {
                let typed = prefill.type_on_prompt(&surface, PromptWait::Running, || {
                    mux.arm_resume_watch(&surface, &prefill, at_ms)
                });
                // Not typed: the agent came back, or the person is typing.
                if typed.is_err() {
                    return;
                }
                mux.note_resume_outcome(&surface, &prefill, typed, at_ms);
                mux.post_agent_lost_notice(&surface, &prefill, cause.as_deref());
            });
        if let Err(error) = spawned {
            eprintln!("cmux-tui: no thread to resume the agent of {terminal_id}: {error}");
        }
    }

    /// The notification on `surface`'s tab that its agent was resumed.
    #[cfg(unix)]
    fn post_agent_lost_notice(&self, surface: &Surface, prefill: &Prefill, cause: Option<&str>) {
        let Some(note) = prefill.note.as_ref() else { return };
        let (title, body) = lost_agent_notice(&note.harness, cause);
        self.post_resume_notice(surface, title, body);
    }
}

/// The title and body of the notice that `harness`'s agent ended while cmux
/// restarted and was resumed; `cause` names the stop ("SIGTERM from
/// loginwindow").
#[cfg(unix)]
fn lost_agent_notice(harness: &str, cause: Option<&str>) -> (String, String) {
    let name = harness_program(harness);
    let why = cause.map(|cause| format!(" ({cause})")).unwrap_or_default();
    (
        format!("{name} resumed"),
        format!(
            "{name} ended while cmux restarted{why}. cmux started its session again in this tab."
        ),
    )
}

/// Who stopped the previous owner daemon: the newest `daemon_signal` line
/// of the loss log beside `host_root`
/// (`terminal_loss_log::record_daemon_signal`), when it is at most
/// [`OWNER_STOP_WINDOW_MS`] before `now_ms`.
#[cfg(unix)]
fn last_owner_stop(host_root: &Path, now_ms: u64) -> Option<String> {
    use std::io::{Read, Seek, SeekFrom};
    let log = host_root.parent()?.join(crate::terminal_loss_log::LOSS_LOG_FILE);
    let mut file = std::fs::File::open(log).ok()?;
    let len = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(len.saturating_sub(64 * 1024))).ok()?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    owner_stop_in(&String::from_utf8_lossy(&bytes), now_ms)
}

/// [`last_owner_stop`] on the log's text: "SIGTERM from loginwindow".
#[cfg(unix)]
fn owner_stop_in(text: &str, now_ms: u64) -> Option<String> {
    let line = text
        .lines()
        .rev()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .find(|line| line["event"] == "daemon_signal")?;
    let at_ms = line["at_ms"].as_u64()?;
    if at_ms > now_ms || now_ms - at_ms > OWNER_STOP_WINDOW_MS {
        return None;
    }
    let signal = match line["signal"].as_i64()? {
        1 => "SIGHUP",
        2 => "SIGINT",
        15 => "SIGTERM",
        _ => "a signal",
    };
    let sender = line["sender"]["name"]
        .as_str()
        .filter(|name| !name.is_empty() && name.len() <= 64 && !name.chars().any(char::is_control));
    Some(match sender {
        Some(name) => format!("{signal} from {name}"),
        None => signal.to_owned(),
    })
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

/// The agent resume `record` types and runs on its new prompt, if any: only
/// with `resume_agents` and a shell that reads it.
fn agent_prefill(record: &StoredRelaunch, resume_agents: bool) -> Option<Prefill> {
    let text = agent_resume(record)?;
    let (harness, session) = record.agent.as_ref()?;
    let note = ResumeNote {
        harness: harness.clone(),
        session: Some(session.clone()),
        command: text.clone(),
        exec_file: None,
    };
    let reads = shell_reads(&launch::respawn_shell(Some(record)), &text);
    (resume_agents && reads).then_some(Prefill {
        kind: Prefilled::Harness,
        text,
        run: true,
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
    use cmux_classic_import::model::{TerminalResume, terminal_resume};
    let (harness, session_id) = record.agent.as_ref()?;
    // Only an imported session of such a CLI has a launch
    // (`relaunch_store::stored_agent_launch`).
    if record.agent_launch.is_some()
        && let Some(TerminalResume::Prefix(prefix)) = terminal_resume(harness)
    {
        return Some(format!("{prefix} {session_id}"));
    }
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
        "opencode" => {
            // `opencode --session <id>`, the line opencode itself prints at
            // its exit ("Continue opencode -s ses_...").
            argv.extend(["--session".to_string(), session_id.to_string()]);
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
