//! The calls the mux makes into the daemon's connection layer (`server`), as one table of plain
//! fn pointers (RFD 0174 slice 5, step 4). Code outside `server` names [`server_hooks`], never
//! `crate::server`; `server` fills the table (`server::hooks`).
//!
//! Step 5 moves `server` into its own crate; that crate then sets [`HOOKS`] at start, and
//! [`server_hooks`]'s default below, the one place outside `server` that names it, goes.
//!
//! None of these is on a per-key or per-frame path: building the connection table once per mux,
//! chat-share bookkeeping when an agent chat starts or ends, a computer-use ask, the chat
//! reaper's list, and removing the socket at exit. Each is one load of an initialized `OnceLock`
//! and one indirect call.
//!
//! Step 5a adds the `Mux` methods that `server` defines and code outside it called: the acpmux
//! calls (a chat mark or pin, a message hand-over or withdraw, a session's workspace key), a
//! connection's principal and whether it is this Mac, the acpmux socket, and the feed client.
//! These run per message, per chat action, per sizing decision or once per daemon, never per
//! key or frame. `server`'s own code still calls them as methods.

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
use crate::computer_use_host::PendingAsk;
use crate::mux::Mux;
use crate::mux::agent_message_pump::Handover;
use crate::state::agent_message_unsend::{WithdrawError, Withdrawn};

/// Builds a mux's connection table from its stage S1 switch and its apps and scripts slots.
pub(crate) type NewClients = fn(
    Arc<crate::rds_switch::InputLaneSwitch>,
    Arc<crate::apps::AppsSlot>,
    Arc<crate::scripts::ScriptsSlot>,
) -> Arc<dyn ClientsPort>;

/// The connection layer's half of the mux. Each field is the `server` function of the same name.
pub(crate) struct ServerHooks {
    /// The mux's connection table (`server::ClientRegistry::new`), built once per mux. Takes the
    /// mux's stage S1 switch and its apps and scripts slots.
    pub(crate) new_clients: NewClients,
    /// The chat shares open now (`server::open_chat_shares`).
    #[cfg(unix)]
    pub(crate) open_chat_shares: fn(&Mux) -> HashSet<String>,
    /// Closes the session's chat shares (`server::close_chat_shares`).
    #[cfg(unix)]
    pub(crate) close_chat_shares: fn(&Mux, &str),
    /// Closes the session's shares opened since `before` (`server::close_listed_chat_shares`).
    #[cfg(unix)]
    pub(crate) close_listed_chat_shares: fn(&Mux, &str, &HashSet<String>),
    /// Closes shares opened since `before` that are not `listed`
    /// (`server::close_unlisted_chat_shares`).
    #[cfg(unix)]
    pub(crate) close_unlisted_chat_shares: fn(&Mux, &HashSet<String>, &HashSet<String>),
    /// Sends a computer-use ask to the app, true when one took it
    /// (`server::computer_use_command::route_ask`).
    pub(crate) route_computer_use_ask: fn(&Arc<Mux>, &PendingAsk) -> bool,
    /// This machine's chats from the acpmux at a socket, within a bound (`server::machine_chats`).
    #[cfg(unix)]
    pub(crate) machine_chats: fn(&Path, Duration) -> cmux_projection::reap::Chats,
    /// Removes the daemon's socket file on a clean exit (`server::cleanup`).
    pub(crate) cleanup: fn(&Path),
    /// Clears a chat's unread mark through acpmux (`Mux::acp_chat_mark_read`).
    #[cfg(unix)]
    pub(crate) acp_chat_mark_read: fn(&Mux, &str) -> Result<(), ChatMarkError>,
    /// Pins or unpins a chat through acpmux (`Mux::acp_chat_pin`).
    #[cfg(unix)]
    pub(crate) acp_chat_pin: fn(&Mux, &str, bool) -> Result<(), ChatMarkError>,
    /// Hands an agent message to its acpmux recipient (`Mux::acp_prompt_message`; off unix the
    /// mux's own stub, which hands nothing over).
    pub(crate) acp_prompt_message: fn(&Mux, &Value, &str) -> Handover,
    /// Hands a diff-comments review to a session this daemon owns
    /// (`Mux::acp_prompt_diff_comments`; off unix the mux's stub).
    pub(crate) acp_prompt_diff_comments: fn(&Mux, &str, &str, String, Value) -> Handover,
    /// Withdraws a handed-over message (`Mux::acp_withdraw_message`; off unix the mux's stub).
    pub(crate) acp_withdraw_message: fn(&Mux, &str, &str) -> Result<Withdrawn, WithdrawError>,
    /// The workspace key each acpmux session runs in (`Mux::acp_session_workspace_keys`; off
    /// unix the mux's stub, which knows none).
    pub(crate) acp_session_workspace_keys: fn(&Mux, &[String]) -> HashMap<String, Option<String>>,
    /// A connection's conversation principal (`Mux::conversation_principal`).
    #[cfg(unix)]
    pub(crate) conversation_principal: fn(&Mux, u64) -> String,
    /// Whether a connection is this Mac's own (`Mux::is_this_mac_connection`).
    pub(crate) is_this_mac_connection: fn(&Mux, u64) -> bool,
    /// Sets this machine's acpmux socket (`Mux::set_acpmux_socket`).
    #[cfg(unix)]
    pub(crate) set_acpmux_socket: fn(&Mux, Option<PathBuf>),
    /// Whether the Cloud pushes GitHub changes on the feed socket now
    /// (`Mux::feed_client().github_push_live()`).
    pub(crate) feed_github_push_live: fn(&Arc<Mux>) -> bool,
    /// Stops the feed client's threads (`Mux::shutdown_feed_client`).
    pub(crate) shutdown_feed_client: fn(&Mux),
}

static HOOKS: OnceLock<ServerHooks> = OnceLock::new();

/// The connection layer's table.
pub(crate) fn server_hooks() -> &'static ServerHooks {
    HOOKS.get_or_init(crate::server::hooks)
}
