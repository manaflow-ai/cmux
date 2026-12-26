//! Part of `rpc.rs`: key names in `_meta.acpmux` and in a prompt's acceptance.

/// `_meta.acpmux` key: this call waits for the reply and gives it to its caller, so a lane's
/// report of the turn does not reach the same session again.
pub(crate) const READS_REPLY_META: &str = "readsReply";

/// `_meta.acpmux` key of a `session/prompt`: how long, in ms, its caller still waits for the
/// reply (`acpmux run --timeout`). A prompt for a chat on a peer whose link is down waits for the
/// link that long, not only `PROMPT_LINK_WAIT` (`server/peer_forward/link_wait.rs`
/// `brief_link_wait`).
pub(crate) const LINK_WAIT_MS_META: &str = "linkWaitMs";

/// On an acceptance: the receiver's inbox holds the message, and the idle receiver does not wake
/// for it.
pub(crate) const HELD_IN_INBOX: &str = "heldInInbox";
