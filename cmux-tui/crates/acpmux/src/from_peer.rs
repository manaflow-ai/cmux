//! A chat a client read from another machine and sends here: `session move --from HOST` and
//! `session move --from-snapshot` (`cli/run/transfer.rs`, `session_move_snapshot.rs`). Its file is
//! that machine's word, so the receive guards it (`hub/transfer_guard.rs` `Guard::from_peer`):
//! it asks, and runs nothing until the person continues it.

use serde_json::Value;

/// `_acpmux/transfer_receive {fromPeer: true}`: the client read the chat from another machine
/// (`session move --from HOST`, `--from-snapshot`), which nothing over ssh proves is one of the
/// person's own Macs. The answer says `fromPeer: true`, so a client knows it was heard.
pub const FROM_PEER: &str = "fromPeer";

/// Why a client ends a move whose target did not hear [`FROM_PEER`].
pub const FROM_PEER_UNHEARD: &str = "the target's acpmux cannot hold a chat read from \
     another machine until the person continues it: update acpmux there";

/// Whether the answer to a receive says the target takes the chat as another machine's word. An
/// older one ignores the ask, and would run the chat as its file says.
pub fn heard_from_peer(receive: &Value) -> bool {
    receive.get(FROM_PEER) == Some(&Value::Bool(true))
}
