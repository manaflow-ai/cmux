//! The calls the mux makes into the daemon's connection layer (`cmux-tui-core-server`), as one
//! table of plain fn pointers (RFD 0174 slice 5, step 5c). Code in `cmux-tui-core` names
//! [`server_hooks`], never `cmux-tui-core-server`; `cmux-tui-core-server` fills the table and
//! installs it through [`install`].
//!
//! None of these is on a per-key or per-frame path: building the connection table once per mux,
//! chat-share bookkeeping when an agent chat starts or ends, a computer-use ask, the chat
//! reaper's list, opening an app's terminal attach stream, and removing the socket at exit. Each
//! is one load of a `OnceLock` and one indirect call.

use std::collections::HashMap;
#[cfg(unix)]
use std::collections::HashSet;
use std::path::Path;
#[cfg(unix)]
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
#[cfg(unix)]
use std::time::Duration;

use serde_json::Value;

#[cfg(unix)]
use crate::chat_mark_error::ChatMarkError;
use crate::clients_port::ClientsPort;
use crate::clipboard_read_signal::HostSignal;
use crate::computer_use_host::PendingAsk;
use crate::mux::Mux;
use crate::mux::agent_message_pump::Handover;
use crate::state::agent_message_unsend::{WithdrawError, Withdrawn};

/// The connection layer's half of the mux. Each field is the `cmux-tui-core-server` function of
/// the same name.
#[allow(clippy::type_complexity, reason = "each hook's signature is the server function's")]
pub struct ServerHooks {
    /// The mux's connection table (`ClientRegistry::new`), built once per mux. Takes the
    /// mux's stage S1 switch and its apps and scripts slots.
    pub new_clients: fn(
        Arc<crate::rds_switch::InputLaneSwitch>,
        Arc<crate::apps::AppsSlot>,
        Arc<crate::scripts::ScriptsSlot>,
    ) -> Arc<dyn ClientsPort>,
    /// The chat shares open now (`open_chat_shares`).
    #[cfg(unix)]
    pub open_chat_shares: fn(&Mux) -> HashSet<String>,
    /// Closes the session's chat shares (`close_chat_shares`).
    #[cfg(unix)]
    pub close_chat_shares: fn(&Mux, &str),
    /// Closes the session's shares opened since `before` (`close_listed_chat_shares`).
    #[cfg(unix)]
    pub close_listed_chat_shares: fn(&Mux, &str, &HashSet<String>),
    /// Closes shares opened since `before` that are not `listed`
    /// (`close_unlisted_chat_shares`).
    #[cfg(unix)]
    pub close_unlisted_chat_shares: fn(&Mux, &HashSet<String>, &HashSet<String>),
    /// Sends a computer-use ask to the app, true when one took it
    /// (`computer_use_command::route_ask`).
    pub route_computer_use_ask: fn(&Arc<Mux>, &PendingAsk) -> bool,
    /// This machine's chats from the acpmux at a socket, within a bound (`machine_chats`).
    #[cfg(unix)]
    pub machine_chats: fn(&Path, Duration) -> cmux_projection::reap::Chats,
    /// Removes the daemon's socket file on a clean exit (`cleanup`).
    pub cleanup: fn(&Path),
    /// Clears a chat's unread mark through acpmux (`acp_chat_mark_read`).
    #[cfg(unix)]
    pub acp_chat_mark_read: fn(&Mux, &str) -> Result<(), ChatMarkError>,
    /// Pins or unpins a chat through acpmux (`acp_chat_pin`).
    #[cfg(unix)]
    pub acp_chat_pin: fn(&Mux, &str, bool) -> Result<(), ChatMarkError>,
    /// Hands an agent message to its acpmux recipient (`acp_prompt_message`; off unix the
    /// mux's own stub, which hands nothing over).
    pub acp_prompt_message: fn(&Mux, &Value, &str) -> Handover,
    /// Hands a diff-comments review to a session this daemon owns
    /// (`acp_prompt_diff_comments`; off unix the mux's stub).
    pub acp_prompt_diff_comments: fn(&Mux, &str, &str, String, Value) -> Handover,
    /// Withdraws a handed-over message (`acp_withdraw_message`; off unix the mux's stub).
    pub acp_withdraw_message: fn(&Mux, &str, &str) -> Result<Withdrawn, WithdrawError>,
    /// The workspace key each acpmux session runs in (`acp_session_workspace_keys`; off
    /// unix the mux's stub, which knows none).
    pub acp_session_workspace_keys: fn(&Mux, &[String]) -> HashMap<String, Option<String>>,
    /// A connection's conversation principal (`conversation_principal`).
    #[cfg(unix)]
    pub conversation_principal: fn(&Mux, u64) -> String,
    /// Whether a connection is this Mac's own (`is_this_mac_connection`).
    pub is_this_mac_connection: fn(&Mux, u64) -> bool,
    /// Sets this machine's acpmux socket (`set_acpmux_socket`).
    #[cfg(unix)]
    pub set_acpmux_socket: fn(&Mux, Option<PathBuf>),
    /// Whether the Cloud pushes GitHub changes on the feed socket now
    /// (`feed_client().github_push_live()`).
    pub feed_github_push_live: fn(&Arc<Mux>) -> bool,
    /// Stops the feed client's threads (`shutdown_feed_client`).
    pub shutdown_feed_client: fn(&Mux),
    /// Hands a terminal host's clipboard read, or its cancel, to the daemon's broker, which
    /// decides who may answer (`clipboard_read::ClipboardReads::handle`). Once per read.
    pub clipboard_read: fn(&Mux, HostSignal),
    /// Opens an app extension's watching `terminal.attach` stream
    /// (`resource_attach::app_terminal_attach::open_app_terminal_attach`).
    #[cfg(unix)]
    pub open_app_terminal_attach:
        fn(&Arc<Mux>, &str, Value, crate::apps::streams::AppStreamSink) -> Result<Value, Value>,
}

static HOOKS: OnceLock<ServerHooks> = OnceLock::new();

/// Sets the connection layer's table. The daemon binary (and `cmux-tui-core-server` entry points)
/// call it through `cmux_tui_core_server::hooks::install_hooks`; the first table set stays, so a
/// second call changes nothing and returns false.
pub fn install(hooks: ServerHooks) -> bool {
    HOOKS.set(hooks).is_ok()
}

/// The installed table, or `None` if `cmux-tui-core-server` has not installed one yet.
pub(crate) fn installed() -> Option<&'static ServerHooks> {
    HOOKS.get()
}

/// The connection layer's table: the installed one, else safe no-op stubs (for pure `cmux-tui-core`
/// unit tests without `cmux-tui-core-server`). Never locks in the stub table, so a later
/// [`install`] still takes effect.
pub(crate) fn server_hooks() -> &'static ServerHooks {
    HOOKS.get().unwrap_or(&STUB_HOOKS)
}

static STUB_HOOKS: ServerHooks = ServerHooks {
    new_clients: stub_new_clients,
    #[cfg(unix)]
    open_chat_shares: |_| HashSet::new(),
    #[cfg(unix)]
    close_chat_shares: |_, _| {},
    #[cfg(unix)]
    close_listed_chat_shares: |_, _, _| {},
    #[cfg(unix)]
    close_unlisted_chat_shares: |_, _, _| {},
    route_computer_use_ask: |_, _| false,
    #[cfg(unix)]
    machine_chats: |_, _| cmux_projection::reap::Chats { rows: Vec::new(), complete: false },
    cleanup: |path| {
        let _ = std::fs::remove_file(path);
    },
    #[cfg(unix)]
    acp_chat_mark_read: |_, _| Err(ChatMarkError::Unavailable("server hooks not installed".into())),
    #[cfg(unix)]
    acp_chat_pin: |_, _, _| Err(ChatMarkError::Unavailable("server hooks not installed".into())),
    acp_prompt_message: |_, _, _| Handover::Unreachable,
    acp_prompt_diff_comments: |_, _, _, _, _| Handover::Unreachable,
    acp_withdraw_message: |_, _, _| Err(WithdrawError::Unavailable),
    acp_session_workspace_keys: |_, sessions| {
        sessions.iter().map(|s| (s.clone(), None)).collect()
    },
    #[cfg(unix)]
    conversation_principal: |_, _| String::new(),
    is_this_mac_connection: |_, _| false,
    #[cfg(unix)]
    set_acpmux_socket: |_, _| {},
    feed_github_push_live: |_| false,
    shutdown_feed_client: |_| {},
    clipboard_read: |_, signal| {
        if let HostSignal::Request(read) = signal {
            let _ = (read.complete)(None);
        }
    },
    #[cfg(unix)]
    open_app_terminal_attach: |_, _, _, _| {
        Err(serde_json::json!({
            "code": "operation.unavailable",
            "message": "server hooks not installed",
            "retryable": false,
        }))
    },
};

fn stub_new_clients(
    _input_lane: Arc<crate::rds_switch::InputLaneSwitch>,
    _apps: Arc<crate::apps::AppsSlot>,
    _scripts: Arc<crate::scripts::ScriptsSlot>,
) -> Arc<dyn ClientsPort> {
    crate::clients_port::stub_clients_port()
}
