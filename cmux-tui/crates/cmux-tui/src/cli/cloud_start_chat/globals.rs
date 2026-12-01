//! The globals a step is given, and a new machine's name (moved from cloud_start_chat.rs as is).

use super::super::GlobalArgs;

/// A new machine's name for [`super::Runner::fresh_name`] (also the Chief's `cloud_chat_start`, mcp/cloud_tools.rs).
pub(in crate::cli) fn fresh_machine_name() -> String {
    let id = uuid::Uuid::new_v4().simple().to_string();
    format!("chat-{}", &id[..12.min(id.len())])
}

/// The globals a step needs to reach the same app.
pub(in crate::cli) fn forwarded_globals(global: &GlobalArgs) -> Vec<String> {
    let mut words = Vec::new();
    if let Some(socket) = &global.app_socket {
        words.extend(["--app-socket".to_owned(), socket.display().to_string()]);
    }
    if let Some(socket) = &global.socket {
        words.extend(["--socket".to_owned(), socket.display().to_string()]);
    }
    words
}
