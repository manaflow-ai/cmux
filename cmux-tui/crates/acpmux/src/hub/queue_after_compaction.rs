//! The person's prompt next in line behind a running `/compact` turn starts when the compaction
//! ends: its `queued` record says `afterCompaction`, so a client keeps its bubble in the
//! transcript under the compaction, never a composer queue row that mounts and leaves a moment
//! later and moves the composer (Leo, 2026-11-29: "when you press enter, the stuff should just
//! start playing").

use super::super::*;
use super::Slot;
use cmux_json::JsonSet as _;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "after_compaction_tests.rs"]
mod after_compaction_tests;

/// Whether `p` is the person's prompt sent while the running turn is a `/compact`: the turn ends
/// with its compaction, so the prompt starts then (`enqueue_admitted`'s `afterCompaction`). Not
/// gated on `Session::compacting`: the agent announces the compaction a moment after the turn
/// opens, and a prompt sent in that gap went to the composer's queue row, which mounted and left
/// when the turn ended and moved the composer (snappy-bench `mid-compaction`, 7 of 12 shifted).
pub(in super::super) fn after_compaction(session: &Session, p: &Slot<'_>) -> bool {
    p.agent.is_none()
        && !p.after_turn
        && super::queue_origin::of(p.provenance, None) == super::queue_origin::QueueOrigin::Person
        && session
            .turn
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|turn| super::auto_resume::resent_command(&turn.prompt_preview).is_some())
}

/// Marks the `queued` record of the prompt at `position` `afterCompaction` when it waits on one.
pub(in super::super) fn mark(queued: &mut Value, behind_compact: bool, position: u64) {
    if behind_compact && position == 1 {
        queued.set("afterCompaction", json!(true));
    }
}
