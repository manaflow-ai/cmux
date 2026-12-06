//! What the mux asks of the daemon's connection table (RFD 0174 slice 5, step 3i).
//!
//! The table itself (`cmux_tui_core_server::ClientRegistry`) holds every connection's writer,
//! streams and transport, so it stays in `cmux-tui-core-server`. The mux, its sizing, reaping and
//! handoff code, and the hosts outside `server` reach it only through [`ClientsPort`], which
//! `cmux-tui-core-server` implements. `server` code reads the concrete table with
//! `Mux::control_clients()`, so its calls stay statically dispatched; the port's calls are one
//! virtual call each.

use std::collections::{HashMap, HashSet};
use std::ops::Deref;
use std::sync::{Arc, Mutex, OnceLock};

use serde_json::Value;

use crate::SurfaceId;
use crate::mux::{ClientSizeUpdate, ClientSizingIdentity};
use crate::sizing_policy::TerminalSizingState;

/// The connection table's calls that code outside `server` makes. Each method is the
/// `ClientRegistry` method of the same name; closures are boxed or borrowed so the trait stays
/// object safe.
pub trait ClientsPort: Send + Sync {
    /// The implementing table, for `server`'s `Mux::control_clients()`.
    fn as_any(&self) -> &dyn std::any::Any;

    /// Connected clients, of any role.
    fn client_count(&self) -> usize;

    // Attachments.
    fn contains(&self, client: u64) -> bool;
    fn client_info(&self, client: u64) -> Option<(Option<String>, Option<String>)>;
    fn is_attached_to(&self, client: u64, surface: SurfaceId) -> bool;
    fn attached_client_ids_for_surface(&self, surface: SurfaceId) -> HashSet<u64>;
    fn attached_client_ids_by_surface(&self) -> HashMap<SurfaceId, HashSet<u64>>;
    fn attach_observation(&self, surfaces: &[SurfaceId]) -> (bool, u64);
    fn forget_surface_attach_epoch(&self, surface: SurfaceId);
    fn surface_attachment_is_retired_without_current(
        &self,
        client: u64,
        surface: SurfaceId,
    ) -> bool;
    fn set_detach_waker(&self, waker: Box<dyn Fn() + Send + Sync + 'static>);

    // Sizing.
    fn record_size(
        &self,
        client: u64,
        surface: SurfaceId,
        cols: u16,
        rows: u16,
    ) -> anyhow::Result<Option<ClientSizeUpdate>>;
    fn restore_size(&self, client: u64, surface: SurfaceId, size: Option<(u16, u16)>);
    fn restore_size_and_report_order(
        &self,
        client: u64,
        surface: SurfaceId,
        size: Option<(u16, u16)>,
        report_order: Option<u64>,
    );
    fn set_report_order(&self, client: u64, surface: SurfaceId, report_order: u64);
    fn sizing_identity(&self, client: u64) -> Option<ClientSizingIdentity>;
    fn send_size_state(
        &self,
        surface: SurfaceId,
        runtime: SurfaceId,
        size_state: &TerminalSizingState,
    );

    // Capabilities and listings.
    fn supports_capability(&self, client: u64, capability: &str) -> bool;
    fn any_client_supports(&self, capability: &str) -> bool;
    fn list_json(&self, requesting_client: u64) -> Value;
    #[cfg(unix)]
    fn remote_machine_catalog(
        &self,
        keep: &dyn Fn(&str, &str) -> bool,
    ) -> Option<(u64, Vec<Value>)>;

    // Presence.
    fn notify_client_presence(&self);
    fn main_frontend_connected(&self) -> bool;
    fn frontend_seen(&self) -> bool;
    fn kept_seat_ended(&self, connections: &crate::diagnostics::ConnectionStats);

    // Daemon handoff.
    fn begin_daemon_handoff(&self, requesting_client: u64, force: bool) -> anyhow::Result<()>;
    fn cancel_daemon_handoff(&self, requesting_client: u64) -> bool;
    fn commit_daemon_handoff_after_ack(
        &self,
        requesting_client: u64,
        acknowledge: Box<dyn FnOnce() -> std::io::Result<()> + '_>,
    ) -> anyhow::Result<()>;
    fn daemon_handoff_in_progress(&self) -> bool;
    fn daemon_handoff_committed(&self) -> bool;
    fn daemon_handoff_held_by(&self, client: u64) -> bool;

    // Tests inside `cmux-tui-core` and `cmux-tui-core-server` (RFD 0174 step 5c).
    #[cfg(any(test, feature = "test-support"))]
    fn set_input_lane_for_test(&self, _on: bool) {}
    #[cfg(any(test, feature = "test-support"))]
    fn attach_test_stream(&self, _surface: SurfaceId) -> u64 {
        0
    }
    #[cfg(any(test, feature = "test-support"))]
    fn note_test_frontend(&self) {}
    #[cfg(any(test, feature = "test-support"))]
    fn connect_test_frontend(&self) -> u64 {
        0
    }
    #[cfg(any(test, feature = "test-support"))]
    fn detach_test_client(&self, _client: u64) {}
}

/// Holds the mux's connection table. When `server_hooks::install` ran before `Mux` construction
/// (every daemon binary), `real` is populated eagerly at construction; when a test constructs a
/// `Mux` before touching `cmux-tui-core-server`, the first server call installs hooks and populates
/// `real` on demand (forwarding any detach waker registered earlier). Pure `cmux-tui-core` unit
/// tests that never link `cmux-tui-core-server` fall back to an in-memory stub.
pub struct ClientsSlot {
    input_lane: Arc<crate::rds_switch::InputLaneSwitch>,
    apps: Arc<crate::apps::AppsSlot>,
    scripts: Arc<crate::scripts::ScriptsSlot>,
    real: OnceLock<Arc<dyn ClientsPort>>,
    stub: OnceLock<Arc<dyn ClientsPort>>,
    detach_waker: Mutex<Option<Arc<dyn Fn() + Send + Sync + 'static>>>,
    #[cfg(any(test, feature = "test-support"))]
    pending_input_lane: Mutex<Option<bool>>,
}

impl ClientsSlot {
    pub(crate) fn new(
        input_lane: Arc<crate::rds_switch::InputLaneSwitch>,
        apps: Arc<crate::apps::AppsSlot>,
        scripts: Arc<crate::scripts::ScriptsSlot>,
    ) -> Self {
        let real = OnceLock::new();
        if let Some(hooks) = crate::server_hooks::installed() {
            let _ = real.set((hooks.new_clients)(
                Arc::clone(&input_lane),
                Arc::clone(&apps),
                Arc::clone(&scripts),
            ));
        }
        Self {
            input_lane,
            apps,
            scripts,
            real,
            stub: OnceLock::new(),
            detach_waker: Mutex::new(None),
            #[cfg(any(test, feature = "test-support"))]
            pending_input_lane: Mutex::new(None),
        }
    }

    /// Returns the server-installed `ClientsPort`, initializing it on demand once hooks are
    /// installed, or `None` when no server hooks are installed in this process.
    pub fn get_or_init_real(&self) -> Option<&(dyn ClientsPort + 'static)> {
        if let Some(real) = self.real.get() {
            return Some(real.as_ref());
        }
        let hooks = crate::server_hooks::installed()?;
        let real = self.real.get_or_init(|| {
            let port = (hooks.new_clients)(
                Arc::clone(&self.input_lane),
                Arc::clone(&self.apps),
                Arc::clone(&self.scripts),
            );
            if let Some(waker) =
                self.detach_waker.lock().unwrap_or_else(|e| e.into_inner()).clone()
            {
                port.set_detach_waker(Box::new(move || waker()));
            }
            #[cfg(any(test, feature = "test-support"))]
            if let Some(on) = *self.pending_input_lane.lock().unwrap_or_else(|e| e.into_inner()) {
                port.set_input_lane_for_test(on);
            }
            port
        });
        Some(real.as_ref())
    }

    pub fn set_detach_waker(&self, waker: Box<dyn Fn() + Send + Sync + 'static>) {
        let shared: Arc<dyn Fn() + Send + Sync + 'static> = Arc::from(waker);
        *self.detach_waker.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::clone(&shared));
        let fwd = Arc::clone(&shared);
        (**self).set_detach_waker(Box::new(move || fwd()));
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn set_input_lane_for_test(&self, on: bool) {
        *self.pending_input_lane.lock().unwrap_or_else(|e| e.into_inner()) = Some(on);
        self.input_lane.set_for_test(on);
        if let Some(real) = self.get_or_init_real() {
            real.set_input_lane_for_test(on);
        }
    }
}

impl Deref for ClientsSlot {
    type Target = dyn ClientsPort;

    fn deref(&self) -> &Self::Target {
        if let Some(real) = self.get_or_init_real() {
            return real;
        }
        self.stub.get_or_init(|| Arc::new(StubClientsPort::default())).as_ref()
    }
}

#[derive(Default)]
struct StubClient {
    attached: HashSet<SurfaceId>,
    main_frontend: bool,
}

#[derive(Default)]
struct StubState {
    #[cfg(any(test, feature = "test-support"))]
    next_id: u64,
    clients: HashMap<u64, StubClient>,
    attach_epochs: HashMap<SurfaceId, u64>,
    frontend_seen: bool,
    detach_waker: Option<Box<dyn Fn() + Send + Sync + 'static>>,
}

/// Lightweight in-memory `ClientsPort` used by pure `cmux-tui-core` unit tests when
/// `cmux-tui-core-server` is not linked.
#[derive(Default)]
struct StubClientsPort {
    state: Mutex<StubState>,
}

pub(crate) fn stub_clients_port() -> Arc<dyn ClientsPort> {
    Arc::new(StubClientsPort::default())
}

impl ClientsPort for StubClientsPort {
    fn as_any(&self) -> &dyn std::any::Any {
        self
    }

    fn client_count(&self) -> usize {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).clients.len()
    }

    fn contains(&self, client: u64) -> bool {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).clients.contains_key(&client)
    }

    fn client_info(&self, _client: u64) -> Option<(Option<String>, Option<String>)> {
        None
    }

    fn is_attached_to(&self, client: u64, surface: SurfaceId) -> bool {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clients
            .get(&client)
            .is_some_and(|c| c.attached.contains(&surface))
    }

    fn attached_client_ids_for_surface(&self, surface: SurfaceId) -> HashSet<u64> {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clients
            .iter()
            .filter(|(_, c)| c.attached.contains(&surface))
            .map(|(id, _)| *id)
            .collect()
    }

    fn attached_client_ids_by_surface(&self) -> HashMap<SurfaceId, HashSet<u64>> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut by_surface: HashMap<SurfaceId, HashSet<u64>> = HashMap::new();
        for (&id, client) in &state.clients {
            for &surface in &client.attached {
                by_surface.entry(surface).or_default().insert(id);
            }
        }
        by_surface
    }

    fn attach_observation(&self, surfaces: &[SurfaceId]) -> (bool, u64) {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let attached = surfaces
            .iter()
            .any(|surface| state.clients.values().any(|c| c.attached.contains(surface)));
        let epoch = surfaces
            .iter()
            .filter_map(|surface| state.attach_epochs.get(surface).copied())
            .max()
            .unwrap_or(0);
        (attached, epoch)
    }

    fn forget_surface_attach_epoch(&self, surface: SurfaceId) {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).attach_epochs.remove(&surface);
    }

    fn surface_attachment_is_retired_without_current(
        &self,
        _client: u64,
        _surface: SurfaceId,
    ) -> bool {
        false
    }

    fn set_detach_waker(&self, waker: Box<dyn Fn() + Send + Sync + 'static>) {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).detach_waker = Some(waker);
    }

    fn record_size(
        &self,
        _client: u64,
        _surface: SurfaceId,
        _cols: u16,
        _rows: u16,
    ) -> anyhow::Result<Option<ClientSizeUpdate>> {
        Ok(None)
    }

    fn restore_size(&self, _client: u64, _surface: SurfaceId, _size: Option<(u16, u16)>) {}

    fn restore_size_and_report_order(
        &self,
        _client: u64,
        _surface: SurfaceId,
        _size: Option<(u16, u16)>,
        _report_order: Option<u64>,
    ) {
    }

    fn set_report_order(&self, _client: u64, _surface: SurfaceId, _report_order: u64) {}

    fn sizing_identity(&self, _client: u64) -> Option<ClientSizingIdentity> {
        None
    }

    fn send_size_state(
        &self,
        _surface: SurfaceId,
        _runtime: SurfaceId,
        _size_state: &TerminalSizingState,
    ) {
    }

    fn supports_capability(&self, _client: u64, _capability: &str) -> bool {
        false
    }

    fn any_client_supports(&self, _capability: &str) -> bool {
        false
    }

    fn list_json(&self, _requesting_client: u64) -> Value {
        serde_json::json!([])
    }

    #[cfg(unix)]
    fn remote_machine_catalog(
        &self,
        _keep: &dyn Fn(&str, &str) -> bool,
    ) -> Option<(u64, Vec<Value>)> {
        None
    }

    fn notify_client_presence(&self) {}

    fn main_frontend_connected(&self) -> bool {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clients
            .values()
            .any(|c| c.main_frontend)
    }

    fn frontend_seen(&self) -> bool {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).frontend_seen
    }

    fn kept_seat_ended(&self, _connections: &crate::diagnostics::ConnectionStats) {}

    fn begin_daemon_handoff(&self, _requesting_client: u64, _force: bool) -> anyhow::Result<()> {
        Ok(())
    }

    fn cancel_daemon_handoff(&self, _requesting_client: u64) -> bool {
        false
    }

    fn commit_daemon_handoff_after_ack(
        &self,
        _requesting_client: u64,
        acknowledge: Box<dyn FnOnce() -> std::io::Result<()> + '_>,
    ) -> anyhow::Result<()> {
        acknowledge()?;
        Ok(())
    }

    fn daemon_handoff_in_progress(&self) -> bool {
        false
    }

    fn daemon_handoff_committed(&self) -> bool {
        false
    }

    fn daemon_handoff_held_by(&self, _client: u64) -> bool {
        false
    }

    #[cfg(any(test, feature = "test-support"))]
    fn set_input_lane_for_test(&self, _on: bool) {}

    #[cfg(any(test, feature = "test-support"))]
    fn attach_test_stream(&self, surface: SurfaceId) -> u64 {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.next_id += 1;
        let id = state.next_id;
        let mut client = StubClient::default();
        client.attached.insert(surface);
        state.clients.insert(id, client);
        *state.attach_epochs.entry(surface).or_insert(0) += 1;
        id
    }

    #[cfg(any(test, feature = "test-support"))]
    fn note_test_frontend(&self) {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).frontend_seen = true;
    }

    #[cfg(any(test, feature = "test-support"))]
    fn connect_test_frontend(&self) -> u64 {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.next_id += 1;
        let id = state.next_id;
        state.clients.insert(id, StubClient { attached: HashSet::new(), main_frontend: true });
        state.frontend_seen = true;
        id
    }

    #[cfg(any(test, feature = "test-support"))]
    fn detach_test_client(&self, client: u64) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let Some(removed) = state.clients.remove(&client) else {
            return;
        };
        let had_attached = !removed.attached.is_empty();
        for surface in removed.attached {
            *state.attach_epochs.entry(surface).or_insert(0) += 1;
        }
        if had_attached && let Some(waker) = state.detach_waker.as_ref() {
            waker();
        }
    }
}

impl crate::mux::Mux {
    /// Number of connected clients, of any role.
    pub fn client_count(&self) -> usize {
        self.clients.client_count()
    }
}
