//! What the mux asks of the daemon's connection table (RFD 0174 slice 5, step 3i).
//!
//! The table itself (`server::ClientRegistry`) holds every connection's writer, streams and
//! transport, so it stays in `server`. The mux, its sizing, reaping and handoff code, and the
//! hosts outside `server` reach it only through [`ClientsPort`], which `server` implements.
//! `server` code reads the concrete table with `Mux::control_clients()`, so its calls stay
//! statically dispatched; the port's calls are one virtual call each (the timing test in
//! `server/client_registry/port_tests.rs` reads both sides).

use std::collections::{HashMap, HashSet};

use serde_json::Value;

use crate::SurfaceId;
use crate::mux::{ClientSizeUpdate, ClientSizingIdentity};
use crate::sizing_policy::TerminalSizingState;

/// The connection table's calls that code outside `server` makes. Each method is the
/// `ClientRegistry` method of the same name; closures are boxed or borrowed so the trait stays
/// object safe.
pub(crate) trait ClientsPort: Send + Sync {
    /// The implementing table, for `server`'s `Mux::control_clients()`.
    fn as_any(&self) -> &dyn std::any::Any;

    /// Connected clients, of any role.
    fn client_count(&self) -> usize;
    /// Clients attached to at least one surface whose `set-client-info` kind is one of `kinds`
    /// (the activity stream's person count).
    fn attached_person_count(&self, kinds: &[&str]) -> usize;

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

    // Tests outside `server` (RFD 0174 step 5b): each is the registry's test helper of the same name.
    #[cfg(test)]
    fn set_input_lane_for_test(&self, on: bool);
    #[cfg(test)]
    fn attach_test_stream(&self, surface: SurfaceId) -> u64;
    #[cfg(test)]
    fn note_test_frontend(&self);
    #[cfg(test)]
    fn connect_test_frontend(&self) -> u64;
    #[cfg(test)]
    fn detach_test_client(&self, client: u64);
}

impl crate::mux::Mux {
    /// Number of connected clients, of any role.
    pub fn client_count(&self) -> usize {
        self.clients.client_count()
    }
}
