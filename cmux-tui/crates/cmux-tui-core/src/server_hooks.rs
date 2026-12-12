//! The calls the mux makes into the daemon's connection layer (`server`), as one table of plain
//! fn pointers (RFD 0174 slice 5, step 4). Code outside `server` names [`server_hooks`], never
//! `crate::server`; `server` fills the table (`server::hooks`).
//!
//! The daemon binary sets the table at start through [`install`] (step 5b). Step 5c moves
//! `server` into its own crate; then [`default_hooks`], the one place outside `server` that
//! names it, goes.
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
#[cfg(any(unix, test))]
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

/// The connection layer's half of the mux. Each field is the `server` function of the same name.
#[allow(clippy::type_complexity, reason = "each hook's signature is the server function's")]
pub(crate) struct ServerHooks {
    /// The mux's connection table (`server::ClientRegistry::new`), built once per mux. Takes the
    /// mux's stage S1 switch and its apps and scripts slots.
    pub(crate) new_clients: fn(
        Arc<crate::rds_switch::InputLaneSwitch>,
        Arc<crate::apps::AppsSlot>,
        Arc<crate::scripts::ScriptsSlot>,
    ) -> Arc<dyn ClientsPort>,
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
    /// (`Mux::acp_prompt_diff_comments`; off unix the mux's stub). The first argument names the
    /// paired phone whose daemon lane sent the review, if one did.
    pub(crate) acp_prompt_diff_comments:
        fn(&Mux, Option<&str>, &str, &str, String, Value) -> Handover,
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
    /// Hands a terminal host's clipboard read, or its cancel, to the daemon's broker, which
    /// decides who may answer (`server::clipboard_read::ClipboardReads::handle`). Once per read.
    pub(crate) clipboard_read: fn(&Mux, HostSignal),
    /// Whether this daemon handed its listener to a new owner, a warm takeover
    /// (`server::listener_handed::listener_handed`). Once, at shutdown.
    pub(crate) listener_handed: fn(&Mux) -> bool,
    /// A pending listener hand-off was released without a commit
    /// (`server::listener_handed::listener_handover_cancelled`). Once per cancelled hand-off.
    pub(crate) listener_handover_cancelled: fn(&Mux),
    /// Opens an app's `terminal.attach` stream
    /// (`server::resource_attach::app_terminal_attach::open_app_terminal_attach`). Once per attach.
    pub(crate) open_app_terminal_attach:
        fn(&Arc<Mux>, &str, Value, crate::apps::AppStreamSink) -> Result<Value, Value>,

    // Tests outside `server` (step 5b): the daemon facts they compare against.
    /// The capabilities every daemon advertises (`server::static_capabilities`).
    #[cfg(test)]
    pub(crate) static_capabilities: fn() -> Vec<&'static str>,
    /// Each endpoint harness and its capability
    /// (`server::agent_session_attach::ENDPOINT_HARNESS_CAPABILITIES`).
    #[cfg(all(test, unix))]
    pub(crate) endpoint_harness_capabilities: &'static [(&'static str, &'static str)],
    /// Binds `session`'s socket at `path` and serves `mux` on it, restoring; the returned guard
    /// stops it when dropped (`server::bind_session_socket`, `serve_restoring`, `attach`).
    #[cfg(test)]
    pub(crate) serve_session_socket_for_test:
        fn(&str, PathBuf, Arc<Mux>) -> anyhow::Result<Box<dyn std::any::Any>>,
}

static HOOKS: OnceLock<ServerHooks> = OnceLock::new();

/// Sets the connection layer's table. The daemon binary calls it first thing
/// (`cmux_tui_core::server::hooks::install_hooks`, from `cmux-tui`'s `main`), before it builds a mux;
/// the first table set stays, so a second call changes nothing and returns false.
pub(crate) fn install(hooks: ServerHooks) -> bool {
    HOOKS.set(hooks).is_ok()
}

/// The connection layer's table: the installed one, else [`default_hooks`].
pub(crate) fn server_hooks() -> &'static ServerHooks {
    HOOKS.get_or_init(default_hooks)
}

/// The table for a mux built with nothing installed: this crate's tests and the integration
/// tests under `tests/`, which build muxes without the daemon's `main`. The one place outside
/// `server` that names it; step 5c, `server` in its own crate, replaces it with that crate's
/// install in those tests.
fn default_hooks() -> ServerHooks {
    crate::server::hooks()
}
