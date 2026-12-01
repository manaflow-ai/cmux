//! The person's prompt next in line behind a `/compact` still compacting starts when the
//! compaction ends: its `queued` record says `afterCompaction`, so a client keeps its bubble in the
//! transcript under the compaction, never a composer queue row that mounts and leaves a moment
//! later and moves the composer (Leo, 2026-11-29: "when you press enter, the stuff should just
//! start playing").

use super::super::*;
use super::Slot;
use cmux_json::JsonSet as _;
use std::sync::atomic::Ordering;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "after_compaction_tests.rs"]
mod after_compaction_tests;

/// Whether `p` is the person's prompt sent while the running turn is a `/compact` that still
/// compacts: the turn ends with the compaction, so the prompt starts then
/// (`enqueue_admitted`'s `afterCompaction`).
pub(in super::super) fn after_compaction(session: &Session, p: &Slot<'_>) -> bool {
    p.agent.is_none()
        && !p.after_turn
        && super::queue_origin::of(p.provenance, None) == super::queue_origin::QueueOrigin::Person
        && session.compacting.load(Ordering::SeqCst)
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
