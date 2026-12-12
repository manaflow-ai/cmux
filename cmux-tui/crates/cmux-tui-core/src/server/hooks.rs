//! This layer's half of the mux (RFD 0174 slice 5, step 4): the table of calls that code outside
//! `server` makes into it, read through `crate::server_hooks::server_hooks` and installed at
//! daemon start by [`install_hooks`].

use std::sync::Arc;

use super::ClientRegistry;
use crate::clients_port::ClientsPort;
use crate::mux::Mux;
use crate::server::MuxClientRegistryExt as _;
#[cfg(unix)]
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
use crate::server::cmd_sizing::MuxCmdSizingExt;
use crate::server::feed_client_ops::MuxFeedClientOpsExt;
use crate::server::remote_relay::MuxRemoteRelayExt;
#[cfg(unix)]
use crate::server::{MuxAcpPromptExt, MuxChatMarksExt, MuxSessionWorkspaceExt};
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
        #[cfg(unix)]
        acp_chat_mark_read: Mux::acp_chat_mark_read,
        #[cfg(unix)]
        acp_chat_pin: Mux::acp_chat_pin,
        acp_prompt_message: Mux::acp_prompt_message,
        acp_prompt_diff_comments: Mux::acp_prompt_diff_comments,
        acp_withdraw_message: Mux::acp_withdraw_message,
        acp_session_workspace_keys: Mux::acp_session_workspace_keys,
        #[cfg(unix)]
        conversation_principal: Mux::conversation_principal,
        is_this_mac_connection: Mux::is_this_mac_connection,
        #[cfg(unix)]
        set_acpmux_socket: Mux::set_acpmux_socket,
        feed_github_push_live,
        shutdown_feed_client: Mux::shutdown_feed_client,
        clipboard_read,
        listener_handed: super::listener_handed::listener_handed,
        listener_handover_cancelled: super::listener_handed::listener_handover_cancelled,
        open_app_terminal_attach:
            super::resource_attach::app_terminal_attach::open_app_terminal_attach,
        #[cfg(test)]
        static_capabilities: super::static_capabilities,
        #[cfg(all(test, unix))]
        endpoint_harness_capabilities: &super::agent_session_attach::ENDPOINT_HARNESS_CAPABILITIES,
        #[cfg(test)]
        serve_session_socket_for_test,
    }
}

/// Installs this layer's table (`crate::server_hooks::install`). The daemon binary calls it
/// first thing in `main`, before any mux is built; true when this call set it.
pub fn install_hooks() -> bool {
    crate::server_hooks::install(hooks())
}

fn clipboard_read(mux: &Mux, signal: crate::clipboard_read_signal::HostSignal) {
    mux.control_clients().clipboard_reads.handle(signal);
}

#[cfg(test)]
fn serve_session_socket_for_test(
    session: &str,
    path: std::path::PathBuf,
    mux: Arc<Mux>,
) -> anyhow::Result<Box<dyn std::any::Any>> {
    let pending = super::bind_session_socket(session, Some(path))?.serve_restoring()?;
    Ok(Box::new(pending.attach(mux)))
}

fn feed_github_push_live(mux: &Arc<Mux>) -> bool {
    mux.feed_client().github_push_live()
}

fn new_clients(
    input_lane: Arc<crate::rds_switch::InputLaneSwitch>,
    apps: Arc<crate::apps::AppsSlot>,
    scripts: Arc<crate::scripts::ScriptsSlot>,
) -> Arc<dyn ClientsPort> {
    Arc::new(ClientRegistry::new(input_lane, apps, scripts))
}
