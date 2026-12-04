//! Part of `Hub`; see `hub/mod.rs`. A chat opened in the app as one of the person's chats.
//!
//! `cmux agents chat new` (what Chief runs to start work for the person) makes the chat New
//! Agent Chat makes: a tab the person reads and talks to. It reaches acpmux from the agent's
//! shell, though, so the connection proves an agent (`created_by.rs`), and every rule that asks
//! "is this the person's chat?" said no: the create skipped the warm spare (`lifecycle.rs`
//! `agent_starter`, `not_person`), Claude Code started with prompt suggestions off
//! (`host_level.rs` `start_params`), and its requests went out at the background class
//! (`subrouter_priority.rs`). On one Mac (2026-12-03) Chief-started chats took a median 5.3 s
//! from create to first output against 2.1 s for a composer chat that took a spare (cmux#74099).
//!
//! `session/new` takes `_meta.acpmux.openedForPerson: true` ([`FIELD`], [`requested`]) from a
//! local connection (never a Web or peer one). The chat records it
//! (`SessionMeta::opened_for_person`) and every start decision reads [`starts_as_persons`]: it
//! starts as a chat the person made does. Who created it does not change: `createdBy` stays the
//! agent, so the policy it inherits, its lineage and its lane report are the same as before.
//!
//! The flag grants nothing a local client could not already ask for: the `priority` tag
//! (`subrouter_priority::asked_tag`) already sets the interactive class and takes a spare for a
//! script's create (`host_level::pool_serves_person`).

use super::*;

/// The `_meta.acpmux` field of a `session/new`.
pub(crate) const FIELD: &str = "openedForPerson";

/// Whether `meta` (the request's `_meta.acpmux`) asks for a chat opened for the person, from a
/// connection that may ask (`local`: not a Web or peer one). Absent, null or false: no; anything
/// but a boolean is refused.
pub(crate) fn requested(meta: Option<&Value>, local: bool) -> Result<bool, RpcError> {
    match meta.and_then(|m| m.get(FIELD)) {
        None | Some(Value::Null) => Ok(false),
        Some(Value::Bool(b)) => Ok(*b && local),
        Some(_) => Err(RpcError::invalid_params(format!("{FIELD}: must be true or false"))
            .with_data(json!({"reason": "opened_for_person.invalid"}))),
    }
}

/// Whether a chat created by `created_by` starts as the person's: the person made it
/// (`host_level::made_for_a_person`), or it was opened for them (`opened`).
pub(crate) fn starts_as_persons(
    created_by: Option<&crate::store::CreatedBy>,
    person: bool,
    opened: bool,
) -> bool {
    opened || super::host_level::made_for_a_person(created_by, person)
}

#[cfg(test)]
#[path = "opened_for_person_tests.rs"]
mod tests;
