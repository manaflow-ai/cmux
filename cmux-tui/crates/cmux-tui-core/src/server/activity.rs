//! VM activity sender (plans/cmux-next/cloud-automation.md 27). The daemon owns three facts
//! for the Cloud VM agent: when a person last gave input, when an agent last acted, and how
//! many sessions are live. `subscribe-activity` gets a snapshot, then `activity-changed`
//! events pushed on change, at most one per second (leading edge plus one trailing event).
//! Times and counts only: no content and no surface ids leave the daemon.
//!
//! No polling: the worker thread blocks on a condvar until a change arrives and waits with a
//! timeout only to keep the one-second spacing. It exits when the last subscriber leaves.
//!
//! The stream itself is `crate::activity_stream`; this module is `server`'s side: the capability
//! names, which connections are a person's, and the message writer as a subscriber.

use std::sync::PoisonError;

use serde_json::Value;

use super::{MessageWriter, Mux};
use crate::activity_stream::{ActivitySubscriber, CHAT_PERSON_KINDS, PERSON_KINDS};
use crate::request_origin::RequestOrigin;
use crate::resource::ResourceOperation;

pub(crate) const CAPABILITY: &str = "vm-activity-v1";
/// Advertised with [`CAPABILITY`] by a daemon whose activity also carries the wake-to-first-echo marks
/// (`last_person_attach_at_ms`, `echo_input_at_ms`, `echo_at_ms`): the Cloud agent's resume timing
/// (cmux-host `cloud/wake_echo.rs`) reads them only from a daemon that advertises this. An older daemon
/// sends neither the capability nor the fields, and the agent's wake event then names no attach or echo.
pub(crate) const ECHO_CAPABILITY: &str = "vm-activity-echo-v1";

impl ActivitySubscriber for MessageWriter {
    fn is_open(&self) -> bool {
        MessageWriter::is_open(self)
    }

    fn send_event(&self, event: &Value) -> std::io::Result<()> {
        self.send_control(event)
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
