//! `_acpmux/chats_window` and `_acpmux/chats_window_close`: a connection's windows over the chat
//! index (`chats/window.rs`), kept current by one task per connection.
//!
//! - `_acpmux/chats_window {window, query?, harness?, folder?, account?, limit?, topLevel?,
//!   exclude?, keys?}` opens the window or replaces its spec, and answers `{window, ready}`. The
//!   rows travel as `_acpmux/chats_window_changed {window, revision, full: true, keys, rows,
//!   hasMore}`, queued before the answer, on the same ordered path as every later diff.
//! - Each index change, and each chat activity change a window may show, then recomputes the
//!   connection's windows, and each window that shows something new gets
//!   `_acpmux/chats_window_changed {window, revision, full: false, keys, rows, hasMore}`: its
//!   keys in order and only the rows whose value changed.
//!   The revision goes up by one per message of that window. A client that sees a revision gap,
//!   or an `_acpmux/lagged` (the connection dropped a notification), opens the window again.
//! - `_acpmux/chats_window_close {window, gen?}` stops it.
//! - Each request names the client's generation of the window (`gen`). acpmux keeps the highest
//!   it saw per window and refuses an older open or close as `stale`: the daemon runs requests as
//!   tasks of their own, so two specs sent back to back can run in either order. Every message
//!   echoes `gen`, so the client applies only its current spec's rows.
//!
//! Owned (R6): the connection's one task ends when its connection closes, when its last window
//! closes (a later open starts a new one), and with the runtime at daemon exit; a drop guard
//! counts it out on every path (`live_tasks`).
//!
//! The state is level-triggered: a window is recomputed from the index as it is now, so a lagged
//! or coalesced change can never leave a window behind.

use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex as StdMutex};

use serde_json::{Value, json};
use tokio::sync::broadcast::error::{RecvError, TryRecvError};

use super::Conn;
use crate::chats::{ChatService, WindowSpec, WindowState};
use crate::hub::Hub;
use crate::rpc::{Message, RpcError};

/// A connection's chat windows.
#[derive(Default)]
pub(super) struct ConnWindows {
    /// Held only for map changes and a window's `next` and send (never across an index read), so
    /// an open, a close or an activity change never waits for a scan.
    windows: StdMutex<Windows>,
    /// One recompute at a time (an async lock: a waiter holds no thread), so a recompute that read
    /// the index earlier never sends after one that read it later. Held by the scan itself until
    /// it ends: a recompute whose request was superseded (`request_supersede.rs`) is dropped while
    /// its scan still runs off the executor, and the next waits for that scan, never runs beside it.
    refreshing: Arc<tokio::sync::Mutex<()>>,
    /// Wakes the connection's task after a chat activity change or a close.
    wake: tokio::sync::Notify,
    /// The chat each session continued at its last activity change here (`activity_changed`):
    /// a session whose chat changed (a cold start that replaced or cleared its agent session id)
    /// changes the old chat's row too, which no window's rows name any more. One entry per
    /// session with an activity change while a window was open; a purge drops its entry.
    chat_of: StdMutex<HashMap<String, Option<String>>>,
}

#[derive(Default)]
struct Windows {
    by_name: BTreeMap<String, WindowState>,
    /// The highest generation seen for each window name, opens and closes alike.
    generations: HashMap<String, u64>,
    /// The connection's task runs. Set and cleared under this lock, so an open never misses a
    /// task that is ending, and a task never ends with a window open.
    task: bool,
}

/// How many times each window (by name) was recomputed in this process (tests).
#[cfg(test)]
pub(super) static RECOMPUTES: StdMutex<BTreeMap<String, usize>> = StdMutex::new(BTreeMap::new());

/// How long each read of a window (by name) takes on top of its scan (tests: a slow index).
#[cfg(test)]
pub(super) static SLOW_READS: StdMutex<BTreeMap<String, std::time::Duration>> =
    StdMutex::new(BTreeMap::new());

/// Per window (by name) and session, the activity records `activity_changed` heard (tests).
#[cfg(test)]
pub(super) static HEARD: StdMutex<BTreeMap<(String, String), usize>> =
    StdMutex::new(BTreeMap::new());

/// Per window (by name), whether its connection's task waits with no wake pending (tests: an
/// idle barrier). Set and cleared under this lock beside the wait and each activity wake, so a
/// wake never hides behind a stale `true`.
#[cfg(test)]
pub(super) static PARKED: StdMutex<BTreeMap<String, bool>> = StdMutex::new(BTreeMap::new());

/// Runs `step`, which says whether the task now waits with no wake pending, and records that for
/// every window of `conn` (tests).
#[cfg(test)]
fn set_parked(conn: &Conn, step: impl FnOnce() -> bool) {
    let names: Vec<String> = lock(&conn.chat_windows.windows).by_name.keys().cloned().collect();
    let mut parked = lock(&PARKED);
    let now = step();
    for name in names {
        parked.insert(name, now);
    }
}

/// Wakes the connection's task for an activity change.
fn wake_for_activity(conn: &Conn) {
    #[cfg(test)]
    set_parked(conn, || {
        conn.chat_windows.wake.notify_one();
        false
    });
    #[cfg(not(test))]
    conn.chat_windows.wake.notify_one();
}

/// Counts `session`'s record as heard by every window of `conn` (tests).
#[cfg(test)]
fn heard(conn: &Conn, session: &str) {
    let names: Vec<String> = lock(&conn.chat_windows.windows).by_name.keys().cloned().collect();
    let mut heard = lock(&HEARD);
    for name in names {
        *heard.entry((name, session.to_owned())).or_default() += 1;
    }
}

/// Window tasks alive in this process (tests check that none outlives its connection).
static LIVE_TASKS: AtomicUsize = AtomicUsize::new(0);

/// How many chat window tasks are alive in this process.
pub fn live_tasks() -> usize {
    LIVE_TASKS.load(Ordering::Acquire)
}

/// Counts one task out however it ends: return, connection close, or cancel at runtime drop.
struct Live;

impl Live {
    fn new() -> Self {
        LIVE_TASKS.fetch_add(1, Ordering::AcqRel);
        Self
    }
}

impl Drop for Live {
    fn drop(&mut self) {
        LIVE_TASKS.fetch_sub(1, Ordering::AcqRel);
    }
}

fn lock<T>(mutex: &StdMutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// `_acpmux/chats_window`.
pub(super) async fn open(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    service: Option<Arc<ChatService>>,
    params: &Value,
) -> Result<Value, RpcError> {
    let spec = WindowSpec::from_params(params).map_err(RpcError::invalid_params)?;
    let window = spec.window.clone();
    {
        let mut windows = lock(&conn.chat_windows.windows);
        let newest = windows.generations.get(&window).copied().unwrap_or(0);
        if spec.generation < newest {
            return Ok(json!({"window": window, "gen": spec.generation, "stale": true}));
        }
        windows.generations.insert(window.clone(), spec.generation);
        let revision = windows.by_name.get(&window).map_or(0, WindowState::revision);
        windows.by_name.insert(window.clone(), WindowState::new(spec, revision));
    }
    // A window shows every chat's activity (`chats::push_activity`), attached or not.
    conn.interest.hear_activity();
    let Some(service) = service else {
        // The index has not started (the app connects at launch): the window fills when it does.
        let (owner, conn) = (hub.clone(), conn.clone());
        hub.when_chats_ready(Box::new(move |service| {
            if !conn.out.is_closed() {
                start(&owner, service, &conn);
                conn.chat_windows.wake.notify_one();
            }
        }));
        return Ok(json!({"window": window, "ready": false}));
    };
    start(hub, &service, conn);
    // Only this window: the others' specs did not change, and the connection's task keeps them
    // current. A palette asks once per keystroke; each recomputed every window of the connection.
    refresh(hub, &service, conn, Some(&window)).await?;
    Ok(json!({"window": window, "ready": true}))
}

/// `_acpmux/chats_window_close`.
pub(super) fn close(conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    let window = params
        .get("window")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("window must be a string"))?;
    let generation = match params.get("gen") {
        None | Some(Value::Null) => None,
        Some(value) => Some(
            value
                .as_u64()
                .ok_or_else(|| RpcError::invalid_params("gen must be a non-negative number"))?,
        ),
    };
    let closed = {
        let mut windows = lock(&conn.chat_windows.windows);
        let newest = windows.generations.get(window).copied().unwrap_or(0);
        if generation.is_some_and(|generation| generation < newest) {
            return Ok(json!({"window": window, "closed": false, "stale": true}));
        }
        if let Some(generation) = generation {
            windows.generations.insert(window.to_owned(), generation);
        }
        windows.by_name.remove(window).is_some()
    };
    // The task sees the last window gone and ends.
    conn.chat_windows.wake.notify_one();
    Ok(json!({"window": window, "closed": closed}))
}

/// A session record of `kind` changed a chat's activity (`chats::push_activity`): the
/// connection's windows recompute when one of them may show the change
/// (`WindowState::shows_activity_of`). `chat` reads the session's chat key, only when a window is
/// open. A session whose chat changed since its last activity here, a `tags` or `purged` record,
/// and any record once a tag the window's rows read has expired (an `archived` or `spawnedBy`
/// lapses with no record and folds or unfolds another chat) recompute every window. A recompute
/// under way may have read the activity before this record, so it is always followed by
/// another; else the windows' last rows decide. `folds` reads whether a chat folds under a parent
/// now, once, only for a window that ranks a query or counts its total.
pub(super) fn activity_changed(
    conn: &Conn,
    session: &str,
    kind: &str,
    chat: impl FnOnce() -> Option<String>,
    folds: impl FnOnce(&str) -> bool,
) {
    if lock(&conn.chat_windows.windows).by_name.is_empty() {
        // Nothing is shown: what each session continued is learned again once a window opens.
        lock(&conn.chat_windows.chat_of).clear();
        return;
    }
    // Any window may show these: no lookup (a purged session is not found by its id).
    if matches!(kind, "tags" | "purged") {
        if kind == "purged" {
            lock(&conn.chat_windows.chat_of).remove(session);
        }
        wake_for_activity(conn);
        #[cfg(test)]
        heard(conn, session);
        return;
    }
    // Read with no windows lock held: it takes the hub's session and metadata locks.
    let chat = chat();
    // A session first heard here, or one that moved to another chat: its earlier chat's row may
    // change too, and only a recompute reads which that was. Kept on every path, a recompute
    // under way included, so the next record compares with what the session continues now.
    let moved = lock(&conn.chat_windows.chat_of)
        .insert(session.to_owned(), chat.clone())
        .is_none_or(|before| before != chat);
    let running = conn.chat_windows.refreshing.try_lock().is_err();
    let (mut folds, mut folded) = (Some(folds), None);
    let mut folds_now = || {
        *folded.get_or_insert_with(|| {
            let read = folds.take();
            chat.as_deref().zip(read).is_some_and(|(chat, read)| read(chat))
        })
    };
    let shown = moved
        || running
        || lock(&conn.chat_windows.windows)
            .by_name
            .values()
            .any(|state| state.shows_activity_of(chat.as_deref(), kind, &mut folds_now));
    if shown {
        wake_for_activity(conn);
    }
    #[cfg(test)]
    heard(conn, session);
}

/// Starts the connection's task unless it runs: it recomputes the windows after each index change
/// and each wake, until the connection closes or its last window closes.
fn start(hub: &Arc<Hub>, service: &Arc<ChatService>, conn: &Arc<Conn>) {
    {
        let mut windows = lock(&conn.chat_windows.windows);
        if windows.task || windows.by_name.is_empty() {
            return;
        }
        windows.task = true;
    }
    let mut changes = service.subscribe();
    // What was said in a chat came in (a window that searches it shows the new matches).
    let mut text = service.text().subscribe();
    let (hub, service, conn) = (hub.clone(), service.clone(), conn.clone());
    let live = Live::new();
    // task-owner: the connection (R6): it ends with the connection, its last window or the runtime.
    tokio::spawn(async move {
        let _live = live;
        loop {
            {
                let mut windows = lock(&conn.chat_windows.windows);
                if windows.by_name.is_empty() {
                    windows.task = false;
                    return;
                }
            }
            let woken = conn.chat_windows.wake.notified();
            tokio::pin!(woken);
            #[cfg(test)]
            set_parked(&conn, || !woken.as_mut().enable());
            tokio::select! {
                () = conn.closed() => break,
                next = changes.recv() => match next {
                    // A lagged receiver missed changes, not the state: the recompute reads the index now.
                    Ok(_) | Err(RecvError::Lagged(_)) => {}
                    Err(RecvError::Closed) => break,
                },
                () = &mut woken => {}
                changed = text.changed() => if changed.is_err() { break },
            }
            #[cfg(test)]
            set_parked(&conn, || false);
            // The batches that came meanwhile: one recompute reads the index after all of them.
            while matches!(changes.try_recv(), Ok(_) | Err(TryRecvError::Lagged(_))) {}
            if refresh(&hub, &service, &conn, None).await.is_err() {
                // The recompute failed (its blocking task panicked): the client asks again.
                conn.send(&Message::notification("_acpmux/chats_lagged", json!({"dropped": 0})));
                break;
            }
        }
        let mut windows = lock(&conn.chat_windows.windows);
        windows.by_name.clear();
        windows.task = false;
    });
}

/// Recomputes every window of `conn` (or only `only`) and sends each one's message, if any: the rows are read
/// off the executor with no windows lock held (the index lock may be held by a scan), then each
/// window whose spec is unchanged takes its diff and sends it under the lock.
async fn refresh(
    hub: &Arc<Hub>,
    service: &Arc<ChatService>,
    conn: &Arc<Conn>,
    only: Option<&str>,
) -> Result<(), RpcError> {
    let one = conn.chat_windows.refreshing.clone().lock_owned().await;
    let specs: Vec<WindowSpec> = lock(&conn.chat_windows.windows)
        .by_name
        .values()
        .filter(|state| only.is_none_or(|only| state.spec.window == only))
        .map(|state| state.spec.clone())
        .collect();
    if specs.is_empty() {
        return Ok(());
    }
    #[cfg(test)]
    for spec in &specs {
        *lock(&RECOMPUTES).entry(spec.window.clone()).or_default() += 1;
    }
    let activity = hub.chat_activity();
    let read_with = activity.clone();
    let service = service.clone();
    let (rows, _one) = tokio::task::spawn_blocking(move || {
        let rows = specs
            .into_iter()
            .map(|spec| {
                #[cfg(test)]
                if let Some(slow) = lock(&SLOW_READS).get(&spec.window).copied() {
                    std::thread::sleep(slow);
                }
                (service.window_rows(&spec, &activity), spec)
            })
            .collect::<Vec<_>>();
        // The lock goes back with the rows: dropped with them if this recompute was.
        (rows, one)
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?;
    let mut windows = lock(&conn.chat_windows.windows);
    for (rows, spec) in rows {
        // A spec replaced meanwhile is recomputed by its own open, which waits for this one.
        let Some(state) = windows.by_name.get_mut(&spec.window).filter(|state| state.spec == spec)
        else {
            continue;
        };
        state.read_with(&read_with);
        if let Some(message) = state.next(rows) {
            conn.send(&Message::notification("_acpmux/chats_window_changed", message));
        }
    }
    Ok(())
}
