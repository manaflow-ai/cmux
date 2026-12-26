//! Client metadata, capability negotiation, and remote-device marking on
//! [`ClientRegistry`].

use super::super::CREATION_ATTEMPT_KEYS_CAPABILITY;
use super::super::CREATION_RECEIPTS_CAPABILITY;
use super::super::CREATION_SELECTOR_FALLBACKS_CAPABILITY;
use super::super::ClientIdentityWire;
use super::super::GUARDED_BROWSER_POINTER_CAPABILITY;
use super::super::HOST_GRID_VIEW_CAPABILITY;
use super::super::LOOPBACK_FORWARD_CAPABILITY;
use super::super::OPEN_DEVICE_KINDS_CAPABILITY;
use super::super::SHARED_SIZING_CAPABILITY;
use super::super::SIZING_VIEW_DETACH_CAPABILITY;
use super::super::TERMINAL_COLOR_OVERRIDES_CAPABILITY;
use super::super::TERMINAL_FRONTEND_SHELL_INTEGRATION_CAPABILITY;
use super::super::TERMINAL_PENDING_SEQUENCE_CAPABILITY;
use super::super::VIEW_ATTACHMENT_DETACH_CAPABILITY;
use super::super::VIEW_ATTACHMENT_LEASE_CAPABILITY;
#[cfg(unix)]
use super::super::agent_session_attach;
use super::super::conversation_tabs_wire;
use super::super::loopback_forward::REMOTE_EGRESS_CAPABILITY;
use super::{ClientRegistry, ClientTransport, clamp_client_label};
use crate::mux::ClientSizingIdentity;
use crate::panic_free::RecoverPoison;

/// `browser-runtime-v1` is negotiable only where the daemon has runtimes.
#[cfg(unix)]
fn browser_runtime_capability(capability: &str) -> bool {
    capability == super::super::BROWSER_RUNTIME_CAPABILITY
}

#[cfg(not(unix))]
fn browser_runtime_capability(_capability: &str) -> bool {
    false
}

/// An attached agent session's presence (`agent-session-presence`) and its shares' changes
/// (`agent-session-share-changed`), which only a unix host serves, as it alone attaches agent
/// sessions.
fn agent_session_presence(capability: &str) -> bool {
    #[cfg(unix)]
    {
        capability == agent_session_attach::AGENT_SESSION_PRESENCE_CAPABILITY
            || capability == agent_session_attach::AGENT_SESSION_SHARE_EVENTS_CAPABILITY
            // The app hears a Cloud chat's host calls (agent_session_host_call.rs). Unlisted, its
            // opt-in was dropped here and every call answered `host_call.no_app` (cmux#66086).
            || capability == agent_session_attach::AGENT_SESSION_HOST_CALL_CAPABILITY
    }
    #[cfg(not(unix))]
    {
        let _ = capability;
        false
    }
}

impl ClientRegistry {
    pub(in crate::server) fn set_info(
        &self,
        client: u64,
        name: Option<String>,
        kind: Option<String>,
        capabilities: Option<Vec<String>>,
    ) -> anyhow::Result<(Option<String>, Option<String>)> {
        self.set_info_with_remote(client, name, kind, capabilities, false)
    }

    pub(in crate::server) fn set_info_with_remote(
        &self,
        client: u64,
        name: Option<String>,
        kind: Option<String>,
        capabilities: Option<Vec<String>>,
        remote: bool,
    ) -> anyhow::Result<(Option<String>, Option<String>)> {
        let mut state = self.state.lock().recover_poison();
        if kind.as_deref() == Some("native-browser") && state.daemon_handoff.is_some() {
            anyhow::bail!("daemon handoff is already in progress");
        }
        let record = state
            .clients
            .get_mut(&client)
            .ok_or_else(|| anyhow::anyhow!("unknown client {client}"))?;
        if let Some(name) = name {
            record.name = Some(clamp_client_label(name));
        }
        if let Some(kind) = kind {
            // Opt-in usage patterns: which kinds of client connect (`cmux-next`, `cli`, ...).
            cmux_usage_patterns::count("client", &kind);
            record.kind = Some(clamp_client_label(kind));
        }
        let declaring_phone_carrier = matches!(record.transport, ClientTransport::Unix)
            && capabilities.as_deref().is_some_and(|list| {
                list.iter().any(|capability| capability == "cloud-mobile-chat-v1")
            });
        if remote || declaring_phone_carrier {
            record.remote_device = true;
            record.capabilities.remove(super::super::ATTACH_FRAMES_CAPABILITY);
        }
        if let Some(capabilities) = capabilities {
            let byte_clean = matches!(record.transport, ClientTransport::Unix)
                && record.native_vm_kind.is_none()
                && record.owner_phone.is_none()
                && !record.remote_device;
            record.capabilities.extend(capabilities.into_iter().filter(|capability| {
                (byte_clean && capability == super::super::ATTACH_FRAMES_CAPABILITY)
                    || capability == GUARDED_BROWSER_POINTER_CAPABILITY
                    || capability == VIEW_ATTACHMENT_LEASE_CAPABILITY
                    || capability == VIEW_ATTACHMENT_DETACH_CAPABILITY
                    || capability == SHARED_SIZING_CAPABILITY
                    || capability == SIZING_VIEW_DETACH_CAPABILITY
                    || capability == super::super::SIZE_LEASE_CAPABILITY
                    || capability == super::super::SIZE_LEASE_V2_CAPABILITY
                    || capability == HOST_GRID_VIEW_CAPABILITY
                    || capability == OPEN_DEVICE_KINDS_CAPABILITY
                    || capability == TERMINAL_COLOR_OVERRIDES_CAPABILITY
                    || capability == TERMINAL_PENDING_SEQUENCE_CAPABILITY
                    || capability == super::super::TERMINAL_RESUME_CAPABILITY
                    || capability == super::super::TERMINAL_RESUME_BOUNDED_CAPABILITY
                    // `output` at most once per frame (server/attach_output_coalesce.rs).
                    || capability == super::super::ATTACH_OUTPUT_COALESCE_CAPABILITY
                    // Agent CLI terminals as cell deltas (server/agent_cli_hybrid.rs).
                    || capability == super::super::AGENT_CLI_HYBRID_CAPABILITY
                    || capability == super::super::AGENT_CLI_HYBRID_LEAN_CAPABILITY
                    || capability == super::super::TERMINAL_SHELL_LINES_CAPABILITY
                    || capability == super::super::TERMINAL_FULL_SCREEN_FRAMES_CAPABILITY
                    || capability == super::super::ATTACH_REPLAY_HISTORY_WINDOW_CAPABILITY
                    || capability == CREATION_RECEIPTS_CAPABILITY
                    || capability == super::super::TERMINAL_PUBLIC_IDS_CAPABILITY
                    || capability == CREATION_ATTEMPT_KEYS_CAPABILITY
                    || capability == CREATION_SELECTOR_FALLBACKS_CAPABILITY
                    || capability == LOOPBACK_FORWARD_CAPABILITY
                    || capability == REMOTE_EGRESS_CAPABILITY
                    || browser_runtime_capability(capability)
                    || capability == TERMINAL_FRONTEND_SHELL_INTEGRATION_CAPABILITY
                    || conversation_tabs_wire::negotiable(capability)
                    || capability == super::super::conversations::CONVERSATION_DRAFT_EVENTS_CAPABILITY
                    || capability == super::super::SUBSCRIBE_SCROLL_ON_ATTACH_CAPABILITY
                    // Replays first on `subscribe` (server/cmd_subscribe.rs). Unlisted, a
                    // client's opt-in was dropped here and the replay never ran (hq#19373).
                    || capability == super::super::SCREEN_DEVICE_IDENTITY_CAPABILITY
                    || capability == super::super::AGENT_PRESENCE_REPLAY_CAPABILITY
                    || capability == super::super::TREE_SELECTION_DELTAS_CAPABILITY
                    // The sidebar document's changed rows on `subscribe` (server/sidebar_doc_follow.rs).
                    || capability == super::super::cmd_subscribe::SIDEBAR_DOC_DELTAS_CAPABILITY
                    // The personal rows' change set on `personal-changed` (server/personal_follow.rs).
                    || capability == super::super::cmd_subscribe::PERSONAL_DELTAS_CAPABILITY
                    || capability == super::super::FRONTEND_BROWSER_TABS_CAPABILITY
                    || (capability == super::super::conversation_runs::CONVERSATION_RUNS_CAPABILITY
                        || capability
                            == super::super::conversation_runs::CONVERSATION_RUN_ANSWERS_CAPABILITY)
                    || capability == super::super::conversation_live::CHIEF_LIVE_CAPABILITY
                    || capability == super::super::cloud_conversations::CLOUD_TYPING_CAPABILITY
                    || capability == super::super::cloud_conversations::CLOUD_PRESENCE_CAPABILITY
                    || agent_session_presence(capability)
                    // No placement restatement on `session.events`
                    // (state/placement_shift.rs).
                    || capability == crate::state::placement_shift::CAPABILITY
                    // `live` in the `session.events` cursors
                    // (server/session_event_stream.rs).
                    || capability == super::super::SESSION_LIVE_CURSOR_CAPABILITY
                    || capability == crate::state::sidebar_doc_store::CAPABILITY
                    || capability == super::super::participant_avatars::PARTICIPANT_AVATARS_CAPABILITY
                    || capability == super::super::chief_registry_resource::CHIEF_EVENTS_CAPABILITY
                    // `restart` on the daemon-shutdown notice (disconnect.rs).
                    || capability == super::super::DAEMON_SHUTDOWN_RESTART_CAPABILITY
                    || capability == "cloud-mobile-chat-v1"
                    // A paired phone's daemon lane, as the Mac's mobile host marks it
                    // (`AcpmuxSocket::for_client`): its agent verbs reach acpmux as the phone.
                    || capability == super::PHONE_LANE_CAPABILITY
                    // A signed-in browser's channel, as the machine's carrier marks it
                    // (server/web_carrier.rs): held to the hosted page's commands.
                    || capability == super::WEB_BROWSER_LANE_CAPABILITY
                    // A phone opens a link a program asks for (server/phone_link.rs).
                    || capability == super::super::phone_link::CAPABILITY
                    || capability == super::super::LIST_WORKSPACES_OMIT_EMPTY_CAPABILITY
                    || capability == super::super::LIST_WORKSPACES_SLIM_CAPABILITY
                    || capability == super::super::LIST_WORKSPACES_SLIM_V2_CAPABILITY
                    || capability == super::super::LIST_WORKSPACES_ROW_DIGEST_CAPABILITY
                    || capability == super::super::LIST_WORKSPACES_SNAPSHOT_CAPABILITY
            }));
            record.writer.negotiate_conversation_tabs(record.capabilities.iter());
            let declared =
                |name: &str| record.capabilities.iter().any(|capability| capability == name);
            record.writer.set_row_shape(
                if declared(super::super::LIST_WORKSPACES_SLIM_V2_CAPABILITY)
                    && declared(super::super::LIST_WORKSPACES_ROW_DIGEST_CAPABILITY)
                {
                    super::super::tree_json::RowShape::Slim2Stamped
                } else if declared(super::super::LIST_WORKSPACES_SLIM_V2_CAPABILITY) {
                    super::super::tree_json::RowShape::Slim2
                } else if declared(super::super::LIST_WORKSPACES_SLIM_CAPABILITY) {
                    super::super::tree_json::RowShape::Slim
                } else if declared(super::super::LIST_WORKSPACES_OMIT_EMPTY_CAPABILITY) {
                    super::super::tree_json::RowShape::OmitEmpty
                } else {
                    super::super::tree_json::RowShape::Full
                },
            );
            record
                .writer
                .set_whole_list_capped(declared(super::super::LIST_WORKSPACES_SNAPSHOT_CAPABILITY));
        }
        Ok((record.name.clone(), record.kind.clone()))
    }

    /// The client's declared API revision (server/api_revision_wire.rs).
    pub(in crate::server) fn set_api_revision(
        &self,
        client: u64,
        revision: u32,
    ) -> anyhow::Result<()> {
        let state = self.state.lock().recover_poison();
        let record =
            state.clients.get(&client).ok_or_else(|| anyhow::anyhow!("unknown client {client}"))?;
        record.writer.api_revision.declare(revision)
    }

    /// Merge identity fields: absent fields keep their previous value.
    pub(in crate::server) fn set_sizing_identity(&self, client: u64, identity: ClientIdentityWire) {
        let mut state = self.state.lock().recover_poison();
        let Some(record) = state.clients.get_mut(&client) else { return };
        let current = &mut record.identity;
        if identity.user_id.is_some() {
            current.user_id = identity.user_id;
        }
        if identity.display_name.is_some() {
            current.display_name = identity.display_name;
        }
        if identity.device_kind.is_some() {
            current.device_kind = identity.device_kind;
        }
        if identity.device_name.is_some() {
            current.device_name = identity.device_name;
        }
        if identity.device_id.is_some() {
            current.device_id = identity.device_id;
        }
    }

    /// The paired phone whose daemon lane `client` is: the device id it had when the Mac's
    /// mobile host first declared [`PHONE_LANE_CAPABILITY`] on it ([`Self::note_phone_lane`]).
    /// None for any other client.
    ///
    /// [`PHONE_LANE_CAPABILITY`]: super::PHONE_LANE_CAPABILITY
    pub(crate) fn phone_lane_device(&self, client: u64) -> Option<String> {
        let state = self.state.lock().recover_poison();
        let record = state.clients.get(&client)?;
        let lane = super::PHONE_LANE_CAPABILITY;
        if !record.capabilities.contains(lane) {
            return None;
        }
        Some(record.phone_lane.clone().unwrap_or_default())
    }

    /// Records, once, the phone a daemon lane serves: the device id the connection had when it
    /// first declared [`PHONE_LANE_CAPABILITY`]. A later `set-client-info` names no other phone.
    ///
    /// [`PHONE_LANE_CAPABILITY`]: super::PHONE_LANE_CAPABILITY
    pub(in crate::server) fn note_phone_lane(&self, client: u64) {
        let mut state = self.state.lock().recover_poison();
        let Some(record) = state.clients.get_mut(&client) else { return };
        let lane = super::PHONE_LANE_CAPABILITY;
        if record.phone_lane.is_none() && record.capabilities.contains(lane) {
            record.phone_lane = Some(record.identity.device_id.clone().unwrap_or_default());
        }
    }

    /// Marks the connection as a remote device's lane (`host-size-policy-v1`).
    pub(in crate::server) fn mark_remote_device(&self, client: u64) {
        let mut state = self.state.lock().recover_poison();
        if let Some(record) = state.clients.get_mut(&client) {
            record.remote_device = true;
            record.capabilities.remove(super::super::ATTACH_FRAMES_CAPABILITY);
        }
    }

    /// The connection's identity for shared sizing. Without explicit
    /// fields it falls back to `name` and a device kind parsed from `kind`.
    pub(crate) fn sizing_identity(&self, client: u64) -> Option<ClientSizingIdentity> {
        let state = self.state.lock().recover_poison();
        let record = state.clients.get(&client)?;
        let mut identity = record.identity.clone();
        if identity.display_name.is_none() {
            identity.display_name.clone_from(&record.name);
        }
        if identity.device_kind.is_none() {
            identity.device_kind.clone_from(&record.kind);
        }
        let remote = record.remote_device;
        Some(ClientSizingIdentity { remote, ..identity.into_identity() })
    }
}
