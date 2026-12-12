//! VM activity sender (plans/cmux-next/cloud-automation.md 27). The daemon owns three facts
//! for the Cloud VM agent: when a person last gave input, when an agent last acted, and how
//! many sessions are live. `subscribe-activity` gets a snapshot, then `activity-changed`
//! events pushed on change, at most one per second (leading edge plus one trailing event).
//! Times and counts only: no content and no surface ids leave the daemon.
//!
//! The stream's state and its worker are in `crate::activity_stream`, below `server`; this module has the verb,
//! who counts as a person, and the counts an event carries.

use std::sync::{Arc, PoisonError};

use serde_json::{Value, json};

use super::{MessageWriter, Mux};
use crate::AgentState;
use crate::activity_stream::{ActivitySubscriber, PERSON_KINDS};
use crate::request_origin::RequestOrigin;
use crate::resource::ResourceOperation;
use crate::server::MuxClientRegistryExt as _;

/// `terminal.input` for extensions (`crate::activity_stream::input_signal`), below `server` with the stream.
pub(crate) use crate::activity_stream::input_signal;

pub(crate) const CAPABILITY: &str = "vm-activity-v1";
/// Advertised with [`CAPABILITY`] by a daemon whose activity also carries the wake-to-first-echo marks
/// (`last_person_attach_at_ms`, `echo_input_at_ms`, `echo_at_ms`): the Cloud agent's resume timing
/// (cmux-host `cloud/wake_echo.rs`) reads them only from a daemon that advertises this. An older daemon
/// sends neither the capability nor the fields, and the agent's wake event then names no attach or echo.
pub(crate) const ECHO_CAPABILITY: &str = "vm-activity-echo-v1";
/// `set-client-info` kinds of a person's chat connection (`agent-session-attach-v1`), beside
/// [`PERSON_KINDS`]: the app's chat client names itself by its command
/// (`AgentSessionAttachClient.swift` `clientInfoKind`), the phone by `ios`. Observers
/// (`agent-session-observe`), agents, timers and automation never count.
const CHAT_PERSON_KINDS: [&str; 2] = ["agent-session-attach", "ios"];

/// `subscribe-activity`: `client` gets a snapshot now, then `activity-changed` events on `writer`.
pub(super) fn subscribe(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
) -> anyhow::Result<Value> {
    mux.activity.subscribe(mux, client, Arc::new(writer.clone()), snapshot)
}

impl ActivitySubscriber for MessageWriter {
    fn is_open(&self) -> bool {
        MessageWriter::is_open(self)
    }

    fn send(&self, event: &Value) -> bool {
        self.send_control(event).is_ok()
    }
}

/// A person's client: the verified app's main connection (origin `user`), or a connection
/// attached to a surface whose `set-client-info` kind is a person's client. Agents and
/// automation (no attach, or another kind) never count, so they cannot keep a machine awake.
fn is_person(mux: &Mux, client: u64) -> bool {
    let state = mux.control_clients().state.lock().unwrap_or_else(PoisonError::into_inner);
    state.clients.get(&client).is_some_and(|c| {
        c.origin.derive() == RequestOrigin::User
            || (!c.attached.is_empty()
                && c.kind.as_deref().is_some_and(|k| PERSON_KINDS.contains(&k)))
    })
}

/// A person's chat connection (`agent-session-attach-v1`): the verified app's main connection, or
/// one whose `set-client-info` kind is a person's client or a person's chat client. An observer,
/// an agent, a timer or automation (no kind, or another kind) never counts.
pub(super) fn is_chat_person(mux: &Mux, client: u64) -> bool {
    let state = mux.control_clients().state.lock().unwrap_or_else(PoisonError::into_inner);
    state.clients.get(&client).is_some_and(|c| {
        c.origin.derive() == RequestOrigin::User
            || c.kind
                .as_deref()
                .is_some_and(|k| PERSON_KINDS.contains(&k) || CHAT_PERSON_KINDS.contains(&k))
    })
}

/// Browser pointer, wheel or key input that succeeded (server/browser_input.rs).
pub(super) fn note_person_input(mux: &Mux, client: u64) {
    if is_person(mux, client) {
        mux.activity.note_user_input();
    }
}

/// A v2 `terminal.input.*` operation that succeeded counts when a person's client sent it.
pub(super) fn note_resource_input(
    mux: &Mux,
    client: u64,
    operation: ResourceOperation,
    response: &Value,
) {
    let input = matches!(
        operation,
        ResourceOperation::TerminalInputWrite
            | ResourceOperation::TerminalInputKeys
            | ResourceOperation::TerminalInputMouse
            | ResourceOperation::TerminalInputFocus
    );
    if input && response["ok"] == true {
        note_person_input(mux, client);
    }
}

/// The terminal id a v2 `terminal.input.write` or `terminal.input.keys` names (`term_…`), the only
/// typing `terminal.input` counts on this path; a selector such as `current` names none.
pub(super) fn typed_terminal(
    operation: ResourceOperation,
    selectors: &crate::ResourceSelectors,
) -> Option<String> {
    matches!(
        operation,
        ResourceOperation::TerminalInputWrite | ResourceOperation::TerminalInputKeys
    )
    .then(|| selectors.terminal.clone())
    .flatten()
    .filter(|terminal| terminal.starts_with("term_"))
}

/// A person's v2 typing that succeeded counts toward its terminal's next `terminal.input` event
/// (`activity_stream/input_signal.rs`); an agent's or a script's never does.
pub(super) fn note_resource_typing(
    mux: &Mux,
    client: u64,
    terminal: Option<&str>,
    response: &Value,
) {
    if terminal.is_some() && response["ok"] == true && is_person(mux, client) {
        mux.activity.input.note(terminal);
    }
}

/// Counts are read at emit time from their owners (client registry, agent roster); the stream adds the echo
/// marks after them (crate::activity_stream).
fn snapshot(mux: &Mux, (user_input_ms, agent_action_ms): (Option<u64>, Option<u64>)) -> Value {
    let attached_clients = {
        let state = mux.control_clients().state.lock().unwrap_or_else(PoisonError::into_inner);
        state
            .clients
            .values()
            .filter(|c| {
                !c.attached.is_empty()
                    && c.kind.as_deref().is_some_and(|k| PERSON_KINDS.contains(&k))
            })
            .count()
    };
    let live_agents = mux
        .list_agents(None, None)
        .iter()
        .filter(|a| matches!(a.state, AgentState::Working | AgentState::Blocked))
        .count();
    json!({
        "attached_clients": attached_clients,
        "live_agents": live_agents,
        "last_user_input_at_ms": user_input_ms,
        "last_agent_action_at_ms": agent_action_ms,
    })
}
