//! App supervisor (`apps-v1`), daemon terminal backend (`terminal_backend`),
//! feed client (`feed_client`), and leaf daemon helpers extracted from
//! `cmux-tui-core` to parallelize Rust workspace compilation.

#[allow(unused_imports)]
use cmux_pty::{OPEN_FILE_LIMIT_CEILING, raise_open_file_limit};
#[allow(unused_imports)]
use cmux_terminal_host_protocol::terminal_host_protocol;
#[allow(unused_imports)]
use cmux_tui_cloud_conversations as cloud_conversations;
#[allow(unused_imports)]
use cmux_tui_platform::platform;
#[allow(unused_imports)]
use cmux_tui_util::{backoff, machine_name, panic_free};

/// Surface identifier type shared with `cmux-tui-core`.
pub type SurfaceId = u64;

/// Local user identity for apps providers/relays (`conversation_store::LOCAL_USER`).
pub const LOCAL_USER: &str = "user_local";

/// Resource protocol identifier (`resource::PROTOCOL`).
pub const PROTOCOL: &str = "cmux.protocol/2";

/// Zero-view session-host terminal created for an app's byte-backend terminal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackendTerminal {
    pub surface: SurfaceId,
    pub terminal_id: String,
}

pub mod apps;
pub mod feed_client;
pub mod first_party_dir;
pub mod input_signal;
pub mod json_bytes;
pub mod packed_catalogs;
pub mod release;
pub mod safe_mode_flag;
pub mod terminal_backend;
pub mod terminal_end;
