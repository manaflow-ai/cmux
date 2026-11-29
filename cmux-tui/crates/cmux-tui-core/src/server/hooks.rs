//! This layer's half of the mux (RFD 0174 slice 5, step 4): the table of calls that code outside
//! `server` makes into it, read through `crate::server_hooks::server_hooks`.

use std::sync::Arc;

use super::ClientRegistry;
use crate::clients_port::ClientsPort;
use crate::server_hooks::ServerHooks;

pub(crate) fn hooks() -> ServerHooks {
    ServerHooks {
        new_clients,
        #[cfg(unix)]
        open_chat_shares: super::open_chat_shares,
        #[cfg(unix)]
        close_chat_shares: super::close_chat_shares,
        #[cfg(unix)]
        close_listed_chat_shares: super::close_listed_chat_shares,
        #[cfg(unix)]
        close_unlisted_chat_shares: super::close_unlisted_chat_shares,
        route_computer_use_ask: super::computer_use_command::route_ask,
        #[cfg(unix)]
        machine_chats: super::machine_chats,
        cleanup: super::cleanup,
    }
}

fn new_clients(
    input_lane: Arc<crate::rds_switch::InputLaneSwitch>,
    apps: Arc<crate::apps::AppsSlot>,
    scripts: Arc<crate::scripts::ScriptsSlot>,
) -> Arc<dyn ClientsPort> {
    Arc::new(ClientRegistry::new(input_lane, apps, scripts))
}
