//! The offer to turn on an agent CLI's hooks (`agent-resume-offer`): when a
//! shell starts a command (OSC 133 `C`) whose program word is a known agent
//! CLI without cmux's hooks, the app shows one toast for that CLI, "Turn on
//! resume for Antigravity?". With the hooks the agent reports its session,
//! so a terminal brought back after a crash or restart resumes it
//! (docs/program-resume.md).
//!
//! The terminal's reader reads only the program word of the submitted line
//! (Ghostty's semantic input cells, as command history does), in memory, and
//! hands it to the mux's publisher with the command start. There, and never
//! on the reader, the word is matched against the agents the cmux-tui
//! binary knows (cmux-tui-hooks `resume_offer_agent`, installed with
//! [`Mux::set_agent_resume_matcher`]), the person's choices are read
//! (`sessions.askAgentResume`, `sessions.agentResumeNeverAsk`), and the
//! agent's hook files are checked. No word leaves the daemon unless it names
//! an agent to offer; only local Unix connections hear the event.

use std::sync::{Arc, OnceLock};

use serde_json::json;

use super::*;

/// What the cmux-tui binary knows about agent CLIs and their hooks.
#[derive(Clone, Copy)]
pub struct AgentResumeMatcher {
    /// The agent a program word starts, as `(provider id, its name)`;
    /// `None` for anything the offer does not cover (claude and codex
    /// included: their shims hook every session).
    pub agent: fn(&str) -> Option<(&'static str, &'static str)>,
    /// Whether the agent with this provider id has hooks to turn on.
    pub needed: fn(&str) -> bool,
    /// Rewrites the agent's hooks when an older cmux wrote commands of a
    /// shape that never reaches cmux (cmux-tui-hooks `refresh_legacy_hooks`),
    /// whatever the person chose about the offer: they turned the hooks on.
    pub refresh: fn(&str) -> bool,
}

static MATCHER: OnceLock<AgentResumeMatcher> = OnceLock::new();

/// Whether a matcher is installed: without one the reader reads no word.
pub(crate) fn offers_enabled() -> bool {
    MATCHER.get().is_some()
}

/// The program word of a submitted command line: the first word that is
/// not a variable assignment (`FOO=1 agy`), a prefix that runs the next
/// word (`exec`, `command`, `nohup`, `env`, `time`, `noglob`, `builtin`) or
/// an option of such a prefix (`env -i agy`, `time -p agy`), with its quotes
/// and an alias-bypass backslash (`\agy`) removed. `None` for an empty line.
/// Only the line's first command counts (`cd x && agy` starts `cd`); `sudo`
/// is a program, so an agent run as another user is never offered.
pub(crate) fn program_word(line: &str) -> Option<String> {
    const PREFIXES: &[&str] = &["exec", "command", "nohup", "env", "time", "noglob", "builtin"];
    let mut after_prefix = false;
    line.split_whitespace()
        .map(|word| word.trim_matches(|character| character == '\'' || character == '"'))
        .map(|word| word.strip_prefix('\\').unwrap_or(word))
        .find(|word| {
            if word.is_empty() || (after_prefix && word.starts_with('-')) {
                return false;
            }
            if PREFIXES.contains(word) {
                after_prefix = true;
                return false;
            }
            !word.split_once('=').is_some_and(|(name, _)| {
                !name.is_empty() && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
            })
        })
        .map(str::to_string)
}

impl Mux {
    /// Installs what the binary knows about agent CLIs (cmux-tui-hooks). With
    /// none, the daemon never offers.
    pub fn set_agent_resume_matcher(&self, matcher: AgentResumeMatcher) {
        let _ = MATCHER.set(matcher);
    }

    /// A command started on `surface` with program word `program`: emit the
    /// offer when it names an agent the person was not asked not to offer and
    /// whose hooks are not on. On the mux's terminal publisher.
    pub(crate) fn offer_agent_resume(&self, surface: &Surface, program: &str) {
        let Some(matcher) = MATCHER.get() else { return };
        let Some((agent, name)) = (matcher.agent)(program) else { return };
        // Hooks an older installer wrote are rewritten in the background. The
        // daemon reads the command start (OSC 133 `C`) after the shell wrote
        // it, so this CLI may read its config first; the rewrite at daemon
        // start covers that case for the next launch.
        (matcher.refresh)(agent);
        if !crate::user_settings::agent_resume_ask(agent) || !(matcher.needed)(agent) {
            return;
        }
        let Some(runtime) = surface.terminal_runtime_id() else { return };
        let terminal = surface.terminal_public_id().map(|id| id.as_str().to_string());
        self.emit(MuxEvent::AgentResumeOffer(Arc::new(json!({
            "event": "agent-resume-offer",
            "surface": runtime,
            "terminal_id": terminal,
            "agent": agent,
            "name": name,
        }))));
    }
}

#[cfg(test)]
#[path = "agent_resume_offer_tests.rs"]
mod tests;
