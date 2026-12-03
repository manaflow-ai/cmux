/// One `_acpmux/message` copy in a journal: its message id, plus for a sender's copy the chat
/// that received it and the peer holding that chat.
pub(super) fn message_key(id: &str, target: Option<&str>, peer: Option<&str>) -> String {
    match (target, peer) {
        (None, _) => id.to_owned(),
        (Some(target), None) => format!("{target}\0{id}"),
        (Some(target), Some(peer)) => format!("{peer}\u{1}{target}\0{id}"),
    }
}
