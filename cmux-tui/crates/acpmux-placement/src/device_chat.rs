//! Device and session chat folder naming (`hub/worktree_care/scratch.rs` re-exports these).

/// A device chat's folder name below `~/chats` on a Cloud machine (`server/remote_guard.rs`
/// `peer_folder`): `device-<32 hex>`, new for every chat.
pub fn device_chat_name() -> String {
    format!("{DEVICE_CHAT}{}", uuid::Uuid::now_v7().simple())
}

const DEVICE_CHAT: &str = "device-";

/// Whether `name` is one `device_chat_name` makes.
pub fn is_device_chat_name(name: &str) -> bool {
    name.strip_prefix(DEVICE_CHAT)
        .is_some_and(|id| id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// The folder name below `~/chats` of a proven peer's chat that names neither a folder nor itself
/// (`server/remote_guard/start_folders.rs` `peer_scratch`): `session-<32 hex>`, new for every
/// chat, so it is a name only acpmux makes (`trust::get` takes the folder as acpmux's own).
pub fn session_chat_name() -> String {
    format!("{SESSION_CHAT}{}", uuid::Uuid::now_v7().simple())
}

const SESSION_CHAT: &str = "session-";

/// Whether `name` is one `session_chat_name` makes.
pub fn is_session_chat_name(name: &str) -> bool {
    name.strip_prefix(SESSION_CHAT)
        .is_some_and(|id| id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit()))
}
