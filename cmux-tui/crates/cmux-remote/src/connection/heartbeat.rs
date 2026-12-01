//! The heartbeat: probe the live link on an interval and redial when it stops answering.

use super::*;

pub(super) async fn run_heartbeat(
    weak: Weak<ClientConnection>,
    interval: Duration,
    timeout: Duration,
) {
    let Some(initial) = weak.upgrade() else { return };
    let mut close_state = initial.close_state.subscribe();
    // A new watch receiver considers the current value seen. The atomic flag
    // closes the gap when shutdown started immediately before subscription.
    if initial.closed.load(Ordering::Acquire) {
        return;
    }
    // A network change probes at once instead of at the next interval.
    let mut network = initial.network.subscribe();
    network.borrow_and_update();
    // An action ends a quiet hold: the next probe waits one interval from it.
    let mut quiet = initial.quiet.subscribe();
    drop(initial);
    let mut route = RouteSource::default();
    let fast_fallback = fast_fallback_enabled();
    loop {
        // Where the link's route leaves from, read before the wait: a change that kills the
        // address is compared with the address as it was. An idle link with a sleep gate
        // probes once per look, each after a read of the gate.
        let mut wait = interval;
        if let Some(connection) = weak.upgrade() {
            route.refresh(&connection).await;
            if let Some(look) = connection.idle_look() {
                wait = wait.max(look);
            }
        }
        let network_moved = tokio::select! {
            biased;
            _ = close_state.changed() => return,
            _ = network.changed() => true,
            Ok(()) = quiet.changed() => continue,
            _ = tokio::time::sleep(wait) => false,
        };
        let Some(connection) = weak.upgrade() else { return };
        if connection.closed.load(Ordering::Acquire)
            || connection.session_unavailable()
            || connection.recovery_ended()
        {
            return;
        }
        // The machine is asleep and nothing acted: a probe is the byte that would wake it.
        if connection.hold_quiet().await {
            quiet.borrow_and_update();
            continue;
        }
        if connection
            .deferred_receive
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_some()
        {
            // The consumer must drain its deferred frame before another probe
            // can be observed without expanding local buffering.
            continue;
        }
        let observed = connection.last_received();
        let generation = connection.session.read().await.generation();
        if route.is_gone() {
            // The address this link was dialed from is no longer ours: the kernel drops what it
            // sends, so no probe could be answered. Redial now instead of waiting one out.
            route.forget();
            let _ = connection.recover(generation).await;
            if connection.session_unavailable() || connection.recovery_ended() {
                return;
            }
            continue;
        }
        // After a network change the old route may be gone with a write stuck on it: the
        // probe queues behind that write and never goes out. Waiting the full answer window
        // for it held a blocked link up to 4 s past the change; give it the short one.
        let change_window = network_change_window(route.direct, fast_fallback);
        let timeout = if network_moved { timeout.min(change_window) } else { timeout };
        let mut deadline = tokio::time::Instant::now() + timeout;
        let send = connection.send_in_generation(
            Some(generation),
            Lane::Control,
            0,
            Bytes::new(),
            FrameFlags::HEARTBEAT_REQUEST,
        );
        let Ok(send_result) =
            probe_by(send, &mut deadline, change_window, &mut network, &mut close_state, &|| {
                route.is_gone()
            })
            .await
        else {
            return;
        };
        match send_result {
            Some(Ok(_)) => {}
            Some(Err(_)) => continue,
            None => {
                route.forget_if_gone();
                let _ = connection.recover(generation).await;
                if connection.session_unavailable() || connection.recovery_ended() {
                    return;
                }
                continue;
            }
        }
        // Make before break (RFD 0164 A4): a probe unanswered for `suspect_after` races a
        // redial beside the link, which keeps carrying. Once started the round runs to its end
        // (an answer meanwhile does not cut it short), and the probe's verdict waits for it.
        let suspect = connection.config.reconnect.suspect_after.filter(|after| *after < timeout);
        let answered = {
            let gone = || route.is_gone();
            let answer = connection.probe_liveness(generation, observed);
            let answer = probe_by(
                answer,
                &mut deadline,
                change_window,
                &mut network,
                &mut close_state,
                &gone,
            );
            tokio::pin!(answer);
            let suspected = async {
                match suspect {
                    Some(after) => tokio::time::sleep(after).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                biased;
                answered = &mut answer => answered,
                () = suspected => {
                    let race = async {
                        if connection.last_received() <= observed {
                            connection.race_ahead(generation).await;
                        }
                    };
                    tokio::join!(answer, race).0
                }
            }
        };
        let Ok(live) = answered else { return };
        let live = live.unwrap_or(false);
        if connection.closed.load(Ordering::Acquire)
            || connection.session_unavailable()
            || connection.recovery_ended()
            || connection.session.read().await.generation() != generation
        {
            continue;
        }
        if !live && connection.last_received() <= observed {
            route.forget_if_gone();
            let _ = connection.recover(generation).await;
            if connection.session_unavailable() || connection.recovery_ended() {
                return;
            }
        }
    }
}

/// `CMUX_REMOTE_SUSPECT_AFTER_MS`: [`ReconnectPolicy::suspect_after`] (unset or 0: off).
pub(super) fn suspect_after_from_env() -> Option<Duration> {
    let ms = std::env::var("CMUX_REMOTE_SUSPECT_AFTER_MS").ok()?.trim().parse::<u64>().ok()?;
    (ms > 0).then(|| Duration::from_millis(ms))
}

impl ClientConnection {
    fn last_action_at(&self) -> Instant {
        *self.last_action.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Whether the link must send nothing now: it is idle and its gate says
    /// the machine is asleep. Reads the gate (only when idle, unless the gate
    /// reads while busy) and records the
    /// answer as the quiet hold.
    pub(super) async fn hold_quiet(&self) -> bool {
        let Some(gate) = self.sleep_gate() else { return false };
        if self.idle_look().is_none() && !gate.read_while_busy() {
            self.quiet.send_if_modified(|quiet| std::mem::replace(quiet, false));
            return false;
        }
        let before = self.last_action_at();
        let asleep = gate.asleep().await;
        // An action while the read ran wins: its byte is the wake.
        // A gate that reads while busy may start the read inside the look, so
        // "still idle" cannot tell; it asks whether no send happened since.
        let asleep = asleep
            && if gate.read_while_busy() {
                self.last_action_at() == before
            } else {
                self.idle_look().is_some()
            };
        self.quiet.send_if_modified(|quiet| std::mem::replace(quiet, asleep) != asleep);
        asleep
    }

    /// Make before break (RFD 0164 A4): the link of `generation` is only suspected dead, so
    /// one redial round runs beside it. It takes the recovery's lock and a budget token but
    /// waits for neither: a recovery under way or an empty bucket skips it. The old link is
    /// not abandoned and keeps carrying; the round's commit publishes the new link and only
    /// then retires the old one. A round that fails changes nothing, and the heartbeat's own
    /// verdict still recovers (after this round, on the lock). `true`: a new link carries.
    async fn race_ahead(&self, generation: u64) -> bool {
        let Some(source) = self.reconnect_groups.as_ref() else { return false };
        let Ok(_reconnecting) = self.reconnecting.clone().try_lock_owned() else { return false };
        if self.closed.load(Ordering::Acquire)
            || self.session_unavailable()
            || self.recovery_ended()
            || self.session.read().await.generation() != generation
        {
            return false;
        }
        let spent = self
            .redial_budget
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take(tokio::time::Instant::now());
        if spent.is_err() {
            return false;
        }
        let bound = self.config.reconnect.attempt_timeout;
        let mut close_state = self.close_state.subscribe();
        let round = async {
            let lead = resolve_reconnect_group(source.as_ref(), bound).await?;
            let resolved = StdMutex::new(None);
            let result = match self.redial_stagger(None) {
                Some(stagger) => self.race_redial(lead, None, Some(stagger), &resolved).await,
                None => self.reconnect_once(lead).await,
            };
            result.ok()
        };
        tokio::select! {
            biased;
            _ = close_state.changed() => false,
            done = tokio::time::timeout(bound, round) => matches!(done, Ok(Some(()))),
        }
    }
}

/// The local address the link's route leaves from, as the heartbeat last saw it.
#[derive(Default)]
struct RouteSource {
    /// The route's host and what it resolved to: resolved once per host, not per beat.
    remote: Option<(String, Option<std::net::IpAddr>)>,
    source: Option<std::net::IpAddr>,
    /// The selected path is direct (not a relay): a network change gets the fast fallback's
    /// window when it is on.
    direct: bool,
}

impl RouteSource {
    async fn refresh(&mut self, connection: &ClientConnection) {
        if self.is_gone() {
            // Keep the address that went away until the heartbeat has acted on it.
            return;
        }
        let group = connection.group.read().await.clone();
        let selected = group.transport_snapshot().await.selected_path;
        self.direct = selected
            .as_ref()
            .is_some_and(|path| path.kind == crate::observability::TransportPathKind::Direct);
        let host = selected.and_then(|path| path.remote);
        let Some(host) = host else {
            self.source = None;
            return;
        };
        let address = match &self.remote {
            Some((known, address)) if *known == host => *address,
            _ => {
                let address = crate::route_source::resolve_host(&host).await;
                self.remote = Some((host, address));
                address
            }
        };
        self.source = address.and_then(crate::route_source::source_toward);
    }

    fn forget(&mut self) {
        self.source = None;
    }

    /// The probe failed: a source that is gone is acted on by this redial, so it is not kept.
    fn forget_if_gone(&mut self) {
        if self.is_gone() {
            self.forget();
        }
    }

    fn is_gone(&self) -> bool {
        self.source.is_some_and(crate::route_source::address_is_gone)
    }
}

/// Await one phase of a heartbeat probe until `deadline`: `Ok(None)` when it passes, `Err` when
/// the connection closes. A network change meanwhile pulls `deadline` in to
/// `change_window` from the change ([`network_change_window`]), so a probe already stuck behind a write
/// on the route that went away does not wait out the full answer window.
async fn probe_by<T>(
    phase: impl Future<Output = T>,
    deadline: &mut tokio::time::Instant,
    change_window: Duration,
    network: &mut watch::Receiver<u64>,
    close_state: &mut watch::Receiver<CloseState>,
    route_gone: &(dyn Fn() -> bool + Sync),
) -> Result<Option<T>, ()> {
    tokio::pin!(phase);
    loop {
        tokio::select! {
            biased;
            result = tokio::time::timeout_at(*deadline, phase.as_mut()) => return Ok(result.ok()),
            _ = close_state.changed() => return Err(()),
            Ok(()) = network.changed() => {
                // A route whose address is gone cannot answer: end the probe now.
                let wait = if route_gone() { Duration::ZERO } else { change_window };
                let short = tokio::time::Instant::now() + wait;
                *deadline = (*deadline).min(short);
            }
        }
    }
}

#[cfg(test)]
#[path = "route_source_tests.rs"]
mod route_source_tests;
