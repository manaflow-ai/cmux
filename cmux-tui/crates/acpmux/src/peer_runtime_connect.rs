//! The peer link's connect loop: dial, hello and each attempt's end (part of `peer_runtime_io.rs`).

use super::*;
use acpmux_list_types::resume::ResumeErrorClass;

impl Peer {
    /// Run the connect loop until `stop`.
    pub async fn run(self: Arc<Self>) {
        let mut backoff = Backoff::default();
        // Refused ssh logins in a row (`Backoff::login_refused`).
        let mut login_refusals = 0u32;
        // Refused host keys in a row (`Backoff::host_key_refused`).
        let mut host_key_refusals = 0u32;
        let Some(mut out_rx) = self.out_rx.lock().await.take() else {
            // A second run: the first owns the outbound queue and the link.
            tracing::warn!(peer = %self.name, "peer link already running");
            return;
        };
        // The wait goes out as `nextRetryAt` (`park_at_start`), never as a countdown in the
        // error text, which is read long after it was written (a frozen "retry in 2519s").
        if !self.retry_immediately.load(Ordering::SeqCst)
            && !self.idle_parked()
            && let Some(wait) = self.with_link(|l| l.park_at_start(crate::store::now_ms()))
        {
            let reason = "peer unreachable for over a day; retried hourly".to_owned();
            *self.last_error.lock_or_recover() = Some(reason.clone());
            // Settle startup watchers now; no SSH is spawned just because this daemon updated.
            let _ = self
                .notices
                .send((self.name.clone(), self.generation, PeerNotice::Disconnected(reason)))
                .await;
            // Sleep-aware, like the reconnect backoff: a wake past the saved deadline tries now.
            if matches!(self.wait_backoff(wait).await, BackoffWait::Stopped) {
                return;
            }
        }
        self.watch_tailnet();
        let mut immediate_redial = false;
        // A peer nothing uses waits here instead of dialing (`peer_demand.rs`). This loop's
        // retry bound is its existing park schedule, not a `ResumeBudget`: the doubling backoff,
        // then the hourly park of a peer down for a day (`park_at_start`, `PeerLink::retry_delay`).
        // Network-drop recovery depends on those timings; the class of each end only goes to the
        // log.
        while !self.stop.load(Ordering::SeqCst) && self.await_demand().await {
            crate::gauges::bump(&crate::gauges::links().link_dials);
            if immediate_redial {
                crate::gauges::bump(&crate::gauges::links().link_redials);
            }
            let outcome = self.connect_once(&mut out_rx).await;
            let restarting =
                matches!(&outcome, Ok(LinkEnd::Restarting | LinkEnd::Switching | LinkEnd::Idle));
            let was_ready = self.link().is_ready();
            let class = self.link_end_class(&outcome);
            tracing::debug!(peer = %self.name, class = %class, "the peer link ended");
            let notice = self.finish_link(outcome, &mut backoff);
            // A ready link that just died (a dropped network, a wake from sleep) redials at once:
            // chats are open on it. Only with no failure counted since its backoff last started
            // over, so a link that drops after each handshake waits its backoff from the second.
            let redial_now = was_ready && backoff.failures() == 0;
            // The remote refused this computer's ssh login: the next attempt waits minutes, not
            // the doubling seconds, and no open chat or ask cuts that wait (`wait_backoff`).
            login_refusals = if self.login_refused.load(Ordering::SeqCst) {
                login_refusals.saturating_add(1)
            } else {
                0
            };
            host_key_refusals = if self.host_key_refused.load(Ordering::SeqCst) {
                host_key_refusals.saturating_add(1)
            } else {
                0
            };
            // A peer down past `COLD_AFTER_MS` is parked on an hourly retry (`Link::retry_delay`).
            // Scheduled before the notice goes out: the hub saves `next_retry_at` to the peer
            // cache while handling it, so a daemon restart mid-wait keeps the parked deadline.
            let delay = (!restarting).then(|| {
                self.with_link(|l| {
                    let now = crate::store::now_ms();
                    let mut delay = l.schedule_retry(&mut backoff, now, crate::peer_link::jitter());
                    if login_refusals > 0 {
                        let least =
                            Backoff::login_refused(login_refusals, crate::peer_link::jitter());
                        delay = delay.max(least);
                    }
                    if host_key_refusals > 0 {
                        let least = Backoff::host_key_refused(
                            host_key_refusals,
                            crate::peer_link::jitter(),
                        );
                        // A refused host key is a machine that answered ssh, not one that is
                        // gone: it keeps its own bounded backoff past `COLD_AFTER_MS` instead
                        // of the hourly park, which held such a link down about 2 h with ssh
                        // working again (`a_refused_host_key_is_redialed_within_minutes_not_hours`).
                        delay =
                            if l.next_retry_at.take().is_some() { least } else { delay.max(least) };
                    }
                    // Reported only (`nextRetryAt`): the wait below keeps its own delay.
                    let waits = if redial_now { Duration::ZERO } else { delay };
                    l.retry_at = Some(now.saturating_add(waits.as_millis() as u64));
                    delay
                })
            });
            if let Some(notice) = notice {
                let _ = self.notices.send((self.name.clone(), self.generation, notice)).await;
            }
            self.fail_link_requests(&mut out_rx).await;
            if self.stop.load(Ordering::SeqCst) {
                break;
            }
            // One immediate attempt for this Close 1012. If that attempt fails, it follows
            // the unchanged real-failure backoff; restarting is not a persistent retry mode.
            immediate_redial = redial_now || (was_ready && restarting);
            let Some(delay) = delay else {
                continue;
            };
            let delay = if redial_now { Duration::ZERO } else { delay };
            match self.wait_backoff_after(delay, backoff.failures()).await {
                BackoffWait::Done => {}
                // The network that failed before the sleep may take a moment to come back: the
                // next attempts are quick ones again.
                BackoffWait::Woke => {
                    backoff.reset();
                    self.with_link(|l| l.woke(crate::store::now_ms()));
                }
                BackoffWait::Stopped => break,
            }
        }
        // Stopping during backoff (or before the loop starts) also retires
        // accepted callers retained by the previous link. No reconnect owns them now.
        self.fail_link_requests(&mut out_rx).await;
    }

    /// What one connect attempt's end means ([`crate::peer_link::link_end_class`]), from typed
    /// facts the attempt left: a refused ssh login or token, a `LinkTimings` deadline passed.
    pub(in crate::peer) fn link_end_class(
        &self,
        outcome: &Result<LinkEnd, String>,
    ) -> ResumeErrorClass {
        let refused =
            self.login_refused.load(Ordering::SeqCst) || self.facts.lock_or_recover().refused;
        let timed_out = self.link_timed_out.load(Ordering::SeqCst);
        crate::peer_link::link_end_class(outcome.is_ok(), refused, timed_out)
    }

    /// Publish the link ending before settling requests. Restart neither increments failed
    /// attempts nor draws from backoff; it starts backoff over when the previous link was stable.
    pub(in crate::peer) fn finish_link(
        &self,
        outcome: Result<LinkEnd, String>,
        backoff: &mut Backoff,
    ) -> Option<PeerNotice> {
        *self.last_error.lock_or_recover() = outcome.as_ref().err().cloned();
        if matches!(&outcome, Ok(LinkEnd::Idle)) {
            return self.idle_ended();
        }
        if matches!(&outcome, Ok(LinkEnd::Switching)) {
            // Another path of this peer answers: like a restart, its rows stay usable and the
            // next connect runs at once, but the remote's tokens are still good, and the backoff
            // stays as it is.
            self.switched.store(true, Ordering::SeqCst);
            self.link_ending(true);
            self.link_ended();
            self.open.store(false, Ordering::SeqCst);
            self.connected.store(false, Ordering::SeqCst);
            self.wake_probes();
            self.with_link(|l| l.restarting(crate::store::now_ms()));
            return Some(PeerNotice::Restarting);
        }
        self.link_ending(matches!(&outcome, Ok(LinkEnd::Restarting)));
        // The epoch moves first: a finishing handshake cannot leave a dead link ready.
        self.link_ended();
        self.open.store(false, Ordering::SeqCst);
        self.connected.store(false, Ordering::SeqCst);
        self.wake_probes();
        if matches!(&outcome, Ok(LinkEnd::Restarting)) {
            // Its reads in flight go again on the next link, to the next daemon
            // (`fail_link_requests`).
            self.restarted.store(true, Ordering::SeqCst);
            // The peer's daemon restarts (an update): a stable link's backoff starts over, as at
            // its drop, or each restart's failures add up and the next waits out a minute.
            let now = crate::store::now_ms();
            if self.link().ready_for(now).is_some_and(|up| up >= self.timings.stable_after) {
                backoff.reset();
            }
            self.with_link(|l| l.restarting(now));
            // Its next launch writes a new peer token.
            self.read_tokens.forget();
            return Some(PeerNotice::Restarting);
        }
        // An outage marks the rows stale: the next link reads its list (from its cursor) first.
        self.whole_list.store(false, Ordering::SeqCst);
        // A genuinely stable link starts failure backoff over; a flapping one does not.
        if self.with_link(|l| l.down(crate::store::now_ms(), self.timings.stable_after)) {
            backoff.reset();
        }
        outcome.err().map(PeerNotice::Disconnected)
    }

    /// The `initialize` this peer link opens with.
    pub(in crate::peer) fn initialize_hello(&self) -> Value {
        let mut hello = json!({"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": CLIENT_NAME, "version": crate::hub::VERSION},
            // Large replies (the session list) may come compressed (`frame_compress.rs`).
            "_meta": {"acpmux": {"compression": crate::frame_compress::offer(),
                // Each chat's row change after the first as a patch, which the read loop makes
                // whole again (`peer_row_patch.rs`); a peer before version 2 sends whole rows.
                "sessionChangedDelta": crate::peer_row_patch::VERSION,
                // What this build reads (`server/client_features.rs`): the peer sends a gated
                // notification only once it is listed.
                crate::server::client_features::FIELD: crate::server::client_features::own()}}});
        // The ABI hello (`abi_hello.rs`): this build's revision, the oldest it still speaks, and
        // its build id. The far daemon refuses one it shares no revision with, typed.
        if let Some(meta) = hello.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
            crate::abi_hello::stamp(meta);
        }
        // This machine's name, so the far daemon's caller stats (`caller_stats.rs`) count each
        // peer on its own row instead of one `acpmux-peer` row for every machine.
        hello.set_path(
            &["_meta", "acpmux", crate::caller_stats::PEER_MACHINE_FIELD],
            json!(crate::pairing::machine_name()),
        );
        // This Mac lends the peer its GitHub login (`hub/github_owner.rs` on the peer).
        if self.github_broker() {
            hello.set_path(&["_meta", "acpmux", "githubBroker"], json!(true));
        }
        hello
    }

    /// The `initialize` a probe sends on its own connection: only to learn whether the daemon
    /// takes it as the peer principal (`dualPrincipal`). It says it only observes, so it keeps
    /// no daemon running (`daemon/unused_exit.rs`).
    pub(in crate::peer) fn probe_hello(&self) -> (i64, String) {
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let mut mux = serde_json::Map::new();
        mux.insert("observer".to_owned(), serde_json::json!(true));
        mux.insert(
            crate::caller_stats::PEER_MACHINE_FIELD.to_owned(),
            serde_json::json!(crate::pairing::machine_name()),
        );
        crate::abi_hello::stamp(&mut mux);
        let hello = serde_json::json!({"protocolVersion": 1, "clientCapabilities": {},
            "clientInfo": {"name": CLIENT_NAME, "version": crate::hub::VERSION},
            "_meta": {"acpmux": mux}});
        let line =
            crate::rpc::Message::request(id, crate::rpc::method::INITIALIZE, hello).to_line();
        (id, line.trim_end_matches('\n').to_owned())
    }

    /// One link: dial this peer's paths (`peer_carriers.rs`), the one that carried it last
    /// first and each other one `STAGGER` later, and serve the first that opens until it ends.
    pub(in crate::peer) async fn connect_once(
        self: &Arc<Self>,
        out_rx: &mut mpsc::Receiver<Outbound>,
    ) -> Result<LinkEnd, String> {
        use crate::peer_paths::Via;
        self.facts.lock_or_recover().refused = false;
        self.login_refused.store(false, Ordering::SeqCst);
        self.host_key_refused.store(false, Ordering::SeqCst);
        self.link_timed_out.store(false, Ordering::SeqCst);
        self.silence_ended.store(false, Ordering::SeqCst);
        #[cfg(test)]
        if test_dial::refused() {
            if test_dial::host_key_refused() {
                let reason = ssh_errors::reason(b"Host key verification failed.");
                self.note_ssh_failure(reason);
                return Err(ssh_errors::describe("ssh to box failed (test)".into(), reason));
            }
            if test_dial::login_refused() {
                let reason =
                    ssh_errors::reason(b"leo@box: Permission denied (publickey,password).");
                self.note_ssh_failure(reason);
                return Err(ssh_errors::describe("ssh to box failed (test)".into(), reason));
            }
            return Err("refused (test)".into());
        }
        // One host-wide gate for every peer's dial (`peer_dial_gate.rs`): a link dropping on its
        // own dials at once; 40 dropping together go a few at a time, wanted peers first.
        // A replacement the last link dialed while it sat silent opened first: no dial.
        let replaced = self.replacement.lock_or_recover().take();
        let first = if let Some(replaced) = replaced {
            Ok(replaced)
        } else {
            let mut stopped = self.stop_changed.subscribe();
            let gate = crate::peer_dial_gate::global();
            let dial = gate.pass(self.is_wanted(), crate::peer_link::jitter(), self.open_first());
            tokio::select! {
                biased;
                _ = stopped.wait_for(|stopped| *stopped) => return Err("peer stopped".to_owned()),
                first = dial => first,
            }
        };
        let (via, opened) = match first {
            Ok(opened) => {
                self.set_forward_refused(false);
                opened
            }
            Err(error) => {
                // No path opened: the network, not a slow peer, unless other links heard frames
                // meanwhile (`SilenceBudget::dial_struggled`).
                self.with_silence(|b| b.dial_struggled(crate::peer_link::frames_heard()));
                return Err(error);
            }
        };
        // A losing ssh attempt's process ends now.
        if via != Via::Ssh {
            self.end_tunnel().await;
        }
        *self.presented.lock().unwrap_or_else(|e| e.into_inner()) = opened.presented;
        *self.early_init.lock_or_recover() = None;
        if let Some(id) = opened.early_id {
            self.adopt_early_initialize(id).await;
        }
        self.carried_by(via.carrier().wire());
        // Held while this link's connection is: `gauges.links.linksOpen`.
        let _open = crate::gauges::Held::on(&crate::gauges::links().links_open);
        self.set_serving(Some(via));
        self.start_probes();
        // The transport's reads, also after the link ends: how long it heard nothing.
        #[cfg(feature = "hub-carrier")]
        let link_heard = opened.heard.clone();
        *self.link_read.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
            opened.heard.read().clone();
        let heard = Some(opened.heard);
        let end = match opened.ws {
            carriers::OpenedWs::Boxed(ws) => self.serve_heard(*ws, out_rx, heard).await,
            carriers::OpenedWs::Url(ws) => self.serve_heard(*ws, out_rx, heard).await,
        };
        self.set_serving(None);
        self.dual_link_ended();
        let end = match (end, opened.ssh_errors) {
            (Err(error), Some(errors)) => {
                // End the owned SSH process now, including when its next attempt is an hour away.
                self.end_tunnel().await;
                let reason = errors.finish().await;
                self.note_ssh_failure(reason);
                Err(ssh_errors::describe(error, reason))
            }
            (end, errors) => {
                if errors.is_some() {
                    self.end_tunnel().await;
                }
                end
            }
        };
        match end {
            // The path died while another answers: the link moves there without an outage.
            Err(error) if !self.stop.load(Ordering::SeqCst) => {
                // A hub link that went silent leaves no dead kept circuit for its redial to
                // wait `ANSWER_SUSPECT` on (`HubCarrier::close_kept_silent_for`).
                #[cfg(feature = "hub-carrier")]
                if via == Via::Hub {
                    self.hub_link_ended_silent(link_heard.silent()).await;
                }
                self.path_failed(via);
                if self.another_path_alive(via) && self.link().is_ready() {
                    self.went_down(Some(crate::protocol::peer_state::DialFail::PathChanged));
                    tracing::info!(peer = %self.name, via = via.as_str(), "the link's path failed ({error}); moving to another path");
                    return Ok(LinkEnd::Switching);
                }
                Err(error)
            }
            end => end,
        }
    }
}
