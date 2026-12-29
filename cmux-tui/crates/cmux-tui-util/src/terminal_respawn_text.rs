//! The words a respawned terminal (cx-6so.49 L2) or a reopened archived
//! terminal (ARCHIVE-1) shows: one dim line under the previous screen,
//! before the new shell's first prompt.
//!
//! The daemon's binary owns the localization catalog and installs the text
//! of its resolved language with [`install`] before it opens the session;
//! without that (library users, unit tests) the English text is used.

use std::borrow::Cow;
use std::fmt::Write as _;
use std::sync::OnceLock;

/// The respawn marker text in one language.
#[derive(Debug, PartialEq, Eq)]
pub struct TerminalRespawnText {
    /// The marker of a respawned terminal.
    pub restored: &'static str,
    /// The marker of a respawned terminal that ran a command which does not
    /// run again; `{program}` is its command line, else its program name.
    pub restored_command: &'static str,
    /// The marker of a respawned terminal that ran an agent session;
    /// `{command}` is the command that resumes it.
    pub restored_agent: &'static str,
    /// The marker of a freed shell (`park-tabs`) whose last command is
    /// known; `{command}` is its command line, `{code}` its exit status.
    pub restored_last: &'static str,
    /// [`Self::restored_last`] when the shell reported no exit status.
    pub restored_last_no_code: &'static str,
    /// The line under a reopened tab's archived screen when its close
    /// stopped a running program; `{program}` is the program's name.
    pub stopped: &'static str,
    /// Name of the workspace that holds terminals whose hosts outlived the
    /// owner's registry (cx-0tgl LC).
    pub recovered_workspace: &'static str,
}

/// The English text, used until [`install`] runs.
pub const ENGLISH: TerminalRespawnText = TerminalRespawnText {
    restored: "\u{2014} session restored (previous process ended) \u{2014}",
    restored_command: "\u{2014} session restored (previous process ended; it ran {program}) \u{2014}",
    restored_agent: "\u{2014} session restored; resume with {command} \u{2014}",
    restored_last: "\u{2014} session restored \u{b7} last: {command} \u{b7} exit {code} \u{2014}",
    restored_last_no_code: "\u{2014} session restored \u{b7} last: {command} \u{2014}",
    recovered_workspace: "Recovered terminals",
    stopped: "\u{2014} {program} was stopped when this tab closed \u{2014}",
};

static TEXT: OnceLock<&'static TerminalRespawnText> = OnceLock::new();

/// Install the daemon's localized text. The first call wins.
pub fn install(text: &'static TerminalRespawnText) {
    let _ = TEXT.set(text);
}

pub fn text() -> &'static TerminalRespawnText {
    TEXT.get().copied().unwrap_or(&ENGLISH)
}

/// The longest command a marker line shows, in characters.
const MARKER_COMMAND_CHARS: usize = 200;

/// What a respawned terminal ran, for its marker line.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ran<'a> {
    /// A command (its command line, else its program name); it does not run
    /// again.
    Command(&'a str),
    /// An agent session; the command that resumes it.
    Agent(&'a str),
    /// A shell freed at its prompt: the command it last finished, which does
    /// not run again, and its exit status when the shell reported one.
    Last { command: &'a str, exit_code: Option<i32> },
}

/// Strips control characters and caps at [`MARKER_COMMAND_CHARS`] (adding `…`
/// when truncated) in a single pass. Returns `None` when empty after cleaning.
fn clean_capped(command: &str) -> Option<Cow<'_, str>> {
    let mut count = 0usize;
    let mut has_control = false;
    let mut byte_at_199 = 0usize;
    let mut truncated = false;
    for (idx, c) in command.char_indices() {
        if c.is_control() {
            has_control = true;
            continue;
        }
        count = count.saturating_add(1);
        if count == MARKER_COMMAND_CHARS - 1 {
            byte_at_199 = idx.saturating_add(c.len_utf8());
        } else if count > MARKER_COMMAND_CHARS {
            truncated = true;
            break;
        }
    }
    if count == 0 {
        return None;
    }
    if !has_control && !truncated {
        return Some(Cow::Borrowed(command));
    }
    if !has_control {
        let mut out = String::with_capacity(byte_at_199.saturating_add(3));
        if let Some(prefix) = command.get(..byte_at_199) {
            out.push_str(prefix);
        }
        out.push('\u{2026}');
        return Some(Cow::Owned(out));
    }
    let mut out = String::with_capacity(command.len().min(MARKER_COMMAND_CHARS * 2));
    let mut kept = 0usize;
    let limit = if truncated { MARKER_COMMAND_CHARS - 1 } else { MARKER_COMMAND_CHARS };
    for c in command.chars() {
        if c.is_control() {
            continue;
        }
        out.push(c);
        kept = kept.saturating_add(1);
        if kept == limit {
            break;
        }
    }
    if truncated {
        out.push('\u{2026}');
    }
    Some(Cow::Owned(out))
}

fn replace_one(template: &str, needle: &str, value: &str) -> String {
    let mut out = String::with_capacity(template.len().saturating_add(value.len()));
    let mut rest = template;
    while let Some(pos) = rest.find(needle) {
        if let Some(head) = rest.get(..pos) {
            out.push_str(head);
        }
        out.push_str(value);
        rest = rest.get(pos.saturating_add(needle.len())..).unwrap_or("");
    }
    out.push_str(rest);
    out
}

fn replace_command_and_code(template: &str, command: &str, code: i32) -> String {
    let mut out =
        String::with_capacity(template.len().saturating_add(command.len()).saturating_add(12));
    let mut rest = template;
    while !rest.is_empty() {
        let next_cmd = rest.find("{command}");
        let next_code = rest.find("{code}");
        match (next_cmd, next_code) {
            (Some(a), Some(b)) if a <= b => {
                if let Some(head) = rest.get(..a) {
                    out.push_str(head);
                }
                out.push_str(command);
                rest = rest.get(a.saturating_add("{command}".len())..).unwrap_or("");
            }
            (Some(_), Some(b)) | (None, Some(b)) => {
                if let Some(head) = rest.get(..b) {
                    out.push_str(head);
                }
                let _ = write!(out, "{code}");
                rest = rest.get(b.saturating_add("{code}".len())..).unwrap_or("");
            }
            (Some(a), None) => {
                if let Some(head) = rest.get(..a) {
                    out.push_str(head);
                }
                out.push_str(command);
                rest = rest.get(a.saturating_add("{command}".len())..).unwrap_or("");
            }
            (None, None) => {
                out.push_str(rest);
                break;
            }
        }
    }
    out
}

/// The marker line for a terminal that ran `ran`, else the plain one.
/// Control characters are dropped and a long command is cut with `…`.
pub fn marker(ran: Option<Ran<'_>>) -> String {
    let text = text();
    match ran {
        Some(Ran::Command(command)) => match clean_capped(command) {
            Some(cleaned) => replace_one(text.restored_command, "{program}", &cleaned),
            None => text.restored.to_owned(),
        },
        Some(Ran::Agent(command)) => match clean_capped(command) {
            Some(cleaned) => replace_one(text.restored_agent, "{command}", &cleaned),
            None => text.restored.to_owned(),
        },
        Some(Ran::Last { command, exit_code }) => match clean_capped(command) {
            Some(cleaned) => match exit_code {
                Some(code) => replace_command_and_code(text.restored_last, &cleaned, code),
                None => replace_one(text.restored_last_no_code, "{command}", &cleaned),
            },
            None => text.restored.to_owned(),
        },
        None => text.restored.to_owned(),
    }
}

/// The line under a reopened tab's archived screen whose close stopped
/// `program`. Control characters in the name are dropped.
pub fn stopped_marker(program: &str) -> String {
    let cleaned: Cow<'_, str> = if program.chars().any(char::is_control) {
        Cow::Owned(program.chars().filter(|c| !c.is_control()).collect())
    } else {
        Cow::Borrowed(program)
    };
    replace_one(text().stopped, "{program}", &cleaned)
}

#[cfg(test)]
#[path = "terminal_respawn_text_tests.rs"]
mod tests;
