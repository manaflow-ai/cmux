//! This layer's half of the mux (RFD 0174 slice 5, step 5c): the table of calls that
//! `cmux-tui-core` makes into `cmux-tui-core-server`, read through
//! `cmux_tui_core::server_hooks::server_hooks` and installed at daemon start (and on first
//! server entry) by [`install_hooks`].

use std::sync::Arc;

use super::ClientRegistry;
#[cfg(unix)]
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
#[cfg(unix)]
use crate::server::agent_session_attach::agent_session_link::MuxAgentSessionLinkExt;
#[cfg(unix)]
use crate::server::agent_session_attach::agent_session_link::agent_message_acpmux::MuxAgentMessageAcpmuxExt;
#[cfg(unix)]
use crate::server::agent_session_attach::agent_session_link::chat_marks::MuxChatMarksExt;
use crate::server::client_registry::port::MuxControlClientsExt;
use crate::server::cmd_sizing::MuxCmdSizingExt;
use crate::server::feed_client_ops::MuxFeedClientOpsExt;
use crate::server::remote_relay::MuxRemoteRelayExt;
use cmux_tui_core::clients_port::ClientsPort;
use cmux_tui_core::mux::Mux;
use cmux_tui_core::server_hooks::ServerHooks;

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
        #[cfg(unix)]
        acp_prompt_message: Mux::acp_prompt_message,
        #[cfg(not(unix))]
        acp_prompt_message: |mux, message, recipient| mux.acp_prompt_message(message, recipient),
        #[cfg(unix)]
        acp_prompt_diff_comments: Mux::acp_prompt_diff_comments,
        #[cfg(not(unix))]
        acp_prompt_diff_comments: |mux, session, prompt_id, text, meta| {
            mux.acp_prompt_diff_comments(session, prompt_id, text, meta)
        },
        #[cfg(unix)]
        acp_withdraw_message: Mux::acp_withdraw_message,
        #[cfg(not(unix))]
        acp_withdraw_message: |mux, session, message_id| {
            mux.acp_withdraw_message(session, message_id)
        },
        #[cfg(unix)]
        acp_session_workspace_keys: Mux::acp_session_workspace_keys,
        #[cfg(not(unix))]
        acp_session_workspace_keys: |mux, sessions| mux.acp_session_workspace_keys(sessions),
        #[cfg(unix)]
        conversation_principal: Mux::conversation_principal,
        is_this_mac_connection: Mux::is_this_mac_connection,
        #[cfg(unix)]
        set_acpmux_socket: Mux::set_acpmux_socket,
        feed_github_push_live,
        shutdown_feed_client: Mux::shutdown_feed_client,
        clipboard_read,
        #[cfg(unix)]
        open_app_terminal_attach: super::resource_attach::app_terminal_attach::open_app_terminal_attach,
    }
}

/// Installs this layer's table (`cmux_tui_core::server_hooks::install`). The daemon binary calls
/// it first thing in `main`, before any mux is built; true when this call set it.
pub fn install_hooks() -> bool {
    cmux_tui_core::server_hooks::install(hooks())
}

fn clipboard_read(mux: &Mux, signal: cmux_tui_core::clipboard_read_signal::HostSignal) {
    mux.control_clients().clipboard_reads.handle(signal);
}

fn feed_github_push_live(mux: &Arc<Mux>) -> bool {
    mux.feed_client().github_push_live()
}

fn new_clients(
    input_lane: Arc<cmux_tui_core::rds_switch::InputLaneSwitch>,
    apps: Arc<cmux_tui_core::apps::AppsSlot>,
    scripts: Arc<cmux_tui_core::scripts::ScriptsSlot>,
) -> Arc<dyn ClientsPort> {
    Arc::new(ClientRegistry::new(input_lane, apps, scripts))
}
