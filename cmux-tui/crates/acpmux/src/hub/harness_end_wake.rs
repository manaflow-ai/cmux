//! Part of `Hub`; see `hub/mod.rs`. The end of a harness's own background process, brought to its
//! chat when the harness itself starts no turn for it (cmux#66011: "agent chats end their turn
//! while their own CI/fleet wait is pending and never wake up").
//!
//! - A daemon task (`bg_start`, and what the Bash hook rewrites a background shell into) brings
//!   its end to its chat already (`bg_notify.rs`), and Claude Code runs a turn of its own on its
//!   shells' task notifications (`background_turn.rs`). A Codex background terminal had neither:
//!   an agent that ended its turn with a `cmux-ci wait` or a build still running in one heard
//!   nothing when it ended, and its chat sat idle until someone prompted it.
//! - Codex's bridge marks each such end ([`crate::codex_app_server::END_WAKES`], with the last of
//!   its output) and the registry hands it here ([`HarnessEnd`], `processes.rs` `note_process`):
//!   a process that exited or failed on its own. A kill (the person's or the agent's) and a
//!   process lost with its harness bring nothing: the one who stopped it knows.
//! - It comes as a daemon task's end does ([`Hub::deliver_task_end`]): a tool's notice from
//!   `acpmux`, the command's outcome as its title and the last lines of its output as its body;
//!   one that went well waits `OWN_END_HOLD_MS` in an idle chat's inbox so ends that come close
//!   together wake it once, a failure wakes it at once.
//! - Only while no turn runs: in a running turn the agent itself reads its terminals (Codex hands
//!   a long command back with a session id and the model polls it), so a notice there only
//!   repeats what it sees.
//! - Once per process: its prompt id is `bg-done-<harness>-<task>`, sent with `resend`, so the
//!   same end folded again (a daemon that adopted the running harness) is answered from the
//!   chat's log; a record read back from the log never reaches here (`note_process`).

use super::bg_notify::{PROMPT_PREFIX, TaskEnd};
use super::processes::HarnessEnd;
use super::*;
use cmux_json::JsonSet as _;

/// Lines of the process's output the notice carries at most.
const NOTICE_LINES: usize = 20;

impl Hub {
    /// Brings `end` to chat `session` (module docs), off the caller's path.
    pub(super) fn harness_end_wake(self: &Arc<Self>, session: &Arc<Session>, end: HarnessEnd) {
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        let (hub, session) = (self.clone(), session.clone());
        runtime.spawn(async move { hub.harness_end_to_chat(&session, end).await });
    }

    /// [`Self::harness_end_wake`]'s send.
    pub(super) async fn harness_end_to_chat(
        self: &Arc<Self>,
        session: &Arc<Session>,
        end: HarnessEnd,
    ) {
        if self.stopping.load(Ordering::SeqCst)
            || session.closing.load(Ordering::SeqCst)
            || session.purged.load(Ordering::SeqCst)
            || session.status() == SessionStatus::Closed
        {
            return;
        }
        // A running turn reads its own terminals (module docs).
        if session.turn().is_some() || session.harness_turn.load(Ordering::SeqCst) {
            return;
        }
        let notice = end_notice(&end);
        let text = crate::prompt_provenance::notice_text(&notice, &notice_body(&end));
        let mut provenance = crate::prompt_provenance::notice(&notice, &session.id);
        provenance.set("processId", json!(end.id));
        let harness = crate::web_modes::family_of(&session.meta());
        let prompt_id = format!("{PROMPT_PREFIX}{harness}-{}", end.task);
        // A harness's own process: no daemon task of the chat joins it, and it wakes the chat as the
        // harness run in a terminal would.
        let task = TaskEnd {
            prompt_id,
            text,
            provenance,
            ok: end.ok,
            orphan: false,
            company: false,
            polling: false,
        };
        self.deliver_task_end(session, task, || {}).await;
    }
}

/// The end's notice: its outcome as the title, `warn` unless it went well.
fn end_notice(end: &HarnessEnd) -> Value {
    let state = if end.ok { "exited" } else { "failed" };
    let view = json!({"state": state, "command": end.command, "exitCode": end.exit_code});
    let (summary, _) = crate::bg_run::outcome(&view);
    let severity = if end.ok { "info" } else { "warn" };
    json!({"sender": "acpmux", "severity": severity, "title": summary})
}

/// The notice's body: the process, its command, and the last [`NOTICE_LINES`] lines it printed.
fn notice_body(end: &HarnessEnd) -> String {
    let mut body =
        format!("Background terminal {}: {}", end.task, crate::bg_run::label(None, &end.command));
    if let Some(sub) = &end.subagent {
        body.push_str(&format!("\nYour subagent {sub} started it."));
    }
    let text = end.tail.as_deref().unwrap_or_default();
    let lines: Vec<&str> = text.lines().collect();
    let tail = lines.get(lines.len().saturating_sub(NOTICE_LINES)..).unwrap_or_default();
    if tail.iter().all(|l| l.trim().is_empty()) {
        body.push_str("\nIt printed nothing.");
    } else {
        body.push_str(&format!("\nLast {} lines of its output:\n", tail.len()));
        body.push_str(&tail.join("\n"));
    }
    body
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "harness_end_wake_tests.rs"]
mod tests;
