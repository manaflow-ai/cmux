//! One event-driven fan-out task per connection, cancelled when its request
//! stream ends. Cached inventory has a separate opt-in and sanitized feed.

use super::{
    Conn, Hub, Message, Ordering, broadcast, deliver, durable_gate, harness_admin, inventory_watch,
    json,
};
use crate::no_panic::LockExt;
use std::sync::Arc;
use tokio::sync::watch;

/// How long a turn's answer waits for its connection's fan-out to send the updates broadcast
/// before it ([`Flush::sent`]). The fan-out only sends queued lines (it never waits on a client),
/// so this bounds a stalled task, never a slow reader.
const FLUSH_BOUND: std::time::Duration = std::time::Duration::from_secs(2);

/// Asks the connection's fan-out to send every hub event already broadcast. A turn's answer goes
/// on the request's own task, its updates through the fan-out, so under load the answer could
/// overtake the turn's last text: the pane drew the turn ended, then its words, a layout shift
/// (tests/permission_matrix.rs, 2 runs in 50 on a loaded Linux box). Its events are broadcast
/// before the turn's answer resolves, so once the fan-out has drained its queue they are sent.
///
/// A coalescing slot, never a queue (RFD 0124 R4): an ask bumps a count, the fan-out drains once
/// for every ask made by then and posts the count it served. However many turns end while the
/// fan-out is stalled, the connection holds two numbers, where an unbounded channel held one
/// waiter per ask until the fan-out woke. Nothing is shed: one drain answers every ask before it.
pub(super) struct Flush {
    asked: watch::Sender<u64>,
    served: watch::Receiver<u64>,
}

/// The fan-out's end of [`Flush`].
pub(super) struct Flushes {
    asked: watch::Receiver<u64>,
    served: watch::Sender<u64>,
}

impl Flush {
    pub(super) fn channel() -> (Self, Flushes) {
        let (asked, asked_rx) = watch::channel(0);
        let (served_tx, served) = watch::channel(0);
        (Self { asked, served }, Flushes { asked: asked_rx, served: served_tx })
    }

    /// Returns once the fan-out sent what was broadcast before this call, its task ended, or
    /// [`FLUSH_BOUND`] passed.
    pub(super) async fn sent(&self) {
        let mut ask = 0;
        self.asked.send_modify(|n| {
            *n += 1;
            ask = *n;
        });
        let mut served = self.served.clone();
        // An ended fan-out drops its end: the wait returns at once.
        let _ = tokio::time::timeout(FLUSH_BOUND, served.wait_for(|n| *n >= ask)).await;
    }
}

impl Flushes {
    /// The next ask: the count to post once the queue is drained. `None` once the asking side
    /// is gone.
    async fn asked(&mut self) -> Option<u64> {
        self.asked.changed().await.ok()?;
        Some(*self.asked.borrow_and_update())
    }

    fn served(&self, ask: u64) {
        self.served.send_replace(ask);
    }
}

pub(super) fn send_event(hub: &Arc<Hub>, conn: &Arc<Conn>, ev: crate::hub::HubEvent) {
    // A record a catch-up after a lap already sent goes no second time (`stream_cursor.rs`).
    if ev.remote.is_none() && !conn.stream_cursors.advance(&ev.session_id, ev.record.seq) {
        return;
    }
    deliver_once(hub, conn, ev);
}

/// The ring dropped events for `conn`: it is told (`_acpmux/lagged`), and each chat it attached
/// is read from its cursor in the store before the next live event (`stream_cursor.rs`).
async fn lapped(hub: &Arc<Hub>, conn: &Arc<Conn>, dropped: u64) {
    // Events this connection never queued: no latency sample, a drop.
    crate::gauges::fanout_lagged(dropped);
    conn.controls.resync(conn, "lagged");
    conn.send(&Message::notification("_acpmux/lagged", lagged(conn, dropped)));
    super::stream_cursor::catch_up(hub, conn, deliver_once).await;
}

pub(super) fn deliver_once(hub: &Arc<Hub>, conn: &Arc<Conn>, ev: crate::hub::HubEvent) {
    // Agent output shows nothing acknowledged: it raises no gate (`durable_gate.rs`).
    let _stream = durable_gate::stream_scope(&ev.record);
    #[cfg(test)]
    tests::panic_if_marked(&ev.session_id);
    #[cfg(test)]
    tests::count_wake(conn);
    let (row, line, params) = (ev.row.clone(), ev.update_line.clone(), ev.event_params.clone());
    deliver(hub, conn, ev);
    // Queued what this connection owes for it: the last connection to get here times the
    // event's fan-out (`gauges.fanout`) and lets go of the rows, line and params kept for the
    // others (`SharedRow`, `Shared`).
    if row.fanout.taken() {
        row.release();
        line.release();
        params.release();
    }
}

pub(super) fn start(
    hub: Arc<Hub>,
    conn: Arc<Conn>,
    mut flushes: Flushes,
) -> tokio::task::JoinHandle<()> {
    // Only the events routed to this connection (`interest.rs`), in broadcast order.
    let rx = conn.interest.inbox.clone();
    let mut harnesses = hub.subscribe_harness_changes();
    let mut peer_states = hub.peer_states().subscribe();
    let mut catalog = hub.catalog.subscribe();
    let mut inventory = hub.health.inventory_changes();
    let mut presence = hub.presence.subscribe();
    let mut live_off = hub.presence.subscribe_off();
    let mut peer_connections = hub.presence.subscribe_peer_connections();
    tokio::spawn(async move {
        loop {
            let rows_due = conn.held_rows.due();
            let ev = tokio::select! {
                ev = rx.recv() => ev,
                changed = live_off.changed() => {
                    if changed.is_err() { break; }
                    conn.outgoing_presence.live_off(&hub, *live_off.borrow_and_update());
                    continue;
                }
                changed = peer_connections.changed() => {
                    if changed.is_err() { break; }
                    conn.outgoing_presence.reconnected(&hub);
                    continue;
                }
                // The rows held behind a turn's first output go at their bound (`held_rows.rs`).
                () = super::held_rows::wait(rows_due), if rows_due.is_some() => {
                    super::held_rows::flush(&hub, &conn);
                    continue;
                }
                // A turn's answer waits for the events queued before it (`Flush`).
                Some(ask) = flushes.asked() => {
                    loop {
                        match rx.try_recv() {
                            Ok(ev) => super::follow::event(&hub, &conn, ev).await,
                            Err(broadcast::error::TryRecvError::Lagged(n)) => {
                                lapped(&hub, &conn, n).await
                            }
                            Err(_) => break,
                        }
                    }
                    super::held_rows::flush(&hub, &conn);
                    flushes.served(ask);
                    continue;
                }
                note = harnesses.recv() => {
                    match note {
                        // A hidden page hears it when it shows (`hidden_list.rs`).
                        Ok(note) if conn.watch_all.load(Ordering::SeqCst) => {
                            conn.watch_note_or_owe(note);
                        }
                        // Lagged: a newer change follows with the full list.
                        Ok(_) | Err(broadcast::error::RecvError::Lagged(_)) => {}
                        Err(broadcast::error::RecvError::Closed) => break,
                    }
                    continue;
                }
                // A peer link's state, to watchers, through the same `watch_note` (`peer_states.rs`).
                // Never to a peer daemon's connection: its handshake watches, and this host's
                // peers, their states and their errors are this machine's, not that peer's.
                note = peer_states.recv() => {
                    let hears = !super::view::a_link(&conn)
                        && conn.watch_all.load(Ordering::SeqCst);
                    match note {
                        Ok(note) if hears => {
                            if conn.is_list_hidden() {
                                conn.rows_left_out.fetch_add(1, Ordering::SeqCst);
                            } else {
                                harness_admin::watch_note(&conn, note);
                            }
                        }
                        // Fell behind: a note carries one change, so each peer's last one again.
                        Err(broadcast::error::RecvError::Lagged(_)) if hears => {
                            if conn.is_list_hidden() {
                                conn.rows_left_out.fetch_add(1, Ordering::SeqCst);
                            } else {
                                for note in hub.peer_states().snapshot() {
                                    harness_admin::watch_note(&conn, note);
                                }
                            }
                        }
                        Ok(_) | Err(broadcast::error::RecvError::Lagged(_)) => {}
                        Err(broadcast::error::RecvError::Closed) => break,
                    }
                    continue;
                }
                // Every connection hears a catalog change: no watch or attach is needed. One that
                // asked nothing yet does not: it read no catalog, and its first line may still
                // take it from JSON-RPC (`stream.rs`: a v2 upgrade, a pipe, a phone's lane),
                // whose client reads the next line as its answer.
                changed = catalog.recv() => {
                    match changed {
                        Ok(_) | Err(broadcast::error::RecvError::Lagged(_))
                            if conn.requests.load(Ordering::SeqCst) == 0 => {}
                        Ok(summary) => conn.send(&Message::notification(crate::catalog::EVENT_CHANGED, summary)),
                        Err(broadcast::error::RecvError::Lagged(_)) => conn.send(&Message::notification(
                            crate::catalog::EVENT_CHANGED, hub.catalog.summary(),
                        )),
                        Err(broadcast::error::RecvError::Closed) => break,
                    }
                    continue;
                }
                // Who has a chat open (`hub/presence.rs`), to the connections attached to it.
                note = presence.recv() => {
                    match note {
                        Ok(note) => send_presence(&hub, &conn, &note),
                        // Fell behind: the chats it holds, as they are now.
                        Err(broadcast::error::RecvError::Lagged(_)) => {
                            let held = conn.subs.lock_or_recover().clone();
                            for (chat, opts) in held {
                                let note = if opts.remote {
                                    opts.remote_presence.and_then(|snapshot| snapshot.snapshot())
                                } else {
                                    Some(hub.presence.snapshot(&chat))
                                };
                                if let Some(note) = note {
                                    send_presence(&hub, &conn, &note);
                                }
                            }
                        }
                        Err(broadcast::error::RecvError::Closed) => break,
                    }
                    continue;
                }
                changed = inventory.changed() => {
                    if changed.is_err() { break; }
                    inventory_watch::send_latest(&conn, &mut inventory).await;
                    continue;
                }
            };
            match ev {
                Ok(ev) => super::follow::event(&hub, &conn, ev).await,
                Err(broadcast::error::RecvError::Lagged(n)) => lapped(&hub, &conn, n).await,
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
    })
}

/// `_acpmux/presence` for a chat `conn` is attached to. Local notes cross peer links; notes that
/// already came from a peer stay on this daemon so they cannot loop.
fn send_presence(hub: &Hub, conn: &Conn, note: &serde_json::Value) {
    let remote = note.get(crate::hub::presence::REMOTE_MARKER).is_some();
    if (super::view::a_link(conn)
        && (!conn.client_features.lists(crate::hub::presence::PEER_FEATURE) || remote))
        || (!super::view::a_link(conn)
            && !conn.client_features.hears_any(&[crate::capabilities::CHAT_PRESENCE]))
    {
        return;
    }
    let attached = note.get("sessionId").and_then(serde_json::Value::as_str).is_some_and(|chat| {
        conn.sub_opts(chat).is_some_and(|opts| {
            opts.remote == remote
                && (!remote
                    || opts.remote_peer.as_deref()
                        == note
                            .get(crate::hub::presence::REMOTE_MARKER)
                            .and_then(serde_json::Value::as_str))
        })
    });
    if attached {
        let mut note = if super::view::a_link(conn) {
            hub.presence.shared_snapshot(note["sessionId"].as_str().unwrap_or_default())
        } else {
            note.clone()
        };
        if remote {
            note.as_object_mut().map(|object| object.remove(crate::hub::presence::REMOTE_MARKER));
        }
        conn.send(&Message::notification(crate::rpc::method::MUX_PRESENCE, note));
    }
}

/// The fan-out task of `conn` ended while its connection was still open: a panic in a delivery,
/// or the hub's feed closed. The connection ends with it (`serve_connection_from`), never lives on answering
/// requests with no pushes, which left an attached chat standing still with no close.
pub(super) fn ended(conn: &Conn, ended: Result<(), tokio::task::JoinError>) {
    match ended {
        Err(error) if error.is_panic() => {
            tracing::error!(conn = %conn.id, "the connection's fan-out task panicked: it is disconnected");
        }
        _ => {
            tracing::warn!(conn = %conn.id, "the connection's fan-out task ended: it is disconnected")
        }
    }
}

/// `_acpmux/lagged` for `dropped` hub events this connection's fan-out fell behind on. A watcher
/// that asked for peer row batches is told its watch lost notices too (`watch: true`): it follows
/// the list from its cursor for them, a batch's close among them (`peer_rows_changed`). Every
/// other connection gets the note as before.
fn lagged(conn: &Conn, dropped: u64) -> serde_json::Value {
    let watch =
        conn.peer_row_batches.load(Ordering::SeqCst) && conn.watch_all.load(Ordering::SeqCst);
    if watch { json!({"dropped": dropped, "watch": true}) } else { json!({"dropped": dropped}) }
}

#[cfg(test)]
#[path = "fanout_tests.rs"]
pub(super) mod tests;
