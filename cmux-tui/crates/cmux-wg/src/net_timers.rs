//! The driver's WireGuard timer and probe operations (an `impl` block of
//! [`super::Driver`], kept apart from the I/O loop in `net.rs`).

use std::time::Duration;

use boringtun::noise::TunnResult;
use cmux_transport::classify::WG_DATA_MIN_LEN;
use cmux_transport::{DatagramClass, classify};
use tokio::time::Instant;

use super::Driver;
use crate::probing;
use crate::timers::{QuietKeepalive, SESSION_FRESH};
use crate::ultra_auto;
use crate::ultra_hello;
use crate::underlay::Underlay as _;

/// Waits before each repeat of the shutdown resets: 0.2, 0.4, 0.8 and 1.6 s
/// after shutdown.
const FAREWELL_WAITS: [Duration; 4] = [
    Duration::from_millis(200),
    Duration::from_millis(200),
    Duration::from_millis(400),
    Duration::from_millis(800),
];

/// The least time between two handshakes sent at once for a cookie reply
/// (see [`Driver::answer_cookie`]).
pub(super) const COOKIE_RETRY_SPACING: Duration = Duration::from_millis(250);

impl super::WgNet {
    /// Auto's repair data for a host to log: each turn with its cause, and the counters
    /// ([`crate::RepairWatch`]). Nothing is read per datagram.
    pub fn repair_watch(&self) -> crate::RepairWatch {
        crate::RepairWatch::new(&self.ultra)
    }
}

impl Driver {
    /// A reset is sent once and never retransmitted, and the driver ends
    /// right after it: one lost datagram would leave the peer's connection
    /// open until its keepalive gives up (60 s). Keep the session and the
    /// carrier for 1.6 s more and repeat the resets, each encrypted afresh
    /// (WireGuard drops a repeated counter). `shutdown` does not wait for it.
    pub(super) fn farewell(self, resets: Vec<Vec<u8>>) {
        if resets.is_empty() {
            return;
        }
        let Driver { mut tunn, mut underlay, mut scratch, .. } = self;
        tokio::spawn(async move {
            for wait in FAREWELL_WAITS {
                tokio::time::sleep(wait).await;
                for packet in &resets {
                    if let TunnResult::WriteToNetwork(encrypted) =
                        tunn.encapsulate(packet, &mut scratch)
                    {
                        underlay.send(encrypted);
                    }
                }
                underlay.flush();
            }
        });
    }

    /// End a pass: what it sent leaves, and so does its parity, except a bulk group's
    /// while the pacer holds data: it leaves at `pace_deadline` or as the peer acknowledges,
    /// and that pass adds to the group.
    pub(super) fn end_pass(&mut self) {
        self.underlay.hold_bulk(self.pace_deadline.is_some() || self.pacer.has_queued());
        self.underlay.flush();
    }

    /// Force one new handshake when the session sent data and nothing came
    /// back in time (see `crate::watchdog`).
    pub(super) fn run_watchdog(&mut self) {
        if !self.watchdog.fire(Instant::now(), self.pacer.srtt()) {
            return;
        }
        if let TunnResult::WriteToNetwork(packet) =
            self.tunn.format_handshake_initiation(&mut self.scratch, true)
        {
            self.underlay.send(packet);
            self.initiated_at = Some(Instant::now());
            self.handshake_retry.on_initiation(Instant::now(), false);
            self.schedule.on_activity(Instant::now());
        }
    }

    /// Send the initiation again while data waits for a session and its
    /// answer is overdue (see `crate::handshake_retry`).
    /// Not while a crossed handshake is held (`wait_for_handshake_until`):
    /// a new initiation would drop the state the peer's reply needs.
    pub(super) fn run_handshake_retry(&mut self) {
        let now = Instant::now();
        if self.wait_for_handshake_until.is_some_and(|end| now < end) {
            return;
        }
        if !self.handshake_retry.fire(now, self.pacer.srtt()) {
            return;
        }
        if self.tunn.time_since_last_handshake().is_some() || !self.underlay.has_peer() {
            return;
        }
        if let TunnResult::WriteToNetwork(packet) =
            self.tunn.format_handshake_initiation(&mut self.scratch, true)
        {
            self.underlay.send(packet);
            self.handshake_retry.on_initiation(now, false);
            self.schedule.on_activity(now);
        }
    }

    /// Send again, on the session the watchdog forced, what the silent
    /// session sent.
    pub(super) fn replay(&mut self, packets: Vec<Vec<u8>>) {
        for packet in packets {
            if let TunnResult::WriteToNetwork(encrypted) =
                self.tunn.encapsulate(&packet, &mut self.scratch)
            {
                self.underlay.send(encrypted);
            }
        }
    }

    pub(super) fn initiate_handshake(&mut self) {
        if !self.underlay.has_peer() {
            return;
        }
        if let TunnResult::WriteToNetwork(packet) =
            self.tunn.format_handshake_initiation(&mut self.scratch, false)
        {
            self.underlay.send(packet);
            self.initiated_at = Some(Instant::now());
            // `false` sends only when no handshake is in progress.
            self.handshake_retry.on_initiation(Instant::now(), true);
            self.schedule.on_activity(Instant::now());
        }
    }

    /// After a network change or a wake: drop expired sessions, then send
    /// a keepalive on a fresh session so the peer roams, or a new handshake
    /// initiation at once. A plain `encapsulate(&[])` would wait for the
    /// 5 s retry whenever a lost initiation is still "in progress".
    pub(super) fn reassert(&mut self) {
        self.schedule.on_tick(Instant::now());
        self.update_timers();
        let fresh = self.tunn.time_since_last_handshake().is_some_and(|age| age < SESSION_FRESH);
        let result = if fresh {
            self.tunn.encapsulate(&[], &mut self.scratch)
        } else {
            self.handshake_retry.on_initiation(Instant::now(), true);
            self.tunn.format_handshake_initiation(&mut self.scratch, true)
        };
        if let TunnResult::WriteToNetwork(packet) = result {
            self.underlay.send(packet);
            if !fresh {
                self.initiated_at = Some(Instant::now());
            }
        }
        self.schedule.on_activity(Instant::now());
    }

    /// The peer's rate limiter answered this side's latest handshake
    /// message with a cookie (boringtun has checked it and stored the cookie
    /// for MAC2). boringtun itself waits for its 5 s retry before sending a
    /// handshake that carries it, and until then nothing is answered: the
    /// queued data, and the stream dial waiting on it, sit there. Send that
    /// handshake now. Two peers that both initiate at once spend the 10 a
    /// second limit between them (each message comes in on every candidate
    /// path), so a hybrid dial meets the challenge without any attack. At
    /// most one such retry per [`COOKIE_RETRY_SPACING`], so a peer that
    /// keeps challenging gets at most four handshakes a second.
    pub(super) fn answer_cookie(&mut self, now: Instant) {
        if self.cookie_retry_at.is_some_and(|at| now.duration_since(at) < COOKIE_RETRY_SPACING) {
            return;
        }
        if let TunnResult::WriteToNetwork(packet) =
            self.tunn.format_handshake_initiation(&mut self.scratch, true)
        {
            self.cookie_retry_at = Some(now);
            self.underlay.send(packet);
            self.schedule.on_activity(now);
        }
    }

    /// Send this side's ultra hello when one is due and a session exists
    /// (see `crate::ultra_hello`). A hello never starts a session.
    pub(super) fn run_ultra_hello(&mut self) {
        let now = Instant::now();
        let Some(hello) = self.negotiation.due(now) else { return };
        let Some((local, remote)) = self.probe_route else { return };
        if self.tunn.time_since_last_handshake().is_none() {
            return;
        }
        let packet = ultra_hello::packet(local, remote, hello);
        let copy = self
            .negotiation
            .discovering()
            .then(|| ultra_hello::discovery_packet(local, remote, hello));
        for packet in std::iter::once(packet).chain(copy) {
            if let TunnResult::WriteToNetwork(encrypted) =
                self.tunn.encapsulate(&packet, &mut self.scratch)
            {
                self.underlay.send(encrypted);
            }
        }
        self.negotiation.sent(now);
    }

    /// Ultra mode's Auto: read the loss seen on the way in and the
    /// segments sent again, and when what Auto wants changed, send in it at
    /// once and tell the peer (the next `run_ultra_hello`).
    pub(super) fn run_ultra_auto(&mut self) {
        // Under the class rule for media, the side media goes to reports its
        // loss, since the sender's window sees only the other direction; the
        // peer's report reaches the underlay here, the pass after its hello.
        if crate::ultra::media_follows_class() {
            let lossy = self.underlay.trade_loss(self.negotiation.peer_lossy());
            self.negotiation.report_lossy(lossy);
        }
        let Some(auto) = self.auto.as_mut() else { return };
        let sample = self.underlay.take_loss();
        let resent = self.pacer.take_loss_resent(self.last_inbound);
        let was_on = auto.is_on();
        let spurious = self.pacer.take_spurious_resent();
        self.underlay.note_pass(sample, resent, spurious, self.pacer.held_most());
        let now = Instant::now();
        let changed = auto.observe(now, sample, resent) | auto.spurious(now, spurious);
        if !changed {
            return;
        }
        if was_on != auto.is_on() {
            self.underlay.note_auto(auto.is_on(), sample, resent);
        }
        let (mode, metered) = auto.wanted();
        self.negotiation.advertise(mode, metered);
        self.apply_ultra_mode();
    }

    /// Send in the mode agreed with the peer, capped when either network is
    /// metered.
    pub(super) fn apply_ultra_mode(&mut self) {
        if self.underlay.set_mode(self.negotiation.mode()) {
            self.stack.link_repairs_losses();
        }
        self.underlay.set_metered(self.negotiation.metered());
    }

    /// When the loop must wake for the next hello retry. Only while a
    /// session exists: with none, `run_ultra_hello` sends nothing, so an
    /// overdue retry would wake the loop at once, forever. The datagram
    /// that forms the next session wakes the loop, which resumes the
    /// retries.
    pub(super) fn hello_deadline(&self) -> Option<Instant> {
        if self.probe_route.is_none() || self.tunn.time_since_last_handshake().is_none() {
            return None;
        }
        self.negotiation.deadline()
    }

    /// Send due path probes while the session carries traffic; an idle
    /// session probes nothing, and neither does a held one (`WgNet::hold`):
    /// its peer is suspended on purpose, and a probe would only wake its
    /// radio, as a keepalive would. The first pass after the release
    /// probes again. Under the link's idle air gap, routine probes wait
    /// for its end unless this pass already sent something.
    pub(super) fn run_probes(&mut self) {
        let now = Instant::now();
        let mut off_path = Vec::new();
        let before = self.tunn.stats().1;
        self.underlay.hold_routine_probes(self.air_gap.floor(before));
        self.probe_deadline = if self.schedule.is_active(now) && self.stack.hold().is_none() {
            let (tunn, scratch) = (&mut self.tunn, &mut self.scratch);
            let route = self.probe_route;
            probing::send_due(tunn, &mut self.underlay, scratch, route, now, &mut off_path)
        } else {
            None
        };
        self.tell_off_path(&off_path);
        self.air_gap.probed((before, self.tunn.stats().1), now);
    }

    /// Right behind probes, on the data path: tell the peer which counters
    /// went out on their own paths, so its Auto does not take the ones a
    /// dead path loses for loss (`crate::ultra_auto`).
    pub(super) fn tell_off_path(&mut self, counters: &[u64]) {
        let Some((local, remote)) = self.probe_route else { return };
        for packet in ultra_auto::off_path_packets(local, remote, counters) {
            if let TunnResult::WriteToNetwork(encrypted) =
                self.tunn.encapsulate(&packet, &mut self.scratch)
            {
                self.underlay.send(encrypted);
            }
        }
    }

    /// Run boringtun's timers on any event a tick or more after the last
    /// run, not only when the schedule had one due: after an idle period or
    /// a stopped process boringtun's view of time is stale, and an expired
    /// session must be dropped before anything is encrypted with it. This
    /// adds no wakeup; it only runs when something else woke the driver.
    pub(super) fn catch_up_timers(&mut self) {
        let now = Instant::now();
        if self.schedule.due(now) {
            self.schedule.on_tick(now);
            self.update_timers();
        }
    }

    pub(super) fn update_timers(&mut self) {
        if let TunnResult::WriteToNetwork(packet) = self.tunn.update_timers(&mut self.scratch) {
            // A held tunnel's peer is suspended on purpose (`WgNet::hold`):
            // its keepalives, persistent or passive, would only wake its
            // radio. Not sending one is a lost datagram to boringtun.
            if self.stack.hold().is_some() && packet.len() == WG_DATA_MIN_LEN {
                return;
            }
            let retry = classify(packet) == DatagramClass::WireGuardInitiation;
            // Nor does its silence start a handshake: boringtun rekeys when
            // its last data went unanswered for 15 s (KEEPALIVE +
            // REKEY_TIMEOUT), and a held peer answers nothing on purpose, so
            // it would retry every 5 s for 90 s at a suspended phone. The
            // session still carries what the owner writes; once it is no
            // longer fresh, or at the release, the handshake goes as usual.
            let fresh =
                self.tunn.time_since_last_handshake().is_some_and(|age| age < SESSION_FRESH);
            if retry && fresh && self.stack.hold().is_some() {
                return;
            }
            // A handshake retry keeps the timers running until boringtun
            // gives up; a keepalive alone does not.
            self.underlay.send(packet);
            if let Some(keepalive) = &mut self.quiet_keepalive {
                keepalive.sent(Instant::now());
            }
            if retry {
                self.handshake_retry.on_initiation(Instant::now(), false);
                self.schedule.on_activity(Instant::now());
            }
        }
        self.send_quiet_keepalive();
    }

    /// `WgNet::set_air_floor`: the quiet keepalive's interval becomes the
    /// shorter of the persistent keepalive and `floor`.
    pub(super) fn set_air_floor(&mut self, floor: Option<Duration>) {
        let persistent = self
            .config
            .persistent_keepalive
            .filter(|seconds| *seconds > 0)
            .map(|seconds| Duration::from_secs(seconds.into()));
        let every = match (persistent, floor) {
            (Some(persistent), Some(floor)) => Some(persistent.min(floor)),
            (one, other) => one.or(other),
        };
        match (&mut self.quiet_keepalive, every) {
            (Some(keepalive), Some(every)) => keepalive.set_every(every),
            (slot, every) => *slot = every.map(|every| QuietKeepalive::new(every, Instant::now())),
        }
        self.schedule.set_persistent_keepalive(
            self.quiet_keepalive.is_some() && self.stack.hold().is_none(),
        );
    }

    /// The persistent keepalive: an empty data datagram once an interval has
    /// passed with nothing sent through the session, so a NAT binding never
    /// sees a longer gap than the configured interval. Anything else the
    /// tunnel sends (a TCP segment, a probe, a `reach`) holds it as well, so
    /// it is not sent then. Not while held (its peer is suspended on
    /// purpose), and not without a session: unlike boringtun's, it never
    /// starts a handshake.
    fn send_quiet_keepalive(&mut self) {
        let now = Instant::now();
        let Some(keepalive) = &mut self.quiet_keepalive else { return };
        if !keepalive.due(self.tunn.stats().1, now)
            || self.stack.hold().is_some()
            || self.tunn.time_since_last_handshake().is_none()
        {
            return;
        }
        if let TunnResult::WriteToNetwork(packet) = self.tunn.encapsulate(&[], &mut self.scratch) {
            self.underlay.send(packet);
            keepalive.sent(now);
        }
    }

    pub(super) fn register_handshake_waiter(
        &mut self,
        reply: tokio::sync::oneshot::Sender<Duration>,
    ) {
        if let Some(age) = self.tunn.time_since_last_handshake() {
            let _ = reply.send(age);
        } else {
            self.handshake_waiters.retain(|tx| !tx.is_closed());
            self.handshake_waiters.push(reply);
        }
    }

    pub(super) fn note_handshake_state(
        &mut self,
        now: Instant,
        waiting: bool,
        handshake_age: Option<Duration>,
    ) {
        if let Some(age) = handshake_age {
            self.handshake_retry.on_session();
            for reply in self.handshake_waiters.drain(..) {
                let _ = reply.send(age);
            }
        } else {
            self.handshake_retry.set_waiting(now, waiting);
        }
    }
}
