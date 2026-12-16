//! The oldest version of each agent CLI cmux runs, and whether an installed one is older: the
//! one record every Update prompt reads (Leo, 2026-12-08, asking to fix our versioning: he
//! saw "Update Claude Code" with Claude Code current). `_acpmux/harness/health` rows
//! carry it as `minimum` and `updateNeeded`, beside `version`, `latest` and `outdated` (a newer
//! release exists, which is no reason to stop anyone), and the one update action is the row's
//! `update` plan (`_acpmux/harness/update`).
//!
//! Only a floor cmux depends on is listed, each with the code that needs it. A CLI with none
//! listed never needs an update, and a version that cannot be compared (missing, a dev build's
//! `0.0.0-next`) never does either: missing evidence is no prompt.

use super::probe;

/// The families with a floor, and the version each needs at least.
pub const MINIMUMS: &[(&str, &str)] = &[
    // `claude auth login --claudeai` and `claude auth status --json`, which every in-place Claude
    // sign-in runs (`agent_login::start`, `claude_status`), arrived in Claude Code 2.1.41.
    ("claude", "2.1.41"),
    // `agy acp` (its ACP server, the only way cmux runs it) arrived in agy 1.5.0
    // (`hub/mod.rs`'s probe note); `--gemini-dir` account homes (`route_account`) ride on it.
    ("antigravity", "1.5.0"),
    // Older Codex refuses the session hooks every Codex chat starts with (`codex_repo_gate`).
    ("codex", crate::codex_repo_gate::MIN_VERSION),
];

/// The families the audit covers, each answered by [`minimum`] (None: no floor).
pub const AUDITED: [&str; 8] =
    ["claude", "codex", "antigravity", "gemini", "opencode", "pi", "cursor", "grok"];

/// `family`'s floor, if cmux has one.
pub fn minimum(family: &str) -> Option<&'static str> {
    MINIMUMS.iter().find(|(f, _)| *f == family).map(|(_, v)| *v)
}

/// Whether `installed` is older than `minimum`: only when both are known and compare.
pub fn update_needed(installed: Option<&str>, minimum: Option<&str>) -> bool {
    match (installed, minimum) {
        (Some(installed), Some(minimum)) => {
            probe::compare_versions(installed, minimum) == Some(std::cmp::Ordering::Less)
        }
        _ => false,
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "minimum_tests.rs"]
mod tests;
