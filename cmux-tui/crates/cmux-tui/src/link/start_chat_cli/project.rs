//! Project identity is independent of workspace, transport, branch and send.
//! Implementation lives in `cmux_tui_link_sync::project_id` so `cmux link memory`
//! shares the exact same key derivation without depending back on `cmux-tui`.

#[cfg(test)]
pub(super) use cmux_tui_link_sync::project_id::remote_key;
pub(super) use cmux_tui_link_sync::project_id::{folder_key, normalize_key};
