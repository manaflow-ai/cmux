//! Device chat folder naming (`hub/worktree_care/scratch.rs` re-exports these).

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
