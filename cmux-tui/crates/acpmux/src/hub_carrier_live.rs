//! The circuits open between this machine and the person's others, and what ends them while
//! they run: the
//! hub's address book or the platform no longer lists the machine, the platform has said nothing for a whole
//! [`Timings::lapse`], or the consent behind a session circuit went off
//! (`SessionGate::still_admits`). Every incoming circuit, over the relay, a direct connection or
//! iroh, holds one [`Seat`] from its handshake to its end ([`HubCarrier::seat`]). So does every
//! circuit this machine dialed ([`HubCarrier::dialed`]), which ends with its machine's removal
//! alone.
//!
//! [`Timings::lapse`]: super::Timings::lapse

use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote::link::{FrameLink, LinkError};
use tokio::sync::watch;

use super::HubCarrier;
use super::peers::Asked;

/// The circuits one machine key may hold here at once. A machine's daemon keeps one or two
/// circuits and opens a stream on them for each window and chat; the rest is room for plain
/// circuits and for ones whose far end vanished and that nothing has closed yet. One relay
/// registration serves 64 circuits in all (`MAX_RELAY_INCOMING_TASKS`), so no single machine
/// takes every place.
pub(super) const CIRCUITS_PER_MACHINE: usize = 32;
/// The streams one machine key may hold here at once, on all its kept circuits: each window,
/// chat, port and copy is one.
pub(super) const STREAMS_PER_MACHINE: usize = 512;
/// At the limit, a circuit that said nothing for this long gives its place to a new one: a kept
/// circuit is pinged every 30 s, so its far end is gone.
const SILENT: Duration = Duration::from_secs(180);
/// The longest wait between two looks at the live circuits; an answer of the platform wakes the
/// watch at once.
const LOOK: Duration = Duration::from_secs(10);

fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: std::sync::OnceLock<cmux_scope::Scope> = std::sync::OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("hub carrier live circuits"))
}

/// One live circuit with another machine.
pub(crate) struct Seat {
    key: [u8; 32],
    /// This machine opened it.
    dialed: bool,
    /// The last answer of the platform that listed the machine.
    listed: Mutex<Asked>,
    heard: Mutex<Instant>,
    streams: AtomicUsize,
    ended: watch::Sender<Option<&'static str>>,
}

impl Seat {
    fn new(key: [u8; 32], dialed: bool, listed: Asked) -> Arc<Self> {
        Arc::new(Self {
            key,
            dialed,
            listed: Mutex::new(listed),
            heard: Mutex::new(Instant::now()),
            streams: AtomicUsize::new(0),
            ended: watch::channel(None).0,
        })
    }

    /// Waits until the circuit must end, and says why.
    pub(crate) async fn ended(&self) -> &'static str {
        let mut ended = self.ended.subscribe();
        loop {
            if let Some(why) = *ended.borrow_and_update() {
                return why;
            }
            // The sender is this seat's own, so it is there while this waits.
            if ended.changed().await.is_err() {
                std::future::pending::<()>().await;
            }
        }
    }

    fn end(&self, why: &'static str) {
        self.ended.send_if_modified(|ended| {
            let first = ended.is_none();
            ended.get_or_insert(why);
            first
        });
    }

    fn silent_for(&self) -> Duration {
        self.heard.lock().unwrap_or_else(|e| e.into_inner()).elapsed()
    }

    fn listed(&self) -> Asked {
        *self.listed.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// The circuits and session streams open now, and whether each one's watch runs.
pub(super) struct Live {
    /// The carrier this is of, for the watches and the places.
    carrier: Weak<HubCarrier>,
    /// The ones not seated yet.
    pub(super) knocks: Arc<super::knocks::Knocks>,
    circuits: Mutex<Table<Arc<Seat>>>,
    sessions: Mutex<Table<watch::Sender<bool>>>,
}

impl Live {
    pub(super) fn new(carrier: Weak<HubCarrier>) -> Self {
        Self {
            carrier,
            knocks: Arc::default(),
            circuits: Mutex::default(),
            sessions: Mutex::default(),
        }
    }
}

struct Table<T> {
    next: u64,
    rows: HashMap<u64, T>,
    watched: bool,
}

impl<T> Default for Table<T> {
    fn default() -> Self {
        Self { next: 0, rows: HashMap::new(), watched: false }
    }
}

impl<T> Table<T> {
    /// Adds `row`: its id, and whether a watch must start for the table.
    fn add(&mut self, row: T) -> (u64, bool) {
        let id = self.next;
        self.next += 1;
        self.rows.insert(id, row);
        (id, !std::mem::replace(&mut self.watched, true))
    }

    /// False, and the watch over, once the table is empty.
    fn still_watched(&mut self) -> bool {
        self.watched = !self.rows.is_empty();
        self.watched
    }
}

/// A circuit's place in [`Live`], and its link: every read of it marks the circuit heard, and an
/// ended circuit reads as closed. The place is free once the link closes or its last copy goes.
#[derive(Clone)]
pub(crate) struct SeatedLink {
    link: Arc<dyn FrameLink>,
    place: Arc<Place>,
}

struct Place {
    carrier: Weak<HubCarrier>,
    id: u64,
    seat: Arc<Seat>,
}

impl Drop for Place {
    fn drop(&mut self) {
        self.free();
    }
}

impl Place {
    fn free(&self) {
        if let Some(carrier) = self.carrier.upgrade() {
            let mut circuits = carrier.live.circuits.lock().unwrap_or_else(|e| e.into_inner());
            circuits.rows.remove(&self.id);
        }
    }
}

impl SeatedLink {
    pub(crate) fn seat(&self) -> &Arc<Seat> {
        &self.place.seat
    }
}

#[async_trait]
impl FrameLink for SeatedLink {
    fn description(&self) -> &str {
        self.link.description()
    }
    fn maximum_frame_bytes(&self) -> usize {
        self.link.maximum_frame_bytes()
    }
    fn terminal_control_drain_active(&self) -> bool {
        self.link.terminal_control_drain_active()
    }
    fn frame_version(&self) -> u8 {
        self.link.frame_version()
    }
    fn closed_by(&self) -> Option<String> {
        self.link.closed_by()
    }
    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        if self.place.seat.ended.borrow().is_some() {
            return Err(LinkError::Closed);
        }
        self.link.send(frame).await
    }
    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        let received = tokio::select! {
            biased;
            _ = self.place.seat.ended() => return Err(LinkError::Closed),
            received = self.link.receive() => received,
        };
        *self.place.seat.heard.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
        received
    }
    async fn close(&self) -> Result<(), LinkError> {
        self.place.free();
        self.link.close().await
    }
}

/// One stream of a kept circuit, counted against its machine until it drops.
pub(crate) struct StreamPlace(Arc<Seat>);

impl Drop for StreamPlace {
    fn drop(&mut self) {
        self.0.streams.fetch_sub(1, Ordering::SeqCst);
    }
}

/// A session circuit or stream admitted on this machine's consent, until it drops.
pub(crate) struct SessionPlace {
    carrier: Weak<HubCarrier>,
    id: u64,
    off: watch::Receiver<bool>,
}

impl SessionPlace {
    /// Waits until the consent the circuit was admitted on is off.
    pub(crate) async fn withdrawn(&self) {
        let mut off = self.off.clone();
        if off.wait_for(|off| *off).await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

impl Drop for SessionPlace {
    fn drop(&mut self) {
        if let Some(carrier) = self.carrier.upgrade() {
            let mut sessions = carrier.live.sessions.lock().unwrap_or_else(|e| e.into_inner());
            sessions.rows.remove(&self.id);
        }
    }
}

impl HubCarrier {
    /// The place of a circuit on `link` that the machine with `key` proved itself on, admitted
    /// on the platform's answer `listed`; the link back when the machine holds
    /// [`CIRCUITS_PER_MACHINE`] already.
    pub(super) fn seat(
        &self,
        link: Arc<dyn FrameLink>,
        key: [u8; 32],
        listed: Asked,
    ) -> Result<SeatedLink, Arc<dyn FrameLink>> {
        let seat = Seat::new(key, false, listed);
        let (id, watch) = {
            let mut circuits = self.live.circuits.lock().unwrap_or_else(|e| e.into_inner());
            let held: Vec<&Arc<Seat>> = circuits
                .rows
                .values()
                .filter(|other| other.key == key && !other.dialed)
                .filter(|other| other.ended.borrow().is_none())
                .collect();
            if held.len() >= CIRCUITS_PER_MACHINE {
                match held.iter().max_by_key(|other| other.silent_for()) {
                    Some(gone) if gone.silent_for() >= SILENT => {
                        gone.end("the machine opened another in its place");
                    }
                    _ => return Err(link),
                }
            }
            circuits.add(seat.clone())
        };
        Ok(self.placed(link, id, seat, watch))
    }

    /// How many more circuits the machine with `key` may hold here.
    pub(super) fn room(&self, key: &[u8; 32]) -> usize {
        let circuits = self.live.circuits.lock().unwrap_or_else(|e| e.into_inner());
        let held = circuits.rows.values().filter(|seat| !seat.dialed && seat.key == *key).count();
        CIRCUITS_PER_MACHINE.saturating_sub(held)
    }

    /// The link of a circuit this machine just opened to `daemon`, with its place: it ends once
    /// `daemon` is no longer one of this person's machines. How long the platform has said
    /// nothing never ends it: the far machine decides that for the circuits it admitted.
    pub(super) fn dialed(&self, daemon: &str, link: impl FrameLink + 'static) -> SeatedLink {
        // A dial pins its machine's key, so `daemon` is one.
        let key = super::key_bytes(daemon).unwrap_or_default();
        let seat = Seat::new(key, true, Asked::now());
        let (id, watch) = {
            let mut circuits = self.live.circuits.lock().unwrap_or_else(|e| e.into_inner());
            circuits.add(seat.clone())
        };
        self.placed(Arc::new(link), id, seat, watch)
    }

    /// Why `daemon` is not dialed now, when it was removed from this person's account.
    pub(super) fn refuse_removed(&self, daemon: &str) -> Result<(), String> {
        let removed = super::key_bytes(daemon).is_some_and(|key| self.allowed.held().removed(&key));
        if removed {
            return Err("machine.not_found: the machine was removed from this account".into());
        }
        Ok(())
    }

    fn placed(
        &self,
        link: Arc<dyn FrameLink>,
        id: u64,
        seat: Arc<Seat>,
        watch: bool,
    ) -> SeatedLink {
        let carrier = self.live.carrier.clone();
        if watch {
            scope().spawn_named(
                "hub carrier live circuits",
                watch_circuits(carrier.clone(), self.allowed.clone()),
            );
        } else {
            // An answer that came between the circuit's opening and this place is looked at now.
            self.allowed.changed.notify_one();
        }
        SeatedLink { link, place: Arc::new(Place { carrier, id, seat }) }
    }

    /// A place for one more stream on `seat`'s circuit, unless its machine holds
    /// [`STREAMS_PER_MACHINE`] already.
    pub(super) fn stream_place(&self, seat: &Arc<Seat>) -> Option<StreamPlace> {
        let circuits = self.live.circuits.lock().unwrap_or_else(|e| e.into_inner());
        let open: usize = circuits
            .rows
            .values()
            .filter(|other| other.key == seat.key)
            .map(|other| other.streams.load(Ordering::SeqCst))
            .sum();
        // Counted under the table's lock, so two circuits of one machine never both take the last.
        (open < STREAMS_PER_MACHINE).then(|| {
            seat.streams.fetch_add(1, Ordering::SeqCst);
            StreamPlace(seat.clone())
        })
    }

    /// The place of a session circuit the session gate just admitted.
    pub(super) fn session_place(&self) -> SessionPlace {
        let (sender, off) = watch::channel(false);
        let mut sessions = self.live.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let (id, watch) = sessions.add(sender);
        drop(sessions);
        if watch {
            scope().spawn_named(
                "hub carrier session consent",
                watch_consent(self.live.carrier.clone(), self.timings.consent_check),
            );
        }
        SessionPlace { carrier: self.live.carrier.clone(), id, off }
    }

    /// Ends the circuits of each machine a newer answer does not list, and of each one no answer
    /// listed for a whole lapse.
    fn end_unlisted(&self) {
        let circuits = self.live.circuits.lock().unwrap_or_else(|e| e.into_inner());
        let held = self.allowed.held();
        for seat in circuits.rows.values() {
            if held.removed(&seat.key) {
                seat.end("the machine was removed from this person's account");
                continue;
            }
            if !seat.dialed && held.targets.holds(&seat.key) {
                seat.end("the machine is target only");
                continue;
            }
            if held.asked.is_some_and(|asked| asked.after(&seat.listed())) {
                let Some(listed) = held.listed(&seat.key) else {
                    seat.end("the machine is no longer one of this person's");
                    continue;
                };
                let mut last = seat.listed.lock().unwrap_or_else(|e| e.into_inner());
                if listed.after(&last) {
                    *last = listed;
                }
            }
            let listed = seat.listed();
            let lapse = self.lapse_of(&held, &listed);
            if !seat.dialed && lapse.is_some_and(|lapse| listed.age() > lapse) {
                seat.end(
                    "the platform has not said for too long that the machine is this person's",
                );
            }
        }
    }

    /// The age of the oldest answer a live circuit rests on.
    fn oldest_listing(&self) -> Duration {
        let circuits = self.live.circuits.lock().unwrap_or_else(|e| e.into_inner());
        circuits.rows.values().map(|seat| seat.listed().age()).max().unwrap_or_default()
    }
}

fn chance() -> f32 {
    let mut byte = [0u8; 1];
    // Without randomness the asks only keep the shorter pace.
    let _ = getrandom::fill(&mut byte);
    f32::from(byte[0]) / 255.0
}

/// Looks at the live circuits after each answer of the platform and every [`LOOK`], until there
/// are none. It asks the platform again every 30 to 60 s ([`HubCarrier::ask_due`]), as the
/// registration does so only every 200 s: an outage then begins with most of a lapse left.
async fn watch_circuits(carrier: Weak<HubCarrier>, allowed: Arc<super::peers::Allowed>) {
    let mut chance = chance();
    loop {
        let look = {
            let Some(carrier) = carrier.upgrade() else { return };
            // A pausing machine makes no call (`pause_quiet.rs`), and judges after it resumed.
            if !crate::pause_quiet::quiet() {
                if carrier.ask_due(carrier.oldest_listing(), chance) {
                    chance = self::chance();
                    carrier.ask_for_peers().await;
                }
                carrier.end_unlisted();
            }
            if !carrier.live.circuits.lock().unwrap_or_else(|e| e.into_inner()).still_watched() {
                return;
            }
            LOOK.min(carrier.timings.lapse / 10)
        };
        tokio::select! {
            () = allowed.changed.notified() => {}
            () = tokio::time::sleep(look) => {}
        }
    }
}

/// Reads the consent every `every` while a session circuit is open, and ends them all once it is
/// off.
async fn watch_consent(carrier: Weak<HubCarrier>, every: Duration) {
    loop {
        tokio::time::sleep(every).await;
        let Some(carrier) = carrier.upgrade() else { return };
        let open: Vec<u64> = {
            let mut sessions = carrier.live.sessions.lock().unwrap_or_else(|e| e.into_inner());
            if !sessions.still_watched() {
                return;
            }
            sessions.rows.keys().copied().collect()
        };
        let on = match carrier.session_gate() {
            Some(gate) => gate.still_admits().await,
            None => false,
        };
        if on {
            continue;
        }
        // Only the ones open before the read: a later one was admitted on a later consent.
        let sessions = carrier.live.sessions.lock().unwrap_or_else(|e| e.into_inner());
        for id in open {
            if let Some(session) = sessions.rows.get(&id) {
                session.send_replace(true);
            }
        }
    }
}
