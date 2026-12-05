//! Attach (cloud-app.md 3.3 and 3.4): the link supervisor, the attach ops
//! (`cloud.machine.connect`, `cloud.machine.disconnect`,
//! `cloud.rescue.open`) and [`Attach`], the attach state the server owns.

mod argv;
pub(crate) mod carrier;
mod channel;
pub mod config;
pub mod dial;
pub(crate) mod info;
pub(crate) mod ops;
mod park;
mod spawner;
mod supervisor;

pub use argv::{
    LinkCommand, LinkLine, LinkPaths, dial_failed_line, link_command, parse_line, ready_line,
};
pub use carrier::CarrierSpawner;
pub use channel::{Carrier, CarrierEvent, channel_id};
pub use spawner::{LinkEvents, LinkProcess, LinkProcessEvent, LinkSpawner, LinkTag, LinkWake};
pub use supervisor::{CONNECTOR_KIND, LinkFailure, LinkState, LinkSupervisor, READY_DEADLINE};

use crate::app_env::AppEnv;
use crate::connector::LinkHandle;
use crate::rescue::{MissingRescueRoute, RescueBackend, RescueTransport};
use cmux_terminal_iface::{BackendId, ByteTerminal, ConnectorEvent, LocalId, check_kinds};
use std::collections::{BTreeMap, BTreeSet, VecDeque};

/// Link events each side holds until it takes them. A side that never
/// takes them (no daemon connector) loses the oldest, never memory.
const MAX_HELD_LINK_EVENTS: usize = 1024;

fn hold<T>(queue: &mut VecDeque<T>, item: T, side: &str) {
    if queue.len() == MAX_HELD_LINK_EVENTS {
        queue.pop_front();
        eprintln!("cmux-cloud: dropped the oldest held link event of the {side}");
    }
    queue.push_back(item);
}

/// The connector's implementation id (`app:cmux/cloud/machine`).
pub const CONNECTOR_ID: &str = "machine";

/// Everything attach owns inside the server: links, the connector identity,
/// the rescue backend and its open terminals.
pub struct Attach {
    pub(crate) supervisor: LinkSupervisor,
    /// The link details from the host (`cmux.host.link.get`). Until they
    /// are `Ready`, connect answers a typed error.
    pub(crate) link: config::LinkConfig,
    /// The Mac app's carrier socket of each machine (super::dial), so a
    /// link-details change respawns a live link without a new ask.
    pub(crate) upstreams: BTreeMap<String, std::path::PathBuf>,
    /// Machines whose paused dial already got its one start (cleared when
    /// a link comes up).
    pub(crate) paused_restarts: BTreeSet<String>,
    /// `cloud.machine.connect_info` answers by machine (info::InfoCache).
    pub(crate) infos: info::InfoCache,
    /// Cached owner answers are scoped to a link generation and the current
    /// authenticated identity epoch. They avoid a Cloud read on every
    /// connect over an already-up carrier.
    pub(crate) owner_answers: BTreeMap<String, (u64, u64, bool)>,
    /// The server's allowlisted environment.
    pub(crate) env: AppEnv,
    pub(crate) rescue: RescueBackend,
    pub(crate) rescue_terminals: BTreeMap<String, Box<dyn ByteTerminal>>,
    pub(crate) connector_id: BackendId,
    pub(crate) connector_kinds: Vec<LocalId>,
    /// Link events for the host lines (`cloud.link.changed`), not taken yet.
    host_link_events: VecDeque<CarrierEvent>,
    /// `end` events for the connector, not taken yet.
    connector_events: VecDeque<ConnectorEvent>,
    /// The connector's open link handles by channel (crate::connector).
    pub(crate) link_handles: BTreeMap<String, LinkHandle>,
    /// The serve loop never waits for a link: a connect parks its op
    /// instead (super::park). Off for direct callers, which wait.
    pub(crate) park_link_waits: bool,
    /// The link a connect just parked on, for the loop to pick up.
    pub(crate) parked: Option<(String, u64)>,
    /// The machine a connect just parked on until it runs, for the loop.
    pub(crate) parked_machine: Option<String>,
    /// The machine whose start (inside a connect) just failed, for the loop
    /// to retry or answer by crate::ops::lifecycle_retry.
    pub(crate) start_failed: Option<String>,
    /// Ops of the serve loop that wait for a link or a running machine
    /// (bounded).
    pub(crate) parked_ops: Vec<park::Parked>,
    /// The clock of the reads of a parked op's starting machine.
    pub(crate) wait_clock: std::sync::Arc<dyn crate::clock::Clock>,
    /// Wakes the serve loop (set by the loop; `None`: no loop).
    pub(crate) wake: Option<LinkWake>,
    /// Frame links on the host channel (`DataPlane::Frames`, crate::connector).
    pub(crate) frames: crate::connector::frames::FrameLinks,
    next_terminal: u64,
    next_attempt: u64,
}

impl Attach {
    /// `paths`: link details given directly (tests and embedders); `None`
    /// waits for the host's `cmux.host.link.get` answer.
    pub fn new(
        spawner: Box<dyn LinkSpawner>,
        paths: Option<LinkPaths>,
        rescue: Box<dyn RescueTransport>,
    ) -> Self {
        let kinds = vec![LocalId::new(CONNECTOR_KIND).expect("valid kind")];
        check_kinds(&kinds).expect("valid kinds");
        Self {
            supervisor: LinkSupervisor::new(spawner),
            link: paths.map_or(config::LinkConfig::Unrequested, config::LinkConfig::Ready),
            upstreams: BTreeMap::new(),
            paused_restarts: BTreeSet::new(),
            infos: info::InfoCache::default(),
            owner_answers: BTreeMap::new(),
            env: AppEnv::default(),
            rescue: RescueBackend::new(rescue),
            rescue_terminals: BTreeMap::new(),
            connector_id: BackendId::app(
                "cmux/cloud",
                &LocalId::new(CONNECTOR_ID).expect("valid id"),
            ),
            connector_kinds: kinds,
            host_link_events: VecDeque::new(),
            connector_events: VecDeque::new(),
            link_handles: BTreeMap::new(),
            park_link_waits: false,
            parked: None,
            parked_machine: None,
            start_failed: None,
            parked_ops: Vec::new(),
            wait_clock: std::sync::Arc::new(crate::clock::SystemClock),
            wake: None,
            frames: crate::connector::frames::FrameLinks::new(Box::new(
                crate::connector::port::UnixPortOpener,
            )),
            next_terminal: 0,
            next_attempt: 0,
        }
    }

    /// No link configuration and no rescue route: attach ops answer typed errors.
    pub fn unconfigured() -> Self {
        Self::new(Box::new(CarrierSpawner), None, Box::new(MissingRescueRoute))
    }

    /// The real link spawner and no rescue route; the link details come
    /// from the host (`cmux.host.link.get`), never from the environment.
    pub fn real() -> Self {
        Self::new(Box::new(CarrierSpawner), None, Box::new(MissingRescueRoute))
    }

    /// The clock of a parked connect's reads of its starting machine (tests
    /// fire it by hand).
    pub fn with_wait_clock(mut self, clock: std::sync::Arc<dyn crate::clock::Clock>) -> Self {
        self.wait_clock = clock;
        self
    }

    /// The clock of the `connect_info` cache (tests set their own time).
    pub fn with_info_clock(mut self, clock: std::sync::Arc<dyn crate::clock::Clock>) -> Self {
        self.infos.set_clock(clock);
        self
    }

    /// The opener of frame links' carrier ports (tests give a fake; the
    /// default connects to the carrier's local socket).
    pub fn with_carrier_ports(
        mut self,
        opener: Box<dyn crate::connector::port::PortOpener>,
    ) -> Self {
        self.frames = crate::connector::frames::FrameLinks::new(opener);
        self
    }

    /// The server's allowlisted environment (from the host's start).
    pub fn with_env(mut self, env: AppEnv) -> Self {
        self.env = env;
        self
    }

    pub fn env(&self) -> &AppEnv {
        &self.env
    }

    /// The one consumer of the supervisor's event queue: applies the link
    /// process events that arrived and gives each carrier event to both
    /// sides, the host lines and the connector. Only the loop thread (the
    /// owner of the server) calls it.
    pub(crate) fn drain_link_events(&mut self) {
        crate::connector::apply_link_closes(self);
        self.supervisor.pump();
        for event in self.supervisor.take_events() {
            // A link that went down or was revoked: its facts may be stale.
            match &event {
                CarrierEvent::Down { target, generation, retryable, reason, .. } => {
                    self.infos.forget(target);
                    self.owner_answers.remove(target);
                    let lost = cmux_terminal_iface::Lost::new(reason.clone(), *retryable);
                    self.frames.link_down(target, Some(*generation), &lost);
                }
                CarrierEvent::Revoked { target, reason, generation } => {
                    self.infos.forget(target);
                    self.owner_answers.remove(target);
                    let lost = cmux_terminal_iface::Lost::new(reason.clone(), false);
                    self.frames.link_down(target, *generation, &lost);
                }
                CarrierEvent::Up { .. } => {}
            }
            if let Some(end) = crate::connector::end_event(&event) {
                crate::connector::end_link_handle(&mut self.link_handles, &end);
                hold(&mut self.connector_events, end, "connector");
            }
            hold(&mut self.host_link_events, event, "host lines");
        }
    }

    /// Carrier events for the host lines since the last call, in order.
    pub(crate) fn take_host_link_events(&mut self) -> Vec<CarrierEvent> {
        self.drain_link_events();
        self.host_link_events.drain(..).collect()
    }

    /// `end` events for the connector since the last call, in order.
    pub(crate) fn take_connector_events(&mut self) -> Vec<ConnectorEvent> {
        self.drain_link_events();
        self.connector_events.drain(..).collect()
    }

    pub fn supervisor(&self) -> &LinkSupervisor {
        &self.supervisor
    }

    pub fn supervisor_mut(&mut self) -> &mut LinkSupervisor {
        &mut self.supervisor
    }

    pub fn rescue(&mut self) -> &mut RescueBackend {
        &mut self.rescue
    }

    /// An open rescue terminal (the daemon side drives it through the interface).
    pub fn rescue_terminal(&mut self, terminal: &str) -> Option<&mut Box<dyn ByteTerminal>> {
        self.rescue_terminals.get_mut(terminal)
    }

    pub(crate) fn rescue_route_available(&self) -> bool {
        self.rescue.available()
    }

    pub(crate) fn next_terminal_id(&mut self) -> String {
        self.next_terminal += 1;
        format!("rescue-{}", self.next_terminal)
    }

    /// A key part that is unique across server restarts (time, pid,
    /// counter), so a fallback start key never repeats an earlier one.
    pub(crate) fn attempt_nonce(&mut self) -> String {
        self.next_attempt += 1;
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        format!("{nanos:x}-{:x}-{}", std::process::id(), self.next_attempt)
    }
}
