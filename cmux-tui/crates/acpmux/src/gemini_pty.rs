//! Gemini CLI runs its shell tool without a PTY under acpmux.
//!
//! Gemini CLI (0.72.1, `packages/core/src/services/shellExecutionService.ts`) runs each shell
//! call on `@lydell/node-pty` by default (`tools.shell.enableInteractiveShell`). On macOS that
//! spawn leaks `/dev/ptmx` masters in the Gemini process; its own `closeOrphanMasterFd` guard
//! does not catch them all, so a long-lived `gemini --experimental-acp` keeps one or more PTYs per
//! shell call until it exits. A Mac allows 511 (`kern.tty.ptmx_max`): on 2026-12-08 twenty
//! Gemini chats held 490 of them and the person's cmux could open no new terminal ("open a PTY:
//! Device not configured, 527 PTYs open of 511").
//!
//! Over ACP nothing draws that PTY: the client sees the call's text output only. So every Gemini
//! launch gets `GEMINI_PTY_INFO=child_process` (`packages/core/src/utils/getPty.ts`), which runs
//! the shell tool on plain pipes; the output reaches the chat as before. A value the launch or
//! the daemon already has wins, so a person can still choose the PTY.

use std::collections::BTreeMap;

/// The variable Gemini CLI's `getPty` reads.
pub(crate) const GEMINI_PTY_INFO: &str = "GEMINI_PTY_INFO";
/// Its value for "no PTY: run shell calls as child processes".
pub(crate) const CHILD_PROCESS: &str = "child_process";

/// `env` of a `family` launch with Gemini's shell kept off PTYs, unless the launch's own env or
/// the daemon's (`daemon`, which the child inherits) already says how. Only family `gemini`:
/// Antigravity's `agy` and every other agent are left alone.
pub(crate) fn keep_shell_off_ptys(
    env: &mut BTreeMap<String, String>,
    family: &str,
    daemon: impl Fn(&str) -> Option<String>,
) {
    if family != "gemini" || env.contains_key(GEMINI_PTY_INFO) || daemon(GEMINI_PTY_INFO).is_some()
    {
        return;
    }
    env.insert(GEMINI_PTY_INFO.to_owned(), CHILD_PROCESS.to_owned());
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "gemini_pty_tests.rs"]
mod tests;
