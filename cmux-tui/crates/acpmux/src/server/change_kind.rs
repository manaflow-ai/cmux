//! Part of the server; see `server/mod.rs`. Which mux records a watcher
//! hears of as `_acpmux/session_changed`, and the `kind` each is sent as.

/// The `kind` a mux record is sent as, or None when watchers do not hear of it.
pub(crate) fn session_change_kind(record_kind: &str) -> Option<&str> {
    Some(match record_kind {
        "status"
        | "created"
        | "user_message"
        | "turn_end"
        | "turn_error"
        | "renamed"
        | "titled"
        | "forked"
        | "imported"
        // The chat moved to another machine: the row's `movedTo` (`hub/transfer_out.rs`).
        | "transferred"
        // A chat moved in from another machine (`hub/transfer_in.rs`): the app on this machine shows it
        // in its sidebar, so the person can work in it or move it back from here.
        | "transferred_in"
        | "permission_request"
        | "permission_decision"
        | "permission_group"
        | "permission_chat_allowance"
        | "mode"
        | "model"
        | "config"
        | "policy"
        | "tools"
        | "rules"
        | "tags"
        | "turn_started"
        | "turn_result"
        | "git"
        | "subsession"
        | "watch_started"
        | "watch_taken_over"
        // The row's `retry` came or went (`hub/auto_resume.rs`).
        | "auto_resume_scheduled"
        | "auto_resume_restored"
        | "auto_resume_stopped"
        | "auto_resume_skipped"
        | "auto_resume_exhausted"
        // A turn the row showed `retryDeciding` for gets no retry.
        | "auto_resume_settled"
        // Work the session started runs past its turn, or ended (`hub/work_below.rs`).
        | "subagents_working"
        // A sub-session below it started or stopped waiting on the person (`hub/asks_below.rs`).
        | "subsessions_waiting"
        // How many subagents run changed, or a background command started or ended: the
        // summary's `subagentsRunning`, `subagentNames` and `commandsRunning` (`hub/views.rs`).
        | "subagents_running"
        | "process_update"
        // Loop episodes must reach sidebar and attached summary watchers immediately.
        | "loop_detected"
        | "loop_cleared"
        // Its harness refuses every command: its own sandbox did not start (`hub/harness_sandbox.rs`).
        | "harness_sandbox_failed"
        | "harness_sandbox_recovered"
        // What its harness spent and holds, read after a turn (`hub/usage_view.rs`).
        | "usage_stats"
        // The person approved a plan (`hub/plan_build.rs`): the row's `approvedPlan`.
        | "approved_plan" => record_kind,
        // A Stop's turn reads `stopping`, or a stuck chat works again: the row's `state`.
        "stopping" | "stop_escalated" | "stop_restarted" | "unstuck" => "status",
        k if k == "dequeued" || k.starts_with("queue") => "queue",
        "permission_auto" => "permission_resolved",
        "permission_reissued" => "permission_request",
        "available_commands_update" => "commands",
        _ => return None,
    })
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "change_kind_tests.rs"]
mod tests;
