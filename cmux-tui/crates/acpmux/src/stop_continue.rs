//! A stop condition's Stop-hook answers that the Claude translator gives (`claude_stdio`): the block
//! cap, the repeat check, and harness magic `continue` ([`Continuation`]). See
//! `hub/stop_condition.rs` for the condition itself; it re-exports these. In base so the translator
//! does not reach up into the hub (RFD 0280).

use serde_json::{Value, json};

/// Claude Code's env var for how many times in a row a Stop hook may block the turn from ending
/// with no tool call between (2.1.330: default 8; the count goes back to 0 after a turn step that
/// ran a tool). Past it, Claude Code ends the turn.
pub(crate) const BLOCK_CAP_ENV: &str = "CLAUDE_CODE_STOP_HOOK_BLOCK_CAP";

/// The cap a stop condition's chat gets: one re-prompt with no new work. A chat that only answers a
/// block with text again (a subagent that waits on the person's OK and says "still holding") ends
/// its turn there, instead of 8 more checks and 8 more hold messages (user, 2026-11-23: "it spams
/// too much 'still holding' even though the turn has ended"). A chat that goes back to work runs a
/// tool, which resets the count, so the goal still keeps it going.
pub(crate) const BLOCK_CAP: &str = "1";

/// The response for the native Stop callback after the condition has already sent the turn back.
/// Claude Code's hook input says `stop_hook_active:true` from the first block of a turn on, tool
/// calls or not. The first stop (`false`) gets an empty successful response, so the prompt check
/// decides. A later stop gets `continue:false`, which Claude Code applies before another block.
pub(crate) fn repeat_stop(input: &Value) -> Value {
    if input.get("stop_hook_active").and_then(Value::as_bool) == Some(true) {
        json!({
            "continue": false,
            "suppressOutput": true,
            "stopReason": "The stop condition was checked once this turn"
        })
    } else {
        json!({})
    }
}

/// Harness magic `continue` (RFD 0158 §15): with it on, a stop condition's chat is sent on
/// while its work moves, instead of at most once a turn ([`repeat_stop`]). Every later stop of a
/// turn the check already sent back goes to the check again (`{}`) until one of three things ends
/// it with `continue: false`:
/// - the soft budget: [`SOFT_BUDGET`] continuations in the turn (Claude Code's own default cap on
///   consecutive blocks is 8, and `/goal` lives under it);
/// - the spin guard: no file and no commit changed since the previous stop
///   ([`worktree_fingerprint`]: HEAD, `git status`, and the size and mtime of each path it lists),
///   so a chat that only reports back to the check ends there, as the §2 spin rule says;
/// - no fingerprint (not a git folder, or git past [`FINGERPRINT_LIMIT`]): it fails open to the
///   rule without the feature, one continuation a turn.
///
/// A reply with no tool call still ends at Claude Code's block cap of one ([`BLOCK_CAP`]).
/// Off by default (Leo, 2026-11-26: "identify all the weird opinionated fleet things we shipped
/// into the app and remove them"): on with `agents.harnessMagic.continue.enabled: true`;
/// `ACPMUX_HM_CONTINUE=0` turns it off whatever the file says (`1` on). Counted per turn on
/// `turn_result.harnessMagic.continue` (`continued`, `spinStopped`, `budgetStopped`,
/// `unreadStopped`).
pub(crate) const CONTINUE_FEATURE: &str = "continue";
/// The setting that turns it on (off unless `true`).
pub(crate) const CONTINUE_SETTING: &str = "agents.harnessMagic.continue.enabled";
/// The most continuations one turn gets with the feature on.
pub(crate) const SOFT_BUDGET: u32 = 8;
/// The longest a stop waits on the fingerprint; Claude Code waits 5 s on the callback.
pub(crate) const FINGERPRINT_LIMIT: std::time::Duration = std::time::Duration::from_secs(2);

#[cfg(test)]
thread_local! {
    /// Turns `continue` on for this test thread, whatever the settings file says.
    pub(crate) static CONTINUE_FOR_TEST: std::cell::Cell<bool> =
        const { std::cell::Cell::new(false) };
}

/// Whether `continue` is on, given the kill switch's value and the settings document.
pub(crate) fn continue_enabled_in(env: Option<&str>, doc: Option<&Value>) -> bool {
    match env.map(|v| v.trim().to_ascii_lowercase()).as_deref() {
        Some("0" | "false" | "off" | "no") => return false,
        Some("1" | "true" | "on" | "yes") => return true,
        _ => {}
    }
    doc.and_then(|d| crate::user_settings::value(d, CONTINUE_SETTING)).and_then(|v| v.as_bool())
        == Some(true)
}

/// Whether `continue` is on now.
pub(crate) fn continue_enabled() -> bool {
    #[cfg(test)]
    if CONTINUE_FOR_TEST.with(std::cell::Cell::get) {
        return true;
    }
    let env = std::env::var(crate::harness_magic_keys::env_key(CONTINUE_FEATURE)).ok();
    let doc = match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => Some(doc),
        _ => None,
    };
    continue_enabled_in(env.as_deref(), doc.as_ref())
}

/// What the folder's work looks like now, as one number: HEAD, the `git status` lines, and the
/// size and mtime of each path they name (a file edited twice keeps its ` M` line). `None` outside
/// a repository or when git fails.
pub(crate) fn worktree_fingerprint(cwd: &std::path::Path) -> Option<u64> {
    use std::hash::{Hash, Hasher};
    let head = crate::git_state::GitState::read(cwd).head?;
    let out = std::process::Command::new("git")
        .arg("-C")
        .arg(cwd)
        .args(["status", "--porcelain=v1", "-z", "--untracked-files=normal"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()
        .filter(|o| o.status.success())?;
    let mut h = std::collections::hash_map::DefaultHasher::new();
    head.hash(&mut h);
    out.stdout.hash(&mut h);
    for record in out.stdout.split(|b| *b == 0).filter(|r| r.len() > 3) {
        let path = cwd.join(String::from_utf8_lossy(&record[3..]).as_ref());
        match std::fs::symlink_metadata(&path) {
            Ok(m) => {
                m.len().hash(&mut h);
                m.modified().ok().hash(&mut h);
            }
            Err(_) => 0u8.hash(&mut h),
        }
    }
    Some(h.finish())
}

/// A turn's `continue` counts.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ContinueCounters {
    /// Later stops handed to the check again, the work having moved.
    pub continued: u64,
    /// Turns ended because nothing changed since the previous stop.
    pub spin_stopped: u64,
    /// Turns ended at [`SOFT_BUDGET`].
    pub budget_stopped: u64,
    /// Turns ended with no fingerprint to compare (the rule without the feature).
    pub unread_stopped: u64,
}

impl ContinueCounters {
    pub(crate) fn to_json(self) -> Value {
        json!({
            "continued": self.continued,
            "spinStopped": self.spin_stopped,
            "budgetStopped": self.budget_stopped,
            "unreadStopped": self.unread_stopped,
        })
    }
}

/// One chat's `continue` state for its current turn.
#[derive(Debug, Default)]
pub(crate) struct Continuation {
    /// Continuations so far this turn (stops the check sent back).
    sent: u32,
    /// The fingerprint at the previous stop.
    last: Option<u64>,
    counters: ContinueCounters,
}

impl Continuation {
    /// The answer to a Stop callback whose input is `input`, with the folder's `fingerprint` now.
    pub(crate) fn on_stop(&mut self, input: &Value, fingerprint: Option<u64>) -> Value {
        let active = input.get("stop_hook_active").and_then(Value::as_bool) == Some(true);
        let last = std::mem::replace(&mut self.last, fingerprint);
        if !active {
            // The turn's first stop: the check decides it.
            self.sent = 0;
            return json!({});
        }
        self.sent = self.sent.saturating_add(1);
        let c = &mut self.counters;
        let reason = if self.sent >= SOFT_BUDGET {
            c.budget_stopped += 1;
            "The stop condition sent this turn on at its continuation budget"
        } else {
            match (last, fingerprint) {
                (Some(a), Some(b)) if a != b => {
                    c.continued += 1;
                    return json!({});
                }
                (Some(_), Some(_)) => {
                    c.spin_stopped += 1;
                    "No file or commit changed since the stop condition last sent this turn on"
                }
                _ => {
                    c.unread_stopped += 1;
                    "The stop condition was checked once this turn"
                }
            }
        };
        json!({"continue": false, "suppressOutput": true, "stopReason": reason})
    }

    /// The turn's counts, and a fresh state for the next turn.
    pub(crate) fn turn_ended(&mut self) -> ContinueCounters {
        std::mem::take(self).counters
    }
}
