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
//! A `script` also says which one ([`with_script_origin`]): `by`, the program that ran the
//! create, and `via`, the launchd job or systemd unit that started it, read from the unix
//! socket peer's process chain. Leo, 2026-12-08: "we should have more visibility into them and
//! stuff ... we want to reduce the amount we dont have visibility to": most fleet chats read only
//! `{"kind":"script"}`, which named no script. Provenance only, never proof: it grants nothing.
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
/// The longest `by` or `via`, in characters.
const MAX_NAME: usize = 128;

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
}

/// An agent session `id` with meta `m` created it.
pub(crate) fn agent(id: &str, m: &SessionMeta) -> CreatedBy {
    CreatedBy {
        kind: CreatorKind::Agent,
        workspace: m.workspace_id.clone(),
        session: Some(id.to_owned()),
        by: None,
        via: None,
    }
}

/// Agent session `id` created it, from its workspace when it is here.
pub(crate) fn owner(hub: &Hub, id: &str) -> CreatedBy {
    match hub.session_meta_by_id(id) {
        Some(m) => agent(id, &m),
        None => CreatedBy {
            kind: CreatorKind::Agent,
            workspace: None,
            session: Some(id.to_owned()),
            by: None,
            via: None,
        },
    }
}

/// A peer's [`FIELD`] stamp, when it is well formed.
fn stamped(meta: Option<&Value>) -> Option<CreatedBy> {
    let by: CreatedBy = serde_json::from_value(meta?.get(FIELD)?.clone()).ok()?;
    let fits =
        |id: &Option<String>| id.as_ref().is_none_or(|id| !id.is_empty() && id.len() <= MAX_ID);
    let named = |v: &Option<String>| v.as_deref().is_none_or(|v| one_name(v).is_some());
    (fits(&by.workspace) && fits(&by.session) && named(&by.by) && named(&by.via)).then_some(by)
}

/// `value` when it is one short line: what `by` and `via` may hold.
fn one_name(value: &str) -> Option<String> {
    let value = value.trim();
    (!value.is_empty()
        && value.chars().count() <= MAX_NAME
        && !value.chars().any(|c| c.is_control() || (c.is_whitespace() && c != ' ')))
    .then(|| value.to_owned())
}

/// `by` with a `script` creator's program and service unit (module docs), read from
/// `peer_pid`'s process chain off the async workers. Any other creator, or no pid, as it was.
pub(crate) async fn with_script_origin(mut by: CreatedBy, peer_pid: Option<u32>) -> CreatedBy {
    let (CreatorKind::Script, Some(pid)) = (by.kind, peer_pid) else { return by };
    if let Some((program, unit)) = crate::stamp_pool::run(move || script_origin(pid)).await {
        by.by = program;
        by.via = unit;
    }
    by
}

/// The program that ran `pid` and the nearest service unit above it.
fn script_origin(pid: u32) -> (Option<String>, Option<String>) {
    let program = crate::sender_program::program_name(pid).as_deref().and_then(one_name);
    let unit = crate::sender_harness::ancestors(pid).into_iter().find_map(unit_of);
    (program, unit)
}

#[cfg(target_os = "macos")]
fn unit_of(pid: u32) -> Option<String> {
    launchd_label(&crate::agent_host::tree::environ(pid)?)
}

#[cfg(target_os = "linux")]
fn unit_of(pid: u32) -> Option<String> {
    systemd_unit(&std::fs::read_to_string(format!("/proc/{pid}/cgroup")).ok()?)
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn unit_of(_pid: u32) -> Option<String> {
    None
}

/// A launchd job's label: launchd sets `XPC_SERVICE_NAME` to it for the job's processes. `0` (no
/// job: a login shell) and an app's own (`application.…`, a person's terminal) name none.
#[cfg(any(target_os = "macos", test))]
pub(crate) fn launchd_label(env: &[(String, String)]) -> Option<String> {
    let label = env.iter().find(|(k, _)| k == "XPC_SERVICE_NAME")?.1.trim();
    (label != "0" && !label.starts_with("application.")).then_some(label).and_then(one_name)
}

/// A systemd unit from `/proc/<pid>/cgroup`: the deepest `.service` or `.timer` in its path,
/// never a login's own `user@UID.service`; a `session-N.scope` (an ssh login) names none.
#[cfg(any(target_os = "linux", test))]
pub(crate) fn systemd_unit(cgroup: &str) -> Option<String> {
    cgroup.lines().find_map(|line| {
        let path = line.rsplit_once(':')?.1;
        path.rsplit('/')
            .find(|part| {
                (part.ends_with(".service") || part.ends_with(".timer"))
                    && !part.starts_with("user@")
            })
            .and_then(one_name)
    })
}

impl Hub {
    /// Who creates a session from a connection that proved `c` (module docs).
    pub fn creator_of(&self, c: Creator<'_>) -> CreatedBy {
        let named = |kind| CreatedBy {
            kind,
            workspace: c.workspace.clone(),
            session: None,
            by: None,
            via: None,
        };
        match c.control {
            Control::Peer => return stamped(c.meta).unwrap_or_else(|| named(CreatorKind::Script)),
            Control::Web => return named(CreatorKind::Person),
            Control::Local => {}
        }
        if c.person {
            return named(CreatorKind::Person);
        }
        match c.caller.and_then(|id| Some((id, self.session_meta_by_id(id)?))) {
            // A short-lived session's creations are its answering session's (`reply_to.rs`).
            Some((id, m)) => match self.session_by_id(id).and_then(|s| self.answerer_of(&s)) {
                Some(answerer) => agent(&answerer.id, &answerer.meta()),
                None => agent(id, &m),
            },
            None => named(CreatorKind::Script),
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "created_by_tests.rs"]
mod tests;
