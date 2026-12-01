//! Part of `Hub`; see `hub/mod.rs`. The record kinds that change a chat's state: each bumps its
//! `state_seq`, so a watcher's cached state row is stale.

/// Whether a record of `kind` changes the chat's state (bumps its `state_seq`).
pub(super) fn bumps_state_seq(kind: &str) -> bool {
    matches!(
        kind,
        "status"
            | "permission_request"
            | "permission_decision"
            | "permission_auto"
            | "permission_group"
            | "permission_chat_allowance"
            | "turn_started"
            | "turn_result"
            | "turn_end"
            | "turn_error"
            | "stopping"
            | "unstuck"
            | "loop_detected"
            | "loop_cleared"
            | super::harness_sandbox::RECORD_KIND
            | "harness_sandbox_recovered"
            | super::work_below::RECORD_KIND
            | super::asks_below::RECORD_KIND
            | super::background_waits::RECORD_KIND
            | "queued"
            | "dequeued"
            | "queue_removed"
            | "queue_order"
            | "queue_restored"
            | "queue_paused"
            | "queue_resumed"
            | "created"
            | "tags"
            | "rules"
            | super::profile_respawn::RECORD_KIND
    )
}
