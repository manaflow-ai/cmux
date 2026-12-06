//! `server`'s side of [`ClientsPort`]: each call is the registry's own method of the same name.

use std::collections::{HashMap, HashSet};

use serde_json::Value;

use super::ClientRegistry;
use cmux_tui_core::SurfaceId;
use cmux_tui_core::clients_port::ClientsPort;
use cmux_tui_core::mux::{ClientSizeUpdate, ClientSizingIdentity};
use cmux_tui_core::sizing_policy::TerminalSizingState;

pub(crate) trait MuxControlClientsExt {
    /// The connection table itself, for `server` (statically dispatched). Code outside `server` calls
    /// `Mux::clients`, the port.
    fn control_clients(&self) -> &ClientRegistry;
}

impl MuxControlClientsExt for cmux_tui_core::Mux {
    fn control_clients(&self) -> &ClientRegistry {
        crate::server::hooks::install_hooks();
        if let Some(registry) = self
            .clients
            .get_or_init_real()
            .and_then(|c| c.as_any().downcast_ref::<ClientRegistry>())
        {
            return registry;
        }
        detached_registry()
    }
}

/// An empty table that nothing registers in, for a mux whose port is not a `ClientRegistry`. The only mux
/// constructor (mux/construct.rs) builds the port from a `ClientRegistry`, so no daemon reads this; it
/// keeps `control_clients()` panic-free (plans/cmux-next/rust-panic-free.md).
fn detached_registry() -> &'static ClientRegistry {
    static DETACHED: std::sync::OnceLock<ClientRegistry> = std::sync::OnceLock::new();
    DETACHED.get_or_init(|| {
        eprintln!("cmux-tui: the mux's connection table is not a ClientRegistry; server calls see no clients");
        ClientRegistry::new(
            std::sync::Arc::new(cmux_tui_core::rds_switch::InputLaneSwitch::from_env()),
            std::sync::Arc::default(),
            std::sync::Arc::default(),
        )
    })
}

impl ClientsPort for ClientRegistry {
    fn as_any(&self) -> &dyn std::any::Any {
        self
    }

    fn client_count(&self) -> usize {
        ClientRegistry::client_count(self)
    }

    fn contains(&self, client: u64) -> bool {
        ClientRegistry::contains(self, client)
    }

    fn client_info(&self, client: u64) -> Option<(Option<String>, Option<String>)> {
        ClientRegistry::client_info(self, client)
    }

    fn is_attached_to(&self, client: u64, surface: SurfaceId) -> bool {
        ClientRegistry::is_attached_to(self, client, surface)
    }

    fn attached_client_ids_for_surface(&self, surface: SurfaceId) -> HashSet<u64> {
        ClientRegistry::attached_client_ids_for_surface(self, surface)
    }

    fn attached_client_ids_by_surface(&self) -> HashMap<SurfaceId, HashSet<u64>> {
        ClientRegistry::attached_client_ids_by_surface(self)
    }

    fn attach_observation(&self, surfaces: &[SurfaceId]) -> (bool, u64) {
        ClientRegistry::attach_observation(self, surfaces)
    }

    fn forget_surface_attach_epoch(&self, surface: SurfaceId) {
        ClientRegistry::forget_surface_attach_epoch(self, surface);
    }

    fn surface_attachment_is_retired_without_current(
        &self,
        client: u64,
        surface: SurfaceId,
    ) -> bool {
        ClientRegistry::surface_attachment_is_retired_without_current(self, client, surface)
    }

    fn set_detach_waker(&self, waker: Box<dyn Fn() + Send + Sync + 'static>) {
        ClientRegistry::set_detach_waker(self, waker);
    }

    fn record_size(
        &self,
        client: u64,
        surface: SurfaceId,
        cols: u16,
        rows: u16,
    ) -> anyhow::Result<Option<ClientSizeUpdate>> {
        ClientRegistry::record_size(self, client, surface, cols, rows)
    }

    fn restore_size(&self, client: u64, surface: SurfaceId, size: Option<(u16, u16)>) {
        ClientRegistry::restore_size(self, client, surface, size);
    }

    fn restore_size_and_report_order(
        &self,
        client: u64,
        surface: SurfaceId,
        size: Option<(u16, u16)>,
        report_order: Option<u64>,
    ) {
        ClientRegistry::restore_size_and_report_order(self, client, surface, size, report_order);
    }

    fn set_report_order(&self, client: u64, surface: SurfaceId, report_order: u64) {
        ClientRegistry::set_report_order(self, client, surface, report_order);
    }

    fn sizing_identity(&self, client: u64) -> Option<ClientSizingIdentity> {
        ClientRegistry::sizing_identity(self, client)
    }

    fn send_size_state(
        &self,
        surface: SurfaceId,
        runtime: SurfaceId,
        size_state: &TerminalSizingState,
    ) {
        ClientRegistry::send_size_state(self, surface, runtime, size_state);
    }

    fn supports_capability(&self, client: u64, capability: &str) -> bool {
        ClientRegistry::supports_capability(self, client, capability)
    }

    fn any_client_supports(&self, capability: &str) -> bool {
        ClientRegistry::any_client_supports(self, capability)
    }

    fn list_json(&self, requesting_client: u64) -> Value {
        ClientRegistry::list_json(self, requesting_client)
    }

    #[cfg(unix)]
    fn remote_machine_catalog(
        &self,
        keep: &dyn Fn(&str, &str) -> bool,
    ) -> Option<(u64, Vec<Value>)> {
        ClientRegistry::remote_machine_catalog(self, keep)
    }

    fn notify_client_presence(&self) {
        ClientRegistry::notify_client_presence(self);
    }

    fn main_frontend_connected(&self) -> bool {
        ClientRegistry::main_frontend_connected(self)
    }

    fn frontend_seen(&self) -> bool {
        ClientRegistry::frontend_seen(self)
    }

    fn kept_seat_ended(&self, connections: &cmux_tui_core::diagnostics::ConnectionStats) {
        ClientRegistry::kept_seat_ended(self, connections);
    }

    fn begin_daemon_handoff(&self, requesting_client: u64, force: bool) -> anyhow::Result<()> {
        ClientRegistry::begin_daemon_handoff(self, requesting_client, force)
    }

    fn cancel_daemon_handoff(&self, requesting_client: u64) -> bool {
        ClientRegistry::cancel_daemon_handoff(self, requesting_client)
    }

    fn commit_daemon_handoff_after_ack(
        &self,
        requesting_client: u64,
        acknowledge: Box<dyn FnOnce() -> std::io::Result<()> + '_>,
    ) -> anyhow::Result<()> {
        ClientRegistry::commit_daemon_handoff_after_ack(self, requesting_client, acknowledge)
    }

    fn daemon_handoff_in_progress(&self) -> bool {
        ClientRegistry::daemon_handoff_in_progress(self)
    }

    fn daemon_handoff_committed(&self) -> bool {
        ClientRegistry::daemon_handoff_committed(self)
    }

    fn daemon_handoff_held_by(&self, client: u64) -> bool {
        ClientRegistry::daemon_handoff_held_by(self, client)
    }

    #[cfg(any(test, feature = "test-support"))]
    fn set_input_lane_for_test(&self, on: bool) {
        ClientRegistry::set_input_lane_for_test(self, on);
    }

    #[cfg(any(test, feature = "test-support"))]
    fn attach_test_stream(&self, surface: SurfaceId) -> u64 {
        ClientRegistry::attach_test_stream(self, surface)
    }

    #[cfg(any(test, feature = "test-support"))]
    fn note_test_frontend(&self) {
        ClientRegistry::note_test_frontend(self);
    }

    #[cfg(any(test, feature = "test-support"))]
    fn connect_test_frontend(&self) -> u64 {
        ClientRegistry::connect_test_frontend(self)
    }

    #[cfg(any(test, feature = "test-support"))]
    fn detach_test_client(&self, client: u64) {
        ClientRegistry::detach_test_client(self, client);
    }
}

#[cfg(test)]
#[path = "port_tests.rs"]
mod tests;
