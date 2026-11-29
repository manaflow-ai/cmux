//! Who created a session (`SessionMeta::created_by`, the summary's `createdBy`): the person, an
//! agent session or a script, in the shape cmux-tui's `workspace.create {created_by}` takes, so
//! the app places a chat an agent or a script made below its creator as it places a workspace.
//!
//! Decided once by the daemon, at creation, from what the connection proved, never from a
//! request value:
//! - `agent`: a connection that proved with its caller token that it runs in session S
//!   (`acpmux new` in S's shell, `hub/person.rs` (a)) and is not the person, or S's
//!   `start_session` tool (`subsessions.rs`). `session` is S, `workspace` S's workspace.
//! - `person`: this host's app or a connection that proved it is the person (`person_asks`),
//!   and a Web client (the person's phone or browser), told by its connection
//!   (`remote_guard::proven_control`), never by a request marker such as `via`.
//! - `script`: any other client: the CLI outside a chat, a script, a Cloud trigger
//!   (`server/trigger_chat.rs`, from the trigger's workspace).
//!
//! A workflow's agent activity (`workflow_activity.rs`) is its owning agent's.
//!
//! A `script` also says how it came in and who ran it (`via`, `launcher`), from the unix socket
//! peer's process chain (`sender_program::launch`), and every answer names the machine that
//! decided it (`host`): what the router's workaround ledger counts per launcher, fleet-wide
//! (RFD 0220 B6). Provenance only: nothing grants on it.
//!
//! A peer daemon forwarding a start stamps its own answer as `_meta.acpmux.createdBy`
//! ([`FIELD`]); the host takes it only from a proven peer (`Control::Peer`), else ignores it.
//! `workspace` for a person or a script is the workspace the create named.

use super::*;
use crate::store::{CreatedBy, CreatorKind};

/// `_meta.acpmux` field of a `session/new` a peer daemon forwards: its own [`CreatedBy`].
pub const FIELD: &str = "createdBy";
/// The longest workspace or session id a peer's stamp may carry.
const MAX_ID: usize = 256;

/// What a `session/new`'s connection proved, for [`Hub::creator_of`].
pub struct Creator<'a> {
    /// The connection proved it is the person, or is this host's app.
    pub person: bool,
    /// The session the connection proved it runs in (`Conn::caller`).
    pub caller: Option<&'a str>,
    /// The connection's own proof (`remote_guard::proven_control`), not a request's marker.
    pub control: Control,
    /// The request's `_meta.acpmux`, read for [`FIELD`] from a proven peer only.
    pub meta: Option<&'a Value>,
    /// The workspace the create named (`_meta.acpmux.workspaceId`).
    pub workspace: Option<String>,
    /// The unix socket peer's process chain (`sender_program::launch_of`), read for a `script`.
    pub launch: crate::sender_program::Launch,
}

/// An agent session `id` with meta `m` created it.
pub(crate) fn agent(id: &str, m: &SessionMeta) -> CreatedBy {
    CreatedBy {
        kind: CreatorKind::Agent,
        workspace: m.workspace_id.clone(),
        session: Some(id.to_owned()),
        ..Default::default()
    }
}

/// Agent session `id` created it, from its workspace when it is here.
pub(crate) fn owner(hub: &Hub, id: &str) -> CreatedBy {
    match hub.session_meta_by_id(id) {
        Some(m) => agent(id, &m),
        None => CreatedBy {
            kind: CreatorKind::Agent,
            session: Some(id.to_owned()),
            ..Default::default()
        },
    }
}

/// A peer's [`FIELD`] stamp, when it is well formed. Its `via`, `launcher` and `host` are the
/// forwarding daemon's own reading; one that does not fit is dropped, not the stamp.
fn stamped(meta: Option<&Value>) -> Option<CreatedBy> {
    let mut by: CreatedBy = serde_json::from_value(meta?.get(FIELD)?.clone()).ok()?;
    let fits =
        |id: &Option<String>| id.as_ref().is_none_or(|id| !id.is_empty() && id.len() <= MAX_ID);
    if !(fits(&by.workspace) && fits(&by.session)) {
        return None;
    }
    by.via = by.via.filter(|v| v == "ssh");
    by.launcher = by.launcher.filter(|l| one_word(l, MAX_LAUNCHER));
    by.host = by.host.filter(|h| host_label(h));
    Some(by)
}

/// The longest launcher name a stamp may carry (`sender_program`'s name bound).
const MAX_LAUNCHER: usize = 128;

fn one_word(text: &str, max: usize) -> bool {
    !text.is_empty() && text.len() <= max && !text.chars().any(char::is_control)
}

/// A short host name: letters, digits, `-` and `_`, at most 64 bytes.
fn host_label(host: &str) -> bool {
    !host.is_empty()
        && host.len() <= 64
        && host.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

/// This machine's short host name, for [`CreatedBy::host`].
fn this_host() -> Option<String> {
    crate::sent_by::this_host().filter(|h| host_label(h))
}

impl Hub {
    /// Who creates a session from a connection that proved `c` (module docs).
    pub fn creator_of(&self, c: Creator<'_>) -> CreatedBy {
        let named = |kind| CreatedBy { kind, workspace: c.workspace.clone(), ..Default::default() };
        let here = |by: CreatedBy| CreatedBy { host: this_host(), ..by };
        match c.control {
            // A peer's stamp names its own host; an older peer's names none.
            Control::Peer => return stamped(c.meta).unwrap_or_else(|| named(CreatorKind::Script)),
            Control::Web => return here(named(CreatorKind::Person)),
            Control::Local => {}
        }
        if c.person {
            return here(named(CreatorKind::Person));
        }
        here(match c.caller.and_then(|id| Some((id, self.session_meta_by_id(id)?))) {
            Some((id, m)) => agent(id, &m),
            None => CreatedBy {
                via: c.launch.via.map(str::to_owned),
                launcher: c.launch.launcher.filter(|l| one_word(l, MAX_LAUNCHER)),
                ..named(CreatorKind::Script)
            },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_peers_stamp_keeps_its_launcher_and_host_and_drops_what_does_not_fit() {
        let meta = json!({FIELD: {
            "kind": "script", "via": "ssh", "launcher": "lane-fanout", "host": "cherry-chi-1",
        }});
        let by = stamped(Some(&meta)).unwrap();
        assert_eq!(by.via.as_deref(), Some("ssh"));
        assert_eq!(by.launcher.as_deref(), Some("lane-fanout"));
        assert_eq!(by.host.as_deref(), Some("cherry-chi-1"));
        let meta = json!({FIELD: {
            "kind": "script", "via": "telnet", "launcher": "a\nb", "host": "evil host/x",
        }});
        let by = stamped(Some(&meta)).unwrap();
        assert_eq!((by.via, by.launcher, by.host), (None, None, None));
        // An older peer's stamp reads as before.
        let by = stamped(Some(&json!({FIELD: {"kind": "agent", "session": "s1"}}))).unwrap();
        assert_eq!(
            by,
            CreatedBy {
                kind: CreatorKind::Agent,
                session: Some("s1".into()),
                ..Default::default()
            }
        );
    }

    #[test]
    fn a_created_by_without_the_new_fields_serializes_as_before() {
        let by = CreatedBy { kind: CreatorKind::Script, ..Default::default() };
        assert_eq!(serde_json::to_value(&by).unwrap(), json!({"kind": "script"}));
    }
}
