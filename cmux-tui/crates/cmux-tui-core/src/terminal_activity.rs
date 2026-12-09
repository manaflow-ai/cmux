//! Terminal activity facts published on the terminal record behind
//! `terminal-activity-v1` (plans/cmux-next/status-indicators.md section 5).
//! The session host is their only writer: `progress` is the parsed OSC 9;4
//! report (`terminal_metadata::TerminalProgress`), `activity` is a shell
//! command running between OSC 133 `C` and `D`. A new prompt (`A`) ends the
//! command and clears a stale progress report; an exited terminal publishes
//! neither.
//!
//! A running command is never "work in progress" by itself: the shell only
//! knows that a command has not returned, not that the user waits for it.
//! So the daemon publishes it as one of two quiet states, neither of them a
//! loading state (cx-ag5.6.5):
//! - `running`: a non-interactive command (`sleep 5`, `cargo build`,
//!   `npm run dev`).
//! - `in_use`: the command took the terminal for interaction (the alternate
//!   screen, mouse or focus reporting, or bracketed paste: htop, vim, less,
//!   ssh, a REPL). Once seen it stays for the rest of the command, so a
//!   program that leaves the alternate screen for a moment (vim `:!ls`)
//!   does not flip back. Bracketed paste and focus reporting count only
//!   after the command was seen with them off: a shell can still have them
//!   on when it prints `C` (fish turns bracketed paste off in a later write).
//!
//! Work in progress comes only from a program's own report (OSC 7501
//! `working`, OSC 9;4) or an agent's state, never from this module.
//! `busy` is the older field: it is published only for a `running` command.
//!
//! `prompt` is the shell sitting at its prompt: from a prompt start (`A`)
//! until the next command starts (`C`). A shell without integration never
//! publishes it. `cmux terminal <t> wait --until prompt|idle` waits on these
//! facts (cx-6so.14).
//!
//! `last_command` is the last command the shell finished: its exit code from
//! OSC 133 `D;<code>` (absent when the shell sent none, or the next prompt
//! came without a `D`), when it finished and, when its `C` was seen, when it
//! started (`terminal-exit-status-v1`). A shell without integration never
//! publishes it, so a missing field means "unknown", never success. It is not
//! part of the terminal-host handoff, so a daemon that adopts a terminal
//! after a restart learns it from the next command.
//!
//! `last_output` is when the terminal last printed anything, with or
//! without shell integration. Reads (`terminal.list`, `terminal.show`) and
//! every other publish carry the exact time; output on its own pushes an
//! upsert at most once per `OUTPUT_PUBLISH_INTERVAL_MS`, so a streaming
//! command does not commit a revision per chunk.
//!
//! `last_input` is when a client last wrote input to the terminal through
//! the resource API (`terminal.input.write`, `terminal.input.keys`). It is
//! read-time only: it never publishes a change by itself. `cmux terminal <t>
//! wait --until idle` uses it as the input's sequence point, so an idle
//! state the terminal had before that input does not end the wait (W5-R,
//! bench round 4 item 10).

use crate::shell_history::ShellMark;
use serde_json::{Value, json};

pub(crate) const CAPABILITY: &str = "terminal-activity-v1";

/// How stale a pushed `last_output` may get while output keeps arriving.
const OUTPUT_PUBLISH_INTERVAL_MS: u64 = 5_000;

/// DEC private mouse tracking modes (X10, normal, button, any-event). The
/// prompt resets them, so a command that has one on turned it on itself.
const MOUSE_MODES: [u16; 4] = [9, 1000, 1002, 1003];
/// Focus reporting and bracketed paste: a program that reads lines from
/// the user turns them on (a REPL, a remote shell over ssh), but the line
/// editor of the shell turns them on too, and turns them off around `C`.
const LINE_MODES: [u16; 2] = [1004, 2004];

/// The terminal modes after one output chunk that tell how a command uses
/// the terminal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TerminalModes {
    /// The alternate screen or mouse tracking: only a program that owns the
    /// terminal turns these on.
    pub(crate) exclusive: bool,
    /// Bracketed paste or focus reporting.
    pub(crate) line: bool,
}

/// The modes of `term` now.
pub(crate) fn terminal_modes(term: &ghostty_vt::Terminal) -> TerminalModes {
    TerminalModes {
        exclusive: term.active_screen() == ghostty_vt::Screen::Alternate
            || MOUSE_MODES.iter().any(|mode| term.mode(*mode, false)),
        line: LINE_MODES.iter().any(|mode| term.mode(*mode, false)),
    }
}

/// How a running shell command uses its terminal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CommandActivity {
    Running,
    InUse,
}

impl CommandActivity {
    fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::InUse => "in_use",
        }
    }
}

/// A terminal's shell state as it crosses the terminal-host protocol
/// (`FLAG_SHELL_ACTIVITY`, cx-6so.59), so a daemon that adopts the host after
/// a restart still sees the prompt or the running command. The times are
/// Unix ms, so they mean the same in both processes.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct ShellActivitySnapshot {
    pub(crate) busy_since_ms: Option<u64>,
    pub(crate) interactive: bool,
    pub(crate) line_modes_armed: bool,
    pub(crate) prompt_since_ms: Option<u64>,
}

/// How a holder prologue starts when it hands on the shell's state ([`ShellActivitySnapshot::osc`]).
pub(crate) const SHELL_STATE_PREFIX: &[u8] = b"\x1b]7578;";

impl ShellActivitySnapshot {
    /// The shell state as a cmux-private OSC (`ESC ] 7578 ; p=MS ST`, or `b=MS[;i][;l]` while a
    /// command runs) that starts a holder prologue. The screen replay carries no OSC 133 marks,
    /// so without it a daemon that adopted the holder's shells after an update or restart saw
    /// none at a prompt, and the PTY reclaim could park none of them (`NoPrompt`): on 2026-12-06
    /// one holder kept 434 shells of untouched tabs and the machine's 511 PTYs ran out. Only the
    /// holder's prologue frame is read for it ([`Self::take_from_prologue`]), never the shell's
    /// output, so no program can fake a prompt with it. A running command wins over a prompt,
    /// as in [`Self::at_prompt`]. `None` when there is no state to hand on.
    pub(crate) fn osc(&self) -> Option<Vec<u8>> {
        let mut body = String::from_utf8_lossy(SHELL_STATE_PREFIX).into_owned();
        match (self.busy_since_ms, self.prompt_since_ms) {
            (Some(busy), _) => {
                body.push_str(&format!("b={busy}"));
                if self.interactive {
                    body.push_str(";i");
                }
                if self.line_modes_armed {
                    body.push_str(";l");
                }
            }
            (None, Some(prompt)) => body.push_str(&format!("p={prompt}")),
            (None, None) => return None,
        }
        body.push_str("\x1b\\");
        Some(body.into_bytes())
    }

    /// The state [`Self::osc`] put at the start of `prologue`, and the prologue without it.
    /// Times past `now_ms` (when the clock reads) become `now_ms`.
    pub(crate) fn take_from_prologue(
        prologue: &[u8],
        now_ms: Option<u64>,
    ) -> (Option<Self>, &[u8]) {
        let Some(rest) = prologue.strip_prefix(SHELL_STATE_PREFIX) else { return (None, prologue) };
        let Some(end) = rest.windows(2).position(|pair| pair == b"\x1b\\") else {
            return (None, prologue);
        };
        let state = Self::parse_osc(&rest[..end], now_ms);
        (state, &rest[end + 2..])
    }

    /// Reads [`Self::osc`]'s data (after `7578;`). `None` for anything else.
    pub(crate) fn parse_osc(data: &[u8], now_ms: Option<u64>) -> Option<Self> {
        let at_most = |ms: u64| now_ms.map_or(ms, |now| ms.min(now));
        let mut state = Self::default();
        for field in std::str::from_utf8(data).ok()?.split(';') {
            match field.split_once('=') {
                Some(("p", ms)) => state.prompt_since_ms = Some(at_most(ms.parse::<u64>().ok()?)),
                Some(("b", ms)) => state.busy_since_ms = Some(at_most(ms.parse::<u64>().ok()?)),
                None if field == "i" => state.interactive = true,
                None if field == "l" => state.line_modes_armed = true,
                _ => return None,
            }
        }
        let valid = match (state.busy_since_ms, state.prompt_since_ms) {
            (Some(_), None) => true,
            (None, Some(_)) => !state.interactive && !state.line_modes_armed,
            _ => false,
        };
        valid.then_some(state)
    }

    /// The OSC 133 phase this state shows: `Some(true)` at a prompt,
    /// `Some(false)` while a command runs, `None` when no mark was seen.
    pub(crate) fn at_prompt(&self) -> Option<bool> {
        if self.busy_since_ms.is_some() {
            Some(false)
        } else {
            self.prompt_since_ms.is_some().then_some(true)
        }
    }
}

/// The last command a shell finished (OSC 133 `C` .. `D`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LastCommand {
    /// The exit status `D` reported; `None` when it reported none.
    pub(crate) exit_code: Option<i32>,
    /// When its `C` mark arrived, if this terminal saw it.
    pub(crate) started_at_ms: Option<u64>,
    pub(crate) finished_at_ms: u64,
}

/// The shell command state of one terminal, from OSC 133 marks and the
/// terminal modes the command set.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ShellActivity {
    busy_since_ms: Option<u64>,
    interactive: bool,
    /// The running command was seen with the line modes off, so turning
    /// them on is the command's own doing.
    line_modes_armed: bool,
    /// When the shell drew the prompt it sits at (`A`, until the next `C`).
    prompt_since_ms: Option<u64>,
    /// When the terminal last printed anything.
    last_output_ms: Option<u64>,
    /// When a client last wrote input through the resource API.
    last_input_ms: Option<u64>,
    /// When this daemon began to read the terminal: its spawn, or its adoption from the holder.
    /// A shell adopted at its prompt may print nothing after that, so this is what its quiet
    /// time counts from (`pty_reclaim::prompt_since`). Never published.
    watched_since_ms: Option<u64>,
    /// The last command the shell finished.
    last_command: Option<LastCommand>,
    published: (Option<u64>, bool, Option<u64>),
    published_output_ms: Option<u64>,
    published_last_command: Option<LastCommand>,
}

impl ShellActivity {
    /// Apply one mark seen at `now_ms`. Returns true when the mark starts a
    /// new prompt, which clears any OSC 9;4 progress the finished command
    /// left behind.
    pub(crate) fn observe(&mut self, mark: ShellMark, now_ms: u64) -> bool {
        match mark {
            ShellMark::CommandStart => {
                self.busy_since_ms.get_or_insert(now_ms);
                self.prompt_since_ms = None;
                false
            }
            ShellMark::CommandEnd { exit_code } => {
                self.finish(exit_code, now_ms);
                false
            }
            ShellMark::PromptStart => {
                // A prompt without `D` (some shells skip it on ^C): the
                // command ended, its status unknown.
                if self.busy_since_ms.is_some() {
                    self.finish(None, now_ms);
                }
                self.end();
                self.prompt_since_ms.get_or_insert(now_ms);
                true
            }
            ShellMark::InputStart => false,
        }
    }

    fn finish(&mut self, exit_code: Option<i32>, now_ms: u64) {
        self.last_command = Some(LastCommand {
            exit_code,
            started_at_ms: self.busy_since_ms,
            finished_at_ms: now_ms,
        });
        self.end();
    }

    /// The last command the shell finished, if one did.
    pub(crate) fn last_command(&self) -> Option<LastCommand> {
        self.last_command
    }

    fn end(&mut self) {
        self.busy_since_ms = None;
        self.interactive = false;
        self.line_modes_armed = false;
    }

    /// Whether the running command still counts as non-interactive (asks
    /// the terminal only then).
    pub(crate) fn wants_interactive_check(&self) -> bool {
        self.busy_since_ms.is_some() && !self.interactive
    }

    /// Applies the terminal modes seen after an output chunk while a
    /// command runs.
    pub(crate) fn note_modes(&mut self, modes: TerminalModes) {
        if self.busy_since_ms.is_none() {
            return;
        }
        if modes.exclusive || (modes.line && self.line_modes_armed) {
            self.interactive = true;
        } else if !modes.line {
            self.line_modes_armed = true;
        }
    }

    /// The running command's state and start time, if one runs.
    pub(crate) fn command(&self) -> Option<(CommandActivity, u64)> {
        let since = self.busy_since_ms?;
        let state =
            if self.interactive { CommandActivity::InUse } else { CommandActivity::Running };
        Some((state, since))
    }

    /// When the shell drew the prompt it sits at, if it does.
    pub(crate) fn prompt_since(&self) -> Option<u64> {
        self.prompt_since_ms
    }

    /// Notes output seen at `now_ms`.
    pub(crate) fn note_output(&mut self, now_ms: u64) {
        self.last_output_ms = Some(now_ms);
    }

    /// When the terminal last printed anything, if it did.
    pub(crate) fn last_output(&self) -> Option<u64> {
        self.last_output_ms
    }

    /// Notes that this daemon began to read the terminal at `now_ms` (the first call holds).
    pub(crate) fn note_watch_start(&mut self, now_ms: u64) {
        self.watched_since_ms.get_or_insert(now_ms);
    }

    /// [`Self::note_watch_start`] at the wall clock's now.
    pub(crate) fn note_watch_start_now(&mut self) {
        self.note_watch_start(crate::workspace_registry::unix_epoch_ms().unwrap_or(0));
    }

    /// When the terminal last printed anything, else when this daemon began to read it: the
    /// time it has been quiet since, as far as this daemon knows.
    pub(crate) fn quiet_since(&self) -> Option<u64> {
        self.last_output_ms.or(self.watched_since_ms)
    }

    /// Notes input a client wrote at `now_ms`.
    pub(crate) fn note_input(&mut self, now_ms: u64) {
        self.last_input_ms = Some(now_ms);
    }

    /// When a client last wrote input, if one did.
    pub(crate) fn last_input(&self) -> Option<u64> {
        self.last_input_ms
    }

    /// The state a terminal host hands to the daemon that adopts it.
    #[cfg_attr(not(unix), allow(dead_code))]
    pub(crate) fn snapshot(&self) -> ShellActivitySnapshot {
        ShellActivitySnapshot {
            busy_since_ms: self.busy_since_ms,
            interactive: self.interactive,
            line_modes_armed: self.line_modes_armed,
            prompt_since_ms: self.prompt_since_ms,
        }
    }

    /// Takes a terminal host's state. The facts publish as a change on the
    /// next `take_change`.
    pub(crate) fn restore(&mut self, snapshot: ShellActivitySnapshot) {
        self.busy_since_ms = snapshot.busy_since_ms;
        self.interactive = snapshot.busy_since_ms.is_some() && snapshot.interactive;
        self.line_modes_armed = snapshot.busy_since_ms.is_some() && snapshot.line_modes_armed;
        self.prompt_since_ms = snapshot.prompt_since_ms;
    }

    /// Keeps `previous`'s last output (the host's state does not carry it),
    /// so a reconnect neither drops it nor pushes it again.
    pub(crate) fn keep_output_of(&mut self, previous: &ShellActivity) {
        self.last_output_ms = previous.last_output_ms;
        self.published_output_ms = previous.published_output_ms;
        self.last_input_ms = previous.last_input_ms;
        self.watched_since_ms = previous.watched_since_ms;
        // Nor the last command: a reconnect to the same host keeps it.
        if self.last_command.is_none() {
            self.last_command = previous.last_command;
            self.published_last_command = previous.published_last_command;
        }
    }

    /// Whether the command or prompt fact changed, or the last output moved
    /// a whole interval past the one published, since the last call (marks
    /// it taken).
    #[cfg(test)]
    pub(crate) fn take_change(&mut self) -> bool {
        let edge = self.take_edge_change();
        self.take_output_change() || edge
    }

    /// Whether the command or prompt fact changed since the last call (marks
    /// it taken): a durable edge, one terminal upsert commit. The commit
    /// carries the last output too, so that is marked with it.
    pub(crate) fn take_edge_change(&mut self) -> bool {
        let changed = self.has_edge_change();
        if changed {
            self.published = (self.busy_since_ms, self.interactive, self.prompt_since_ms);
            self.published_output_ms = self.last_output_ms;
            self.published_last_command = self.last_command;
        }
        changed
    }

    /// Whether the last output moved a whole interval past the one published
    /// (marks it taken): a live fact, sent to the open streams and never
    /// committed.
    pub(crate) fn take_output_change(&mut self) -> bool {
        let changed = self.has_output_change();
        if changed {
            self.published_output_ms = self.last_output_ms;
        }
        changed
    }

    /// Whether `take_change` would report a change now; marks nothing. The
    /// output reader asks this, and the terminal publisher takes the change.
    pub(crate) fn has_change(&self) -> bool {
        self.has_edge_change() || self.has_output_change()
    }

    fn has_edge_change(&self) -> bool {
        (self.busy_since_ms, self.interactive, self.prompt_since_ms) != self.published
            || self.last_command != self.published_last_command
    }

    fn has_output_change(&self) -> bool {
        match (self.last_output_ms, self.published_output_ms) {
            (Some(last), Some(published)) => {
                last < published || last - published >= OUTPUT_PUBLISH_INTERVAL_MS
            }
            (last, published) => last != published,
        }
    }
}

/// The `activity` field of a terminal record.
pub(crate) fn activity_json(state: CommandActivity, since_ms: u64) -> Value {
    json!({"state": state.as_str(), "since_ms": since_ms.to_string()})
}

/// The `prompt` field of a terminal record.
pub(crate) fn prompt_json(since_ms: u64) -> Value {
    json!({"since_ms": since_ms.to_string()})
}

/// The `last_command` field of a terminal record: `exit_code` only when the
/// shell reported one.
pub(crate) fn last_command_json(last: LastCommand) -> Value {
    let mut value = serde_json::Map::new();
    value.insert("finished_at_ms".into(), json!(last.finished_at_ms.to_string()));
    if let Some(code) = last.exit_code {
        value.insert("exit_code".into(), json!(code));
    }
    if let Some(started) = last.started_at_ms {
        value.insert("started_at_ms".into(), json!(started.to_string()));
    }
    Value::Object(value)
}

/// The `last_output` field of a terminal record.
pub(crate) fn last_output_json(at_ms: u64) -> Value {
    json!({"at_ms": at_ms.to_string()})
}

/// The `last_input` field of a terminal record.
pub(crate) fn last_input_json(at_ms: u64) -> Value {
    json!({"at_ms": at_ms.to_string()})
}

/// The older `busy` field of a terminal record (a `running` command only).
pub(crate) fn busy_json(since_ms: u64) -> Value {
    json!({"since_ms": since_ms.to_string()})
}

#[cfg(test)]
#[path = "terminal_activity_tests.rs"]
mod tests;
