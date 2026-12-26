//! Caller authorization gates for `_acpmux/connections/*` RPCs.

use super::super::{Conn, Origin};
use crate::rpc::{RpcError, method};

/// Whether this method reads a token or runs a person-only credential capture flow.
/// These require a connection that proved the person (`hub/person.rs`), the Mac app's person line.
/// An agent runs as the user and reaches the same socket, with a proven caller session, a wrong
/// token, or nothing at all, so anything short of the person proof is refused (`requests.rs`).
///
/// Methods intentionally kept outside `reads_token`:
/// - `chatgpt.{begin,wait,cancel}` and `claude_token.add`: also called by the local owner-terminal
///   CLI (`cmux cloud connect chatgpt|claude`), which does not hold the app's in-memory person
///   key; these are gated by [`blocks_agent`] instead so agents are refused while owner-terminal
///   CLI and the app's person line both work.
/// - `chatgpt.import`: CI-only, hard-disabled in production unless the daemon's own startup
///   environment sets `ACPMUX_CI_CHATGPT_IMPORT=1`, and invoked directly by CI harnesses without a
///   person key.
pub(crate) fn reads_token(m: &str) -> bool {
    matches!(
        m,
        method::MUX_CONNECTIONS_CREDENTIAL
            | method::MUX_CONNECTIONS_SUBSCRIPTION_BEGIN
            | method::MUX_CONNECTIONS_SUBSCRIPTION_WAIT
            | method::MUX_CONNECTIONS_SUBSCRIPTION_CANCEL
            | method::MUX_CONNECTIONS_CHATGPT_TOKEN
            | method::MUX_CONNECTIONS_CHATGPT_DEVICE_BEGIN
            | method::MUX_CONNECTIONS_CHATGPT_DEVICE_WAIT
            | method::MUX_CONNECTIONS_CHATGPT_DEVICE_CANCEL
            | method::MUX_CONNECTIONS_CLAUDE_TOKEN_BEGIN
            | method::MUX_CONNECTIONS_CLAUDE_TOKEN_WAIT
            | method::MUX_CONNECTIONS_CLAUDE_TOKEN_CODE
            | method::MUX_CONNECTIONS_CLAUDE_TOKEN_CANCEL
    )
}

/// Whether this method runs a browser credential capture flow or registers a Claude token
/// reference that the owner's local terminal CLI (`cmux cloud connect`) also calls.
/// Refused from non-local origins and from any agent-side local caller (`conn.agent_side()`),
/// while allowing the proved person (`AcpmuxPersonLine`) and the owner's local terminal CLI.
pub(crate) fn blocks_agent(m: &str) -> bool {
    matches!(
        m,
        method::MUX_CONNECTIONS_CHATGPT_BEGIN
            | method::MUX_CONNECTIONS_CHATGPT_WAIT
            | method::MUX_CONNECTIONS_CHATGPT_CANCEL
            | method::MUX_CONNECTIONS_CLAUDE_TOKEN_ADD
    )
}

/// Enforces `reads_token` and `blocks_agent` before dispatching any `_acpmux/connections/*` RPC.
pub(crate) fn check_access(m: &str, conn: &Conn) -> Result<(), RpcError> {
    if reads_token(m) && !conn.is_person() {
        return Err(conn.person_only("reading a connection's token"));
    }
    if blocks_agent(m) && !conn.is_person() && (conn.origin != Origin::Local || conn.agent_side()) {
        return Err(conn.person_only("connecting a model account"));
    }
    Ok(())
}
