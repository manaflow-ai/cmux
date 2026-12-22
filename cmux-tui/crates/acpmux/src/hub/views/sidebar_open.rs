//! Part of `Hub` (`hub/views.rs`). Whether a session's lane asks a client for an opened tab before
//! it draws the session as a sidebar row of its own (`lane.requiresOpen`).

use super::SPAWNED_BY_TAG;
use serde_json::Value;

const COORDINATOR_PARENT_TAG: &str = "mux.parent";

/// Whether a session is agent-started or ephemeral background work and therefore must be
/// explicitly opened before a client projects it into an automatic sidebar row. An ephemeral
/// one-shot (`acpmux exec`, `run --ephemeral`, fs-slot-gate's probes) lives for seconds: drawn,
/// it is a row that appears and is gone (Leo, 2026-11-30: "the sidebar keeps redrawing adjusting
/// things keep moving and getting added"). The durable `parent` and validated `spawnedBy`
/// fields cover current and older daemons; the raw tags preserve the classification when a
/// parent is gone or a coordinator child predates lineage recording.
///
/// A Home Chief's own session is not a chat of the person's either: each turn it runs to answer
/// a message and each node of its memory compactor (optchat-chief `acpmux.rs` `chief_tags`, which
/// tags them at create with [`CHIEF_ROLE_TAG`] `turn` or `compactor`). The Chief purges them
/// seconds to minutes later, so a row drawn for one opened on a chat already deleted (a user
/// report, 2026-12: Priority rows in folders "session" and "slot-2" that said the chat was gone).
pub(super) fn requires_open(summary: &Value) -> bool {
    let nonempty = |value: Option<&Value>| {
        value.and_then(Value::as_str).is_some_and(|value| !value.is_empty())
    };
    let tags = summary.get("tags");
    summary.get("ephemeral").and_then(Value::as_bool) == Some(true)
        || is_chief_internal(tags)
        || nonempty(summary.get("parent"))
        || nonempty(summary.get("spawnedBy"))
        || nonempty(tags.and_then(|tags| tags.get(SPAWNED_BY_TAG)))
        || nonempty(tags.and_then(|tags| tags.get(COORDINATOR_PARENT_TAG)))
        || nonempty(tags.and_then(|tags| tags.get(crate::hub::lane_reports::TAG)))
}

/// optchat-chief's tag naming what one of its own sessions is (its `acpmux.rs` `CHIEF_ROLE_TAG`).
const CHIEF_ROLE_TAG: &str = "cmux.chief.role";

/// The [`CHIEF_ROLE_TAG`] values of the sessions a Home Chief runs for itself (optchat-chief
/// `acpmux.rs`: `chief_tags(.., "turn")` for each turn, `COMPACTOR_ROLE` for each compactor
/// node). Its subagents never carry the tag (they keep `mux.parent`).
const CHIEF_INTERNAL_ROLES: [&str; 2] = ["turn", "compactor"];

/// Whether `tags` (a summary's live tags) mark a Home Chief's own turn or compactor session.
fn is_chief_internal(tags: Option<&Value>) -> bool {
    tags.and_then(|tags| tags.get(CHIEF_ROLE_TAG))
        .and_then(Value::as_str)
        .is_some_and(|role| CHIEF_INTERNAL_ROLES.contains(&role))
}
