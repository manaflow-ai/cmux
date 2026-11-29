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

#[cfg(unix)]
use std::collections::HashSet;
use std::path::Path;
use std::sync::{Arc, OnceLock};
#[cfg(unix)]
use std::time::Duration;

use crate::clients_port::ClientsPort;
use crate::computer_use_host::PendingAsk;
use crate::mux::Mux;

/// The connection layer's half of the mux. Each field is the `server` function of the same name.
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
}

static HOOKS: OnceLock<ServerHooks> = OnceLock::new();

/// The connection layer's table.
pub(crate) fn server_hooks() -> &'static ServerHooks {
    HOOKS.get_or_init(crate::server::hooks)
}
