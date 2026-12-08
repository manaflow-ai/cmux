//! The control-client registry: one record per connection (transport,
//! writer, identity, capabilities, resource streams and waits, attached
//! surfaces and view leases) and the daemon handoff reservation. Attach and
//! view-lease methods are in `client_registry_views`.

mod facts;
#[cfg(unix)]
pub(super) mod machine_catalog;
mod port;
mod record;
pub(super) use facts::ClientFacts;
pub(super) use record::ClientRecord;

use super::CREATION_ATTEMPT_KEYS_CAPABILITY;
use super::CREATION_RECEIPTS_CAPABILITY;
use super::CREATION_SELECTOR_FALLBACKS_CAPABILITY;
use super::ClientIdentityWire;
use super::EVENT_SUBSCRIPTIONS_PER_CLIENT_CAPACITY;
use super::EVENT_SUBSCRIPTIONS_SERVER_CAPACITY;
use super::GUARDED_BROWSER_POINTER_CAPABILITY;
use super::HOST_GRID_VIEW_CAPABILITY;
use super::LOOPBACK_FORWARD_CAPABILITY;
use super::MessageWriter;
use super::OPEN_DEVICE_KINDS_CAPABILITY;
use super::OutboundStream;
use super::ResourceWorkerAdmission;
use super::ResourceWorkerPermit;
use super::SHARED_SIZING_CAPABILITY;
use super::SIZING_VIEW_DETACH_CAPABILITY;
use super::TERMINAL_COLOR_OVERRIDES_CAPABILITY;
use super::TERMINAL_FRONTEND_SHELL_INTEGRATION_CAPABILITY;
use super::TERMINAL_PENDING_SEQUENCE_CAPABILITY;
use super::VIEW_ATTACHMENT_DETACH_CAPABILITY;
use super::VIEW_ATTACHMENT_LEASE_CAPABILITY;
#[cfg(unix)]
use super::agent_session_attach;
use super::sanitize_window_title;
use super::size_state_event_json;
use super::{
    app_trust, clipboard_read, conversation_tabs_wire, loopback_forward, terminal_snapshot,
    url_open,
};
use crate::browser::BrowserPointerOwner;
use crate::mux::ClientSizingIdentity;
use crate::mux::ResourceWaitWake;
use crate::resource::RequestId as ResourceRequestId;
use crate::resource::ResourceError;
use crate::resource::StreamPublicId;
use crate::sizing_policy::TerminalSizingState;
use crate::{SurfaceId, panic_free::RecoverPoison};
use base64::Engine;
use serde_json::Value;
use serde_json::json;
use std::collections::BTreeMap;
use std::collections::HashMap;
use std::collections::HashSet;
use std::collections::VecDeque;
use std::sync::Arc;
use std::sync::Condvar;
use std::sync::Mutex;
use std::sync::Weak;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Instant;

/// First-attach announcement payload: (transport, name, kind).
pub(super) type ClientAnnouncement = (String, Option<String>, Option<String>);
// The size-report payload lives with the sizing state below `server`, so `Mux` names no server
// type for it.
pub(crate) use crate::mux::ClientSizeUpdate;
pub(super) const RETIRED_VIEW_LEASE_CAPACITY: usize = 1024;

#[derive(Clone, Copy)]
pub(super) enum ClientTransport {
    Unix,
    WebSocket,
    /// A `cmux link` peer stream through the remote entry (remote_entry.rs).
    Remote,
}

impl ClientTransport {
    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::Unix => "unix",
            Self::WebSocket => "ws",
            Self::Remote => "remote",
        }
    }
}

#[derive(Default)]
pub(super) struct AttachedSurface {
    pub(super) streams: BTreeMap<u64, OutboundStream>,
    pub(super) pending_streams: BTreeMap<u64, OutboundStream>,
    pub(super) size_rollbacks: BTreeMap<u64, crate::mux::ClientSizeRollback>,
    pub(super) size: Option<(u16, u16)>,
    pub(super) committed_size: Option<(u16, u16)>,
    pub(super) current_report_order: Option<u64>,
    pub(super) lease_by_stream: BTreeMap<u64, String>,
    pub(super) view_sizes: HashMap<String, Option<(u16, u16)>>,
    pub(super) geometry_lease: Option<String>,
    /// Leases of `terminal.attach read_only` views: they watch and never size.
    pub(super) read_only_leases: HashSet<String>,
    /// The terminal this client's keys go to, kept from its first key (`cmd_terminal_io::input_surface`): no session
    /// lock on the typing path. Kept with the route generation of its id at the lookup (`route_table`): a respawn,
    /// close, move or other change of that id's route makes the next key look it up again. Goes with this record at
    /// the last detach and at disconnect.
    pub(super) input: (Weak<crate::Surface>, u64),
}

impl AttachedSurface {
    /// Whether this client can type into the surface: an attach that may own the keyboard (the app's terminal view,
    /// a legacy attach with no lease, or any view that is not read-only). A client attached only through read-only
    /// views (`terminal.attach read_only`) watches; its keys are automation's, never the person's
    /// (server/input_qos.rs).
    pub(super) fn can_type(&self) -> bool {
        self.view_sizes.is_empty()
            || self.view_sizes.keys().any(|lease| !self.read_only_leases.contains(lease))
    }
}

pub(super) struct DetachedSurface {
    pub(super) final_stream: bool,
    pub(super) rollback: Option<crate::mux::ClientSizeRollback>,
    pub(super) geometry_replacement: Option<Option<(u16, u16)>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ViewLeaseStatus {
    Current { geometry_owner: bool },
    Superseded,
}

pub(super) enum ViewResizePreparation {
    GeometryOwner { update: ClientSizeUpdate, previous_view_size: Option<(u16, u16)> },
    Passive { changed: bool, name: Option<String>, kind: Option<String> },
    Superseded,
}

pub(super) enum ViewReleasePreparation {
    GeometryOwner { changed: bool, name: Option<String>, kind: Option<String> },
    Passive,
    Superseded,
}

pub(super) fn mint_view_lease() -> anyhow::Result<String> {
    let mut bytes = [0_u8; 24];
    getrandom::fill(&mut bytes)
        .map_err(|error| anyhow::anyhow!("could not mint view attachment lease: {error}"))?;
    Ok(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes))
}

pub(super) struct ResourceClientStream {
    pub(super) outbound: OutboundStream,
    pub(super) canceled: Arc<AtomicBool>,
    pub(super) _worker_permit: ResourceWorkerPermit,
}

impl Drop for ResourceClientStream {
    fn drop(&mut self) {
        self.canceled.store(true, Ordering::Release);
        self.outbound.close();
    }
}

pub(super) struct ResourceClientWait {
    pub(super) canceled: Arc<ResourceWaitCancellation>,
    pub(super) _worker_permit: ResourceWorkerPermit,
}

impl Drop for ResourceClientWait {
    fn drop(&mut self) {
        self.canceled.cancel();
    }
}

#[derive(Default)]
pub(super) struct ResourceWaitCancellation {
    pub(super) canceled: AtomicBool,
    pub(super) wakeups: Mutex<Vec<Weak<ResourceWaitWake>>>,
    pub(super) lifecycle: Mutex<ResourceWaitLifecycleState>,
    pub(super) lifecycle_changed: Condvar,
}

#[derive(Default)]
pub(super) struct ResourceWaitLifecycleState {
    pub(super) completion_started: bool,
    pub(super) response_attempted: bool,
    pub(super) worker_finished: bool,
}

impl ResourceWaitCancellation {
    pub(super) fn is_canceled(&self) -> bool {
        self.canceled.load(Ordering::Acquire)
    }

    pub(super) fn register(&self, wake: &Arc<ResourceWaitWake>) {
        let mut wakeups = self.wakeups.lock().recover_poison();
        wakeups.retain(|registered| registered.strong_count() > 0);
        if self.is_canceled() {
            drop(wakeups);
            wake.notify();
        } else {
            wakeups.push(Arc::downgrade(wake));
        }
    }

    pub(super) fn cancel(&self) {
        if self.canceled.swap(true, Ordering::AcqRel) {
            return;
        }
        let wakeups = std::mem::take(&mut *self.wakeups.lock().recover_poison());
        for wake in wakeups.into_iter().filter_map(|wake| wake.upgrade()) {
            wake.notify();
        }
    }

    pub(super) fn begin_completion(&self) -> bool {
        let mut lifecycle = self.lifecycle.lock().recover_poison();
        if self.is_canceled() || lifecycle.completion_started {
            return false;
        }
        lifecycle.completion_started = true;
        true
    }

    pub(super) fn completion_started(&self) -> bool {
        self.lifecycle.lock().recover_poison().completion_started
    }

    pub(super) fn mark_response_attempted(&self) {
        let mut lifecycle = self.lifecycle.lock().recover_poison();
        lifecycle.response_attempted = true;
        self.lifecycle_changed.notify_all();
    }

    pub(super) fn wait_for_response_attempt(&self) -> bool {
        let mut lifecycle = self.lifecycle.lock().recover_poison();
        while !lifecycle.response_attempted && !lifecycle.worker_finished {
            lifecycle = self.lifecycle_changed.wait(lifecycle).recover_poison();
        }
        lifecycle.response_attempted
    }

    pub(super) fn mark_worker_finished(&self) {
        let mut lifecycle = self.lifecycle.lock().recover_poison();
        lifecycle.worker_finished = true;
        self.lifecycle_changed.notify_all();
    }

    pub(super) fn wait_for_worker_finish(&self) {
        let mut lifecycle = self.lifecycle.lock().recover_poison();
        while !lifecycle.worker_finished {
            lifecycle = self.lifecycle_changed.wait(lifecycle).recover_poison();
        }
    }
}

pub(super) enum ResourceWaitCancel {
    Missing,
    Canceled(Arc<ResourceWaitCancellation>),
    Completing(Arc<ResourceWaitCancellation>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ResourceStreamInstallError {
    UnknownClient,
    Duplicate,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ResourceWaitInstallError {
    UnknownClient,
    Duplicate,
}

#[derive(Clone)]
pub(super) struct ResourceClientRecord {
    pub(super) client: u64,
    pub(super) transport: &'static str,
    pub(super) connected_seconds: u64,
    pub(super) name: Option<String>,
    pub(super) kind: Option<String>,
    pub(super) attached: Vec<(SurfaceId, Option<(u16, u16)>)>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum DaemonHandoffReservation {
    Pending(u64),
    Committed(u64),
}

#[derive(Default)]
pub(super) struct ClientRegistryState {
    pub(super) clients: BTreeMap<u64, ClientRecord>,
    pub(super) attached_by_surface: HashMap<SurfaceId, HashSet<u64>>,
    /// Newest attach sequence per surface. The idle-close reaper compares it
    /// across ticks so a detach and reattach between two ticks still resets
    /// a terminal's idle clock.
    pub(super) attach_epochs: HashMap<SurfaceId, u64>,
    pub(super) next_attach_epoch: u64,
    /// Shares the registry lock with registration so accepting a handoff and
    /// admitting a new owner cannot pass each other.
    pub(super) daemon_handoff: Option<DaemonHandoffReservation>,
    /// The handoff requester's `restart` (a replacement follows, or the
    /// session stops); `None` when it did not say. Cleared with the
    /// reservation.
    pub(super) daemon_handoff_restart: Option<bool>,
}

pub(crate) struct ClientRegistry {
    /// Called when a surface loses its last attached client (the idle-close
    /// reaper starts that terminal's unattached period).
    pub(super) detach_waker: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
    /// Called after any client connects or leaves (orphan_shutdown.rs): the
    /// DEV orphan exit, the lost-paths exit and the keepers watch each add
    /// one. Also called once a connection's role-main hello makes it the
    /// app's frontend.
    pub(super) client_presence_observers: Mutex<Vec<Box<dyn Fn() + Send + Sync>>>,
    /// A role-main `client-hello` (the app's frontend) came since this owner
    /// started: from then on nothing but its keepers holds an app session's
    /// owner (owner_keepers.rs).
    pub(super) frontend_seen: AtomicBool,
    pub(super) url_opens: url_open::URLRequests,
    /// Who typed into each terminal last (`offer-link-to-phone`, phone_link.rs).
    pub(super) last_inputs: super::phone_link::LastInputs,
    pub(crate) clipboard_reads: clipboard_read::ClipboardReads,
    /// Connection-scoped loopback streams (`loopback-forward-v1`).
    pub(super) loopback: loopback_forward::LoopbackForwarder,
    /// Connection-scoped browser hosts (`browser-runtime-v1`).
    #[cfg(unix)]
    pub(super) browser_runtimes: super::browser_runtime::BrowserRuntimes,
    /// Size leases of connections with `size-lease-v1` (size_lease.rs).
    pub(super) size_leases: Arc<super::size_lease::SizeLeases>,
    /// Connection-scoped agent session attachments (`agent-session-attach-v1`).
    #[cfg(unix)]
    pub(super) agent_sessions: agent_session_attach::AgentSessions,
    pub(crate) snapshot_viewers: terminal_snapshot::SnapshotViewers,
    /// The mux's app supervisor slot (`Mux::apps`), shared so a leaving connection's app calls end with it.
    pub(super) apps: Arc<crate::apps::AppsSlot>,
    /// The mux's script sessions (`Mux::scripts`), shared so a leaving connection's scripts end with it.
    pub(super) scripts: Arc<crate::scripts::ScriptsSlot>,
    pub(super) origin_clock: crate::request_origin::OriginClock,
    pub(super) app_trust: app_trust::AppTrust,
    /// The binary's page listener opener (`ws-listen-v1`).
    pub(super) page_listener: Mutex<Option<super::PageListenerOpener>>,
    pub(super) next_id: AtomicU64,
    pub(super) resource_stream_admission: Arc<ResourceWorkerAdmission>,
    pub(super) resource_wait_admission: Arc<ResourceWorkerAdmission>,
    /// Where the git requests of every connection wait and run (server/git_lane.rs).
    pub(super) git_lane: super::git_lane::GitLane,
    /// One permit per open v1 `subscribe` stream, held by its thread.
    pub(super) event_subscription_admission: Arc<ResourceWorkerAdmission>,
    /// Every connection's record. A change publishes the [`ClientFacts`] projection, which a connection's
    /// own line and key paths read without this lock (R-DAEMON-STATE stage S1).
    pub(super) state: crate::published::Published<ClientRegistryState, ClientFacts>,
    /// R-DAEMON-STATE stage S1 (`CMUX_TUI_RDS_INPUT`): the line and key paths read [`ClientFacts`] and the
    /// session's published routes instead of taking the registry and session locks.
    /// The mux's switch (`Mux::input_lane`), shared.
    pub(super) input_lane: Arc<crate::rds_switch::InputLaneSwitch>,
    /// Who created each live incognito workspace (incognito_orphans.rs).
    pub(super) incognito_creators: super::incognito_orphans::IncognitoCreators,
}

/// `browser-runtime-v1` is negotiable only where the daemon has runtimes.
#[cfg(unix)]
fn browser_runtime_capability(capability: &str) -> bool {
    capability == super::BROWSER_RUNTIME_CAPABILITY
}

#[cfg(not(unix))]
fn browser_runtime_capability(_capability: &str) -> bool {
    false
}

pub(super) fn clamp_client_label(value: String) -> String {
    sanitize_window_title(&value).chars().take(64).collect()
}

fn validate_resource_client_label(
    field: &'static str,
    value: Option<String>,
) -> Result<Option<String>, ResourceError> {
    let Some(value) = value else { return Ok(None) };
    if value.chars().count() > 64 {
        return Err(ResourceError::validation_invalid(
            Some(field),
            "client metadata labels cannot exceed 64 characters",
        ));
    }
    if value.chars().any(char::is_control) {
        return Err(ResourceError::validation_invalid(
            Some(field),
            "client metadata labels cannot contain control characters",
        ));
    }
    Ok(Some(value))
}

impl ClientRegistry {
    /// `input_lane` is the mux's stage S1 switch (R-DAEMON-STATE): on, the registry publishes [`ClientFacts`].
    /// `apps` and `scripts` are the mux's slots: a connection that leaves ends its calls and scripts in them.
    pub(crate) fn new(
        input_lane: Arc<crate::rds_switch::InputLaneSwitch>,
        apps: Arc<crate::apps::AppsSlot>,
        scripts: Arc<crate::scripts::ScriptsSlot>,
    ) -> Self {
        let publishing = input_lane.on();
        Self {
            detach_waker: Mutex::new(None),
            client_presence_observers: Mutex::new(Vec::new()),
            frontend_seen: AtomicBool::new(false),
            next_id: AtomicU64::new(1),
            url_opens: url_open::URLRequests::default(),
            last_inputs: Default::default(),
            clipboard_reads: Default::default(),
            loopback: loopback_forward::LoopbackForwarder::default(),
            #[cfg(unix)]
            browser_runtimes: Default::default(),
            size_leases: Default::default(),
            #[cfg(unix)]
            agent_sessions: agent_session_attach::AgentSessions::new(publishing),
            snapshot_viewers: Default::default(),
            apps,
            scripts,
            origin_clock: Default::default(),
            app_trust: app_trust::AppTrust::default(),
            page_listener: Mutex::new(None),
            resource_stream_admission: ResourceWorkerAdmission::counting(),
            resource_wait_admission: ResourceWorkerAdmission::counting(),
            git_lane: Default::default(),
            event_subscription_admission: ResourceWorkerAdmission::new(
                EVENT_SUBSCRIPTIONS_PER_CLIENT_CAPACITY,
                EVENT_SUBSCRIPTIONS_SERVER_CAPACITY,
            ),
            state: crate::published::Published::new(
                ClientRegistryState::default(),
                ClientFacts::of,
                publishing,
            ),
            input_lane,
            incognito_creators: Default::default(),
        }
    }

    pub(super) fn register(&self, transport: ClientTransport, writer: MessageWriter) -> u64 {
        self.register_classified(transport, writer, false)
    }

    /// `register`, with `owner_plugin` true for a connection from the owner's
    /// own journal plugin (orphan_shutdown.rs), fixed before the presence
    /// observer hears of it.
    pub(super) fn register_classified(
        &self,
        transport: ClientTransport,
        writer: MessageWriter,
        owner_plugin: bool,
    ) -> u64 {
        let client = self.next_id.fetch_add(1, Ordering::Relaxed);
        let mut state = self.state.lock().recover_poison();
        if state.daemon_handoff.is_some() {
            drop(state);
            writer.close();
            return client;
        }
        state.clients.insert(
            client,
            ClientRecord {
                transport,
                native_vm_kind: None,
                owner_phone: None,
                connected_at: Instant::now(),
                name: None,
                kind: None,
                identity: ClientIdentityWire::default(),
                remote_device: false,
                phone_lane: None,
                capabilities: HashSet::new(),
                browser_pointer_owner: None,
                attached: BTreeMap::new(),
                view_leases: HashMap::new(),
                retired_view_leases: HashMap::new(),
                retired_view_lease_order: VecDeque::new(),
                retired_surfaces: HashSet::new(),
                retired_surface_order: VecDeque::new(),
                resource_streams: HashMap::new(),
                resource_waits: HashMap::new(),
                announced_attached: false,
                writer,
                origin: Default::default(),
                person: false,
                owner_plugin,
                #[cfg(unix)]
                machine_catalog: None,
                #[cfg(unix)]
                started_tabs: HashSet::new(),
            },
        );
        // Opt-in usage patterns: connections by transport, and the most open at once.
        if cmux_usage_patterns::enabled() {
            cmux_usage_patterns::count("connection", transport.as_str());
            cmux_usage_patterns::peak("connections.open", state.clients.len() as u64);
        }
        drop(state);
        self.notify_client_presence();
        client
    }

    pub(super) fn client_ids(&self) -> Vec<u64> {
        self.state.lock().recover_poison().clients.keys().copied().collect()
    }

    #[cfg(test)]
    pub(super) fn daemon_handoff_pending(&self) -> bool {
        self.state.lock().recover_poison().daemon_handoff.is_some()
    }

    /// Turns stage S1 on or off for this registry (tests): the switch, and the publications it reads (the facts, the
    /// proxy authors). Only part of the stage: tests call `Mux::set_input_lane_for_test`, which also publishes the
    /// session's routes and the link peers and switches the admission budget.
    #[cfg(test)]
    pub(crate) fn set_input_lane_for_test(&self, on: bool) {
        self.state.set_publishing_for_test(on);
        #[cfg(unix)]
        self.agent_sessions.set_publishing_for_test(on);
        self.input_lane.set_for_test(on);
    }

    pub(crate) fn daemon_handoff_in_progress(&self) -> bool {
        if self.input_lane.on() {
            return self.state.load().recover_poison().handoff.is_some();
        }
        self.state.lock().recover_poison().daemon_handoff.is_some()
    }

    pub(crate) fn daemon_handoff_committed(&self) -> bool {
        if self.input_lane.on() {
            return self.state.load().recover_poison().handoff == Some(true);
        }
        matches!(
            self.state.lock().recover_poison().daemon_handoff,
            Some(DaemonHandoffReservation::Committed(_))
        )
    }

    pub(super) fn install_resource_stream(
        &self,
        client: u64,
        stream_id: &StreamPublicId,
        outbound: OutboundStream,
    ) -> Result<(Arc<AtomicBool>, ResourceWorkerPermit), ResourceStreamInstallError> {
        let mut state = self.state.lock().recover_poison();
        let record =
            state.clients.get_mut(&client).ok_or(ResourceStreamInstallError::UnknownClient)?;
        if record.resource_streams.contains_key(stream_id.as_str()) {
            return Err(ResourceStreamInstallError::Duplicate);
        }
        let worker_permit = self.resource_stream_admission.reserve(client);
        let canceled = Arc::new(AtomicBool::new(false));
        record.resource_streams.insert(
            stream_id.to_string(),
            ResourceClientStream {
                outbound,
                canceled: canceled.clone(),
                _worker_permit: worker_permit.clone(),
            },
        );
        Ok((canceled, worker_permit))
    }

    pub(super) fn take_resource_stream(
        &self,
        client: u64,
        stream_id: &StreamPublicId,
    ) -> Option<ResourceClientStream> {
        self.state
            .lock()
            .recover_poison()
            .clients
            .get_mut(&client)?
            .resource_streams
            .remove(stream_id.as_str())
    }

    pub(super) fn finish_resource_stream(
        &self,
        client: u64,
        stream_id: &StreamPublicId,
        outbound_id: u64,
    ) {
        let mut state = self.state.lock().recover_poison();
        let Some(record) = state.clients.get_mut(&client) else { return };
        if record
            .resource_streams
            .get(stream_id.as_str())
            .is_some_and(|stream| stream.outbound.id == outbound_id)
        {
            record.resource_streams.remove(stream_id.as_str());
        }
    }

    pub(super) fn install_resource_wait(
        &self,
        client: u64,
        request_id: &ResourceRequestId,
    ) -> Result<(Arc<ResourceWaitCancellation>, ResourceWorkerPermit), ResourceWaitInstallError>
    {
        let mut state = self.state.lock().recover_poison();
        let record =
            state.clients.get_mut(&client).ok_or(ResourceWaitInstallError::UnknownClient)?;
        if record.resource_waits.contains_key(request_id) {
            return Err(ResourceWaitInstallError::Duplicate);
        }
        let worker_permit = self.resource_wait_admission.reserve(client);
        let canceled = Arc::new(ResourceWaitCancellation::default());
        record.resource_waits.insert(
            request_id.clone(),
            ResourceClientWait {
                canceled: canceled.clone(),
                _worker_permit: worker_permit.clone(),
            },
        );
        Ok((canceled, worker_permit))
    }

    /// Atomically claim completion for one exact request registration.
    ///
    /// The cancellation identity check prevents an old worker from removing a
    /// replacement that reused the same public request id after cancellation.
    pub(super) fn begin_resource_wait_completion(
        &self,
        client: u64,
        request_id: &ResourceRequestId,
        canceled: &Arc<ResourceWaitCancellation>,
    ) -> bool {
        let state = self.state.lock().recover_poison();
        let Some(record) = state.clients.get(&client) else { return false };
        record
            .resource_waits
            .get(request_id)
            .filter(|wait| Arc::ptr_eq(&wait.canceled, canceled))
            .is_some_and(|_| canceled.begin_completion())
    }

    pub(super) fn finish_resource_wait(
        &self,
        client: u64,
        request_id: &ResourceRequestId,
        canceled: &Arc<ResourceWaitCancellation>,
    ) -> bool {
        let removed = {
            let mut state = self.state.lock().recover_poison();
            let Some(record) = state.clients.get_mut(&client) else { return false };
            if record
                .resource_waits
                .get(request_id)
                .is_some_and(|wait| Arc::ptr_eq(&wait.canceled, canceled))
            {
                record.resource_waits.remove(request_id)
            } else {
                None
            }
        };
        removed.is_some()
    }

    /// Remove and wake a detached wait by its public request id. Removal is
    /// the cancellation linearization point, so repeated and late requests
    /// return false and a worker that lost this race cannot send a response.
    pub(super) fn cancel_resource_wait(
        &self,
        client: u64,
        request_id: &ResourceRequestId,
    ) -> ResourceWaitCancel {
        {
            let mut state = self.state.lock().recover_poison();
            let Some(record) = state.clients.get_mut(&client) else {
                return ResourceWaitCancel::Missing;
            };
            let Some(wait) = record.resource_waits.get(request_id) else {
                return ResourceWaitCancel::Missing;
            };
            if wait.canceled.completion_started() {
                ResourceWaitCancel::Completing(wait.canceled.clone())
            } else {
                let canceled = wait.canceled.clone();
                record.resource_waits.remove(request_id);
                ResourceWaitCancel::Canceled(canceled)
            }
        }
    }

    pub(super) fn set_info(
        &self,
        client: u64,
        name: Option<String>,
        kind: Option<String>,
        capabilities: Option<Vec<String>>,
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
        if let Some(capabilities) = capabilities {
            let byte_clean = matches!(record.transport, ClientTransport::Unix)
                && record.native_vm_kind.is_none()
                && record.owner_phone.is_none();
            record.capabilities.extend(capabilities.into_iter().filter(|capability| {
                (byte_clean && capability == super::ATTACH_FRAMES_CAPABILITY)
                    || capability == GUARDED_BROWSER_POINTER_CAPABILITY
                    || capability == VIEW_ATTACHMENT_LEASE_CAPABILITY
                    || capability == VIEW_ATTACHMENT_DETACH_CAPABILITY
                    || capability == SHARED_SIZING_CAPABILITY
                    || capability == SIZING_VIEW_DETACH_CAPABILITY
                    || capability == super::SIZE_LEASE_CAPABILITY
                    || capability == super::SIZE_LEASE_V2_CAPABILITY
                    || capability == HOST_GRID_VIEW_CAPABILITY
                    || capability == OPEN_DEVICE_KINDS_CAPABILITY
                    || capability == TERMINAL_COLOR_OVERRIDES_CAPABILITY
                    || capability == TERMINAL_PENDING_SEQUENCE_CAPABILITY
                    || capability == super::TERMINAL_RESUME_CAPABILITY
                    || capability == super::TERMINAL_RESUME_BOUNDED_CAPABILITY
                    // `output` at most once per frame (server/attach_output_coalesce.rs).
                    || capability == super::ATTACH_OUTPUT_COALESCE_CAPABILITY
                    // Agent CLI terminals as cell deltas (server/agent_cli_hybrid.rs).
                    || capability == super::AGENT_CLI_HYBRID_CAPABILITY
                    || capability == super::AGENT_CLI_HYBRID_LEAN_CAPABILITY
                    || capability == super::TERMINAL_SHELL_LINES_CAPABILITY
                    || capability == super::TERMINAL_FULL_SCREEN_FRAMES_CAPABILITY
                    || capability == super::ATTACH_REPLAY_HISTORY_WINDOW_CAPABILITY
                    || capability == CREATION_RECEIPTS_CAPABILITY
                    || capability == super::TERMINAL_PUBLIC_IDS_CAPABILITY
                    || capability == CREATION_ATTEMPT_KEYS_CAPABILITY
                    || capability == CREATION_SELECTOR_FALLBACKS_CAPABILITY
                    || capability == LOOPBACK_FORWARD_CAPABILITY
                    || browser_runtime_capability(capability)
                    || capability == TERMINAL_FRONTEND_SHELL_INTEGRATION_CAPABILITY
                    || conversation_tabs_wire::negotiable(capability)
                    || capability == super::conversations::CONVERSATION_DRAFT_EVENTS_CAPABILITY
                    || capability == super::SUBSCRIBE_SCROLL_ON_ATTACH_CAPABILITY
                    // Replays first on `subscribe` (server/cmd_subscribe.rs). Unlisted, a
                    // client's opt-in was dropped here and the replay never ran (hq#19373).
                    || capability == super::SCREEN_DEVICE_IDENTITY_CAPABILITY
                    || capability == super::AGENT_PRESENCE_REPLAY_CAPABILITY
                    || capability == super::TREE_SELECTION_DELTAS_CAPABILITY
                    || capability == super::FRONTEND_BROWSER_TABS_CAPABILITY
                    || (capability == super::conversation_runs::CONVERSATION_RUNS_CAPABILITY || capability == super::conversation_runs::CONVERSATION_RUN_ANSWERS_CAPABILITY)
                    || capability == super::conversation_live::CHIEF_LIVE_CAPABILITY
                    || capability == super::cloud_conversations::CLOUD_TYPING_CAPABILITY
                    || capability == super::cloud_conversations::CLOUD_PRESENCE_CAPABILITY
                    || agent_session_presence(capability)
                    // No placement restatement on `session.events`
                    // (state/placement_shift.rs).
                    || capability == crate::state::placement_shift::CAPABILITY
                    // `live` in the `session.events` cursors
                    // (server/session_event_stream.rs).
                    || capability == super::SESSION_LIVE_CURSOR_CAPABILITY
                    || capability == crate::state::sidebar_doc_store::CAPABILITY
                    || capability == super::participant_avatars::PARTICIPANT_AVATARS_CAPABILITY
                    || capability == super::chief_registry_resource::CHIEF_EVENTS_CAPABILITY
                    // `restart` on the daemon-shutdown notice (disconnect.rs).
                    || capability == super::DAEMON_SHUTDOWN_RESTART_CAPABILITY
                    || capability == "cloud-mobile-chat-v1"
                    // A paired phone's daemon lane, as the Mac's mobile host marks it
                    // (`AcpmuxSocket::for_client`): its agent verbs reach acpmux as the phone.
                    || capability
                        == agent_session_attach::agent_session_link::PHONE_LANE_CAPABILITY
                    // A phone opens a link a program asks for (server/phone_link.rs).
                    || capability == super::phone_link::CAPABILITY
            }));
            record.writer.negotiate_conversation_tabs(record.capabilities.iter());
        }
        Ok((record.name.clone(), record.kind.clone()))
    }

    /// The client's declared API revision (server/api_revision_wire.rs).
    pub(super) fn set_api_revision(&self, client: u64, revision: u32) -> anyhow::Result<()> {
        let state = self.state.lock().recover_poison();
        let record =
            state.clients.get(&client).ok_or_else(|| anyhow::anyhow!("unknown client {client}"))?;
        record.writer.api_revision.declare(revision)
    }

    /// Merge identity fields: absent fields keep their previous value.
    pub(super) fn set_sizing_identity(&self, client: u64, identity: ClientIdentityWire) {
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

    /// The paired phone whose daemon lane `client` is: the device id the Mac's mobile host stamped
    /// on it with [`PHONE_LANE_CAPABILITY`] (a remote device's lane). None for any other client.
    /// A lane marked so with no device id names an empty one, which acpmux refuses: never the
    /// daemon's own link instead.
    ///
    /// [`PHONE_LANE_CAPABILITY`]: agent_session_attach::agent_session_link::PHONE_LANE_CAPABILITY
    pub(crate) fn phone_lane_device(&self, client: u64) -> Option<String> {
        let state = self.state.lock().recover_poison();
        let record = state.clients.get(&client)?;
        let lane = agent_session_attach::agent_session_link::PHONE_LANE_CAPABILITY;
        if !record.capabilities.contains(lane) {
            return None;
        }
        Some(record.phone_lane.clone().unwrap_or_default())
    }

    /// Records, once, the phone a daemon lane serves: the device id the connection had when it
    /// first declared [`PHONE_LANE_CAPABILITY`]. A later `set-client-info` names no other phone.
    ///
    /// [`PHONE_LANE_CAPABILITY`]: agent_session_attach::agent_session_link::PHONE_LANE_CAPABILITY
    pub(super) fn note_phone_lane(&self, client: u64) {
        let mut state = self.state.lock().recover_poison();
        let Some(record) = state.clients.get_mut(&client) else { return };
        let lane = agent_session_attach::agent_session_link::PHONE_LANE_CAPABILITY;
        if record.phone_lane.is_none() && record.capabilities.contains(lane) {
            record.phone_lane = Some(record.identity.device_id.clone().unwrap_or_default());
        }
    }

    /// Marks the connection as a remote device's lane (`host-size-policy-v1`).
    pub(super) fn mark_remote_device(&self, client: u64) {
        let mut state = self.state.lock().recover_poison();
        if let Some(record) = state.clients.get_mut(&client) {
            record.remote_device = true;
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

    /// Deliver a `size-state` event on every attach stream of `surface`.
    /// A full stream queue terminates that stream with its overflow notice,
    /// so a slow viewer re-attaches instead of silently missing a state.
    pub(crate) fn send_size_state(
        &self,
        surface: SurfaceId,
        runtime: SurfaceId,
        size_state: &TerminalSizingState,
    ) {
        let targets = {
            let state = self.state.lock().recover_poison();
            state
                .attached_by_surface
                .get(&surface)
                .into_iter()
                .flatten()
                .filter_map(|client| {
                    let record = state.clients.get(client)?;
                    // Only clients that opted in receive the new event, so
                    // older clients keep their exact attach-stream sequence.
                    if !record.capabilities.contains(SHARED_SIZING_CAPABILITY) {
                        return None;
                    }
                    let open = record.capabilities.contains(OPEN_DEVICE_KINDS_CAPABILITY);
                    Some((
                        (*client, open),
                        record.writer.clone(),
                        Self::event_streams(record, surface),
                    ))
                })
                .collect::<Vec<_>>()
        };
        for (client, writer, streams) in targets {
            let event = size_state_event_json(surface, runtime, size_state, Some(client));
            for stream in streams {
                let _ = writer.send_stream(&event, &stream);
            }
        }
    }

    /// Legacy JSON attach streams of `surface`. Resource-protocol streams
    /// carry framed `stream_item`s and never receive raw events.
    pub(super) fn event_streams(record: &ClientRecord, surface: SurfaceId) -> Vec<OutboundStream> {
        let resource_streams = record
            .resource_streams
            .values()
            .map(|stream| stream.outbound.id)
            .collect::<HashSet<_>>();
        record
            .attached
            .get(&surface)
            .into_iter()
            .flat_map(|attached| attached.streams.values())
            .filter(|stream| !resource_streams.contains(&stream.id))
            .cloned()
            .collect()
    }

    /// Send one event on a client's attach stream for `surface` (the given
    /// stream, else its first one), falling back to the control channel.
    pub(super) fn send_surface_event(
        &self,
        client: u64,
        surface: SurfaceId,
        stream: Option<u64>,
        event: &Value,
    ) -> bool {
        let target = {
            let state = self.state.lock().recover_poison();
            state.clients.get(&client).map(|record| {
                let streams = Self::event_streams(record, surface);
                let target = match stream {
                    Some(stream) => {
                        streams.into_iter().find(|candidate| candidate.id == stream).map(Some)
                    }
                    None => Some(streams.into_iter().next()),
                };
                (record.writer.clone(), target)
            })
        };
        let Some((writer, Some(stream))) = target else { return false };
        match stream {
            Some(stream) => writer.send_stream(event, &stream).is_ok(),
            None => writer.send_control(event).is_ok(),
        }
    }

    pub(super) fn set_resource_info(
        &self,
        client: u64,
        name: Option<Option<String>>,
        kind: Option<Option<String>>,
    ) -> Result<(Option<String>, Option<String>), ResourceError> {
        let name = name.map(|name| validate_resource_client_label("name", name)).transpose()?;
        let kind = kind.map(|kind| validate_resource_client_label("kind", kind)).transpose()?;
        let mut state = self.state.lock().recover_poison();
        if kind.as_ref().and_then(|kind| kind.as_deref()) == Some("native-browser")
            && state.daemon_handoff.is_some()
        {
            return Err(ResourceError::operation_failed(
                "client.metadata.update",
                "daemon handoff is already in progress",
                json!({}),
            ));
        }
        let record = state.clients.get_mut(&client).ok_or_else(|| {
            ResourceError::operation_failed(
                "client.metadata.update",
                format!("unknown client {client}"),
                json!({}),
            )
        })?;
        if let Some(name) = name {
            record.name = name;
        }
        if let Some(kind) = kind {
            record.kind = kind;
        }
        Ok((record.name.clone(), record.kind.clone()))
    }

    pub(super) fn resource_records(&self) -> Vec<ResourceClientRecord> {
        self.state
            .lock()
            .recover_poison()
            .clients
            .iter()
            .map(|(client, record)| ResourceClientRecord {
                client: *client,
                transport: match record.transport {
                    ClientTransport::Unix => "unix",
                    ClientTransport::WebSocket => "websocket",
                    ClientTransport::Remote => "remote",
                },
                connected_seconds: record.connected_at.elapsed().as_secs(),
                name: record.name.clone(),
                kind: record.kind.clone(),
                attached: record
                    .attached
                    .iter()
                    .filter_map(|(surface, attached)| {
                        (!attached.streams.is_empty())
                            .then_some((*surface, attached.committed_size))
                    })
                    .collect(),
            })
            .collect()
    }

    /// Whether a connected client that is not a page declared `capability`
    /// (for `frontend-browser-tabs-v1`: a frontend that renders browser
    /// tabs, the cmux app, is attached to this session). A page relay or a
    /// page's WebSocket renders no tabs, so its declaration never counts.
    pub(crate) fn any_client_supports(&self, capability: &str) -> bool {
        let state = self.state.lock().recover_poison();
        state.clients.values().any(|record| {
            record.origin.role != crate::request_origin::HelloRole::PageRelay
                && record.origin.page.is_none()
                && record.capabilities.contains(capability)
        })
    }

    /// Records that `client`'s own `agent-session-start` bound a chat to `surface`.
    #[cfg(unix)]
    pub(super) fn remember_started_tab(&self, client: u64, surface: SurfaceId) {
        if let Some(record) = self.state.lock().recover_poison().clients.get_mut(&client) {
            record.started_tabs.insert(surface);
        }
    }

    /// Whether `client`'s own `agent-session-start` bound a chat to `surface`.
    #[cfg(unix)]
    pub(super) fn started_tab(&self, client: u64, surface: SurfaceId) -> bool {
        self.state
            .lock()
            .recover_poison()
            .clients
            .get(&client)
            .is_some_and(|record| record.started_tabs.contains(&surface))
    }

    pub(crate) fn supports_capability(&self, client: u64, capability: &str) -> bool {
        self.state
            .lock()
            .recover_poison()
            .clients
            .get(&client)
            .is_some_and(|record| record.capabilities.contains(capability))
    }

    pub(super) fn surface_attachment_is_current_or_retired(
        &self,
        client: u64,
        surface: SurfaceId,
    ) -> bool {
        self.state.lock().recover_poison().clients.get(&client).is_some_and(|record| {
            record.attached.contains_key(&surface) || record.retired_surfaces.contains(&surface)
        })
    }

    pub(crate) fn surface_attachment_is_retired_without_current(
        &self,
        client: u64,
        surface: SurfaceId,
    ) -> bool {
        self.state.lock().recover_poison().clients.get(&client).is_some_and(|record| {
            !record.attached.contains_key(&surface) && record.retired_surfaces.contains(&surface)
        })
    }

    pub(super) fn browser_pointer_owner(&self, client: u64) -> anyhow::Result<BrowserPointerOwner> {
        let mut state = self.state.lock().recover_poison();
        let record = state
            .clients
            .get_mut(&client)
            .ok_or_else(|| anyhow::anyhow!("unknown client {client}"))?;
        if let Some(owner) = record.browser_pointer_owner {
            return Ok(owner);
        }
        let owner = if record.capabilities.contains(GUARDED_BROWSER_POINTER_CAPABILITY) {
            BrowserPointerOwner::Client(client)
        } else {
            BrowserPointerOwner::Legacy
        };
        record.browser_pointer_owner = Some(owner);
        Ok(owner)
    }

    /// Every connected client except `requesting_client` and this owner's
    /// own journal plugin (the bundled screen detector, which connects back
    /// at start and stays: no person uses the daemon through it, as
    /// [`Self::user_client_count`] counts), oldest first (`shutdown-daemon`
    /// with `if_idle`, stop_if_idle.rs).
    pub(super) fn other_clients(
        &self,
        requesting_client: u64,
    ) -> Vec<super::stop_if_idle::BusyClient> {
        let state = self.state.lock().recover_poison();
        state
            .clients
            .iter()
            .filter(|(client, record)| **client != requesting_client && !record.owner_plugin)
            .map(|(client, record)| super::stop_if_idle::BusyClient {
                client: *client,
                name: record.name.clone(),
                kind: record.kind.clone(),
            })
            .collect()
    }

    pub(crate) fn begin_daemon_handoff(
        &self,
        requesting_client: u64,
        force: bool,
    ) -> anyhow::Result<()> {
        let mut state = self.state.lock().recover_poison();
        let requester = state
            .clients
            .get(&requesting_client)
            .ok_or_else(|| anyhow::anyhow!("unknown client {requesting_client}"))?;
        if !matches!(requester.transport, ClientTransport::Unix) {
            anyhow::bail!("daemon shutdown requires a trusted local connection");
        }
        if !force
            && state.clients.iter().any(|(client, record)| {
                *client != requesting_client && record.kind.as_deref() == Some("native-browser")
            })
        {
            anyhow::bail!("another native-browser frontend still owns this daemon");
        }
        if state.daemon_handoff.is_some() {
            anyhow::bail!("daemon handoff is already in progress");
        }
        state.daemon_handoff = Some(DaemonHandoffReservation::Pending(requesting_client));
        // A new reservation starts with no `restart`; only its own request sets one.
        state.daemon_handoff_restart = None;
        Ok(())
    }

    pub(crate) fn commit_daemon_handoff_after_ack(
        &self,
        requesting_client: u64,
        acknowledge: impl FnOnce() -> std::io::Result<()>,
    ) -> anyhow::Result<()> {
        let mut state = self.state.lock().recover_poison();
        match state.daemon_handoff {
            Some(DaemonHandoffReservation::Pending(requester))
                if requester == requesting_client =>
            {
                acknowledge()?;
                state.daemon_handoff = Some(DaemonHandoffReservation::Committed(requesting_client));
                Ok(())
            }
            _ => anyhow::bail!("daemon handoff reservation changed before commit"),
        }
    }

    /// Releases `requesting_client`'s pending reservation. True when it
    /// held one.
    pub(crate) fn cancel_daemon_handoff(&self, requesting_client: u64) -> bool {
        let mut state = self.state.lock().recover_poison();
        if state.daemon_handoff == Some(DaemonHandoffReservation::Pending(requesting_client)) {
            state.daemon_handoff = None;
            state.daemon_handoff_restart = None;
            return true;
        }
        false
    }

    /// Whether `client` holds the pending daemon handoff reservation.
    pub(crate) fn daemon_handoff_pending_for(&self, client: u64) -> bool {
        self.state.lock().recover_poison().daemon_handoff
            == Some(DaemonHandoffReservation::Pending(client))
    }

    /// Whether `client` holds the daemon handoff reservation, pending or
    /// committed.
    pub(crate) fn daemon_handoff_held_by(&self, client: u64) -> bool {
        matches!(
            self.state.lock().recover_poison().daemon_handoff,
            Some(DaemonHandoffReservation::Pending(c) | DaemonHandoffReservation::Committed(c))
                if c == client
        )
    }

    /// Records whether a replacement follows the handoff `requesting_client`
    /// reserved. Ignored when that client holds no reservation.
    pub(crate) fn set_daemon_handoff_restart(&self, requesting_client: u64, restart: Option<bool>) {
        let mut state = self.state.lock().recover_poison();
        if state.daemon_handoff == Some(DaemonHandoffReservation::Pending(requesting_client)) {
            state.daemon_handoff_restart = restart;
        }
    }

    /// The `restart` of the reserved handoff, for the shutdown notice.
    pub(crate) fn daemon_handoff_restart(&self) -> Option<bool> {
        let state = self.state.lock().recover_poison();
        state.daemon_handoff.and(state.daemon_handoff_restart)
    }

    pub(crate) fn list_json(&self, requesting_client: u64) -> Value {
        let state = self.state.lock().recover_poison();
        json!(
            state
                .clients
                .iter()
                .map(|(client, record)| {
                    // What it declared in `set-client-info` and the daemon kept, sorted:
                    // e.g. whether a phone opted into `agent-cli-hybrid-v1`/`-v2`.
                    let mut capabilities = record.capabilities.iter().collect::<Vec<_>>();
                    capabilities.sort();
                    json!({
                        "client": client,
                        "transport": record.transport.as_str(),
                        "name": record.name,
                        "kind": record.kind,
                        "connected_seconds": record.connected_at.elapsed().as_secs(),
                        "attached": record.attached.iter().filter_map(|(surface, attached)| {
                            (!attached.streams.is_empty()).then_some(*surface)
                        }).collect::<Vec<_>>(),
                        "sizes": record.attached.iter().filter_map(|(surface, attached)| {
                            if attached.streams.is_empty() {
                                return None;
                            }
                            Some(match attached.committed_size {
                                Some((cols, rows)) => json!({
                                    "surface": surface,
                                    "cols": cols,
                                    "rows": rows,
                                }),
                                None => json!({
                                    "surface": surface,
                                    "cols": null,
                                    "rows": null,
                                }),
                            })
                        }).collect::<Vec<_>>(),
                        "self": *client == requesting_client,
                        "capabilities": capabilities,
                    })
                })
                .collect::<Vec<_>>()
        )
    }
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
