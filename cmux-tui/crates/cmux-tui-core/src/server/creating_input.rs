//! The server side of `terminal-input-while-creating-v1` (cx-wb5.78, `mux::creating_input`):
//! creations register their caller-minted terminal id when the daemon receives them and end it
//! after their commit; `send {terminal_id}` writes to the terminal or queues for a creating one;
//! `cancel-creating-input` (`creating-input-cancel-v1`) drops the queue of a creation for the
//! connection that sent it.

use super::*;
use crate::mux::creating_input::{TerminalInputTarget, UnclaimedNotice};
// The server's test build already brings the trait into scope through `super::*`.
#[cfg(not(test))]
use base64::Engine as _;

/// `terminal-input-while-creating-v1`.
pub(super) const TERMINAL_INPUT_WHILE_CREATING_CAPABILITY: &str =
    "terminal-input-while-creating-v1";

/// `creating-input-cancel-v1`: the `cancel-creating-input` command.
pub(super) const CREATING_INPUT_CANCEL_CAPABILITY: &str = "creating-input-cancel-v1";

/// `cancel-creating-input`: the person closed a pane that is still starting, so the connection
/// that sent its creation drops the input queued for the new terminal and has the id refuse more
/// ([`Mux::cancel_creating_input`]). The creation is not stopped; its creator closes the terminal
/// when the reply names it. `cancelled` is false, and nothing changes, when the caller did not
/// send a creation of the id that is still in flight.
pub(super) fn cancel(mux: &Mux, client: u64, terminal_id: &str) -> anyhow::Result<Value> {
    let terminal_id = crate::terminal_host::TerminalId::from_hex(terminal_id)
        .ok_or_else(|| anyhow::anyhow!("bad request: terminal_id must be 32 hex digits"))?
        .to_hex();
    Ok(json!({"cancelled": mux.cancel_creating_input(&terminal_id, client)}))
}

impl Command {
    /// The caller-minted host terminal id of a pane or tab creation, normalized to lowercase hex.
    pub(super) fn created_terminal_id(&self) -> Option<String> {
        let id = match self {
            Self::NewTab(params) => params.terminal_id(),
            Self::NewPane { terminal_id, .. } => terminal_id.as_deref(),
            Self::Split(params) => params.terminal_id(),
            Self::NewPaneRight(params) => params.terminal_id(),
            _ => None,
        }?;
        crate::terminal_host::TerminalId::from_hex(id).map(|id| id.to_hex())
    }
}

/// `send {terminal_id}`: write to the live terminal, or queue for a creating one. The connection's own
/// event queue gets a `terminal-input-unclaimed` notice if queued bytes are given back.
#[allow(clippy::too_many_arguments)] // the `send` command's fields, plus the connection
pub(super) fn send_to_terminal(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
    terminal_id: &str,
    text: Option<String>,
    bytes: Option<String>,
    paste: bool,
    input_id: Option<String>,
) -> anyhow::Result<Value> {
    let terminal_id = crate::terminal_host::TerminalId::from_hex(terminal_id)
        .ok_or_else(|| anyhow::anyhow!("bad request: terminal_id must be 32 hex digits"))?
        .to_hex();
    let mut payload = text.unwrap_or_default().into_bytes();
    if let Some(b64) = bytes {
        payload.extend(base64::engine::general_purpose::STANDARD.decode(b64)?);
    }
    if payload.is_empty() && input_id.is_none() {
        // Nothing to write, but the id must still name a live or creating terminal.
        anyhow::ensure!(
            mux.knows_terminal_input_target(&terminal_id),
            "unknown terminal {terminal_id}"
        );
        return Ok(json!({}));
    }
    let notice_writer = writer.clone();
    let notice: UnclaimedNotice = Arc::new(move |terminal_id: &str, bytes: &[u8], reason: &str| {
        let _ = notice_writer.send_control(&json!({
            "event": "terminal-input-unclaimed",
            "terminal_id": terminal_id,
            "bytes_base64": base64::engine::general_purpose::STANDARD.encode(bytes),
            "reason": reason,
        }));
    });
    let target = mux.write_terminal_input_with_id(
        &terminal_id,
        client,
        &payload,
        paste,
        input_id.as_deref(),
        notice,
    )?;
    Ok(match target {
        TerminalInputTarget::Queued => json!({"queued": true}),
        TerminalInputTarget::Duplicate => json!({"duplicate": true}),
        TerminalInputTarget::Written => json!({}),
    })
}
