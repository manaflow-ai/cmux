//! `list-display-open` (`workspace-list-display-v1`): the Workspaces list in the Mac's display
//! order, in pages from one snapshot, then every change as an anchor delta (design:
//! `cmux-next-ios/docs/workspaces-snapshot-pages.md`).
//!
//! The Mac decides the order. It cuts snapshot S, the display sequence of the presentation the
//! phone shows (`cmux_mobile_workspaces_list::display::display_sequence` over this Mac's sidebar
//! order, `order::mac_order`) with each workspace's row, and replies with S's ids and its first
//! page. It then pushes S's other pages without being asked, and each change after S as a
//! `list-display-delta` of anchor ops; a pending change always goes out before the next page.
//! The phone draws the sequence as given (`paged::PagedList`) and orders nothing itself.
//!
//! A channel's state (S, the entries and rows it last sent, its deltas) stays
//! [`RETAIN_AFTER_CLOSE`] after its stream ends, or until its log passes [`RETAIN_OPS`] ops, so a
//! phone that reconnects with `resume: {snapshot, seq}` gets the deltas after `seq` and one more
//! for what changed while it was away; otherwise `too_old` and a fresh open.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, LazyLock, Mutex, PoisonError};
use std::time::{Duration, Instant};

use cmux_mobile_workspaces_list::display::{
    self, DisplayEntry, MacSlot, Presentation, SequenceOptions,
};
use cmux_mobile_workspaces_list::order::{self, Folds, LiveRow};
use cmux_mobile_workspaces_list::paged::{Delta, Opened, Page, Row, Snapshot};
use serde::Deserialize;
use serde_json::{Value, json};

use super::*;

/// `list-display-open`, its pushed `list-display-page` and `list-display-delta` events, and
/// `list-display-want`.
pub const WORKSPACE_LIST_DISPLAY_CAPABILITY: &str = "workspace-list-display-v1";
/// The first page: the phone's first screen, with room to scroll.
pub(crate) const FIRST_PAGE_BYTES: usize = 32 * 1024;
/// Every later page.
pub(crate) const PAGE_BYTES: usize = 32 * 1024;
/// How long a channel's log stays after its stream ends.
pub(crate) const RETAIN_AFTER_CLOSE: Duration = Duration::from_secs(10 * 60);
/// The most ops a channel's log keeps; past them a resume is `too_old`.
pub(crate) const RETAIN_OPS: usize = 4_096;
/// Changes landing this close together go out as one delta.
const COALESCE: Duration = Duration::from_millis(50);

/// Where the phone left off.
#[derive(Debug, Clone, Deserialize)]
pub(crate) struct Resume {
    pub snapshot: String,
    pub seq: u64,
}

/// `list-display-open`'s parameters.
#[derive(Debug, Clone, Deserialize)]
pub(crate) struct OpenRequest {
    pub presentation: Presentation,
    /// The id the phone knows this Mac by: the entries' `mac`. Default: the Mac's registry id.
    #[serde(default)]
    pub mac: Option<String>,
    /// Groups the phone folded (group item id -> folded). Their members stay in the sequence,
    /// marked `hidden`.
    #[serde(default)]
    pub folds: Folds,
    /// Something is drawn under the list (another Mac's fold): the Workspaces title stays.
    #[serde(default)]
    pub other_sections_shown: bool,
    #[serde(default)]
    pub resume: Option<Resume>,
    /// The first page's bytes (default [`FIRST_PAGE_BYTES`]).
    #[serde(default)]
    pub first_bytes: Option<usize>,
}

/// One phone's list: S, what the Mac sent since, and the pages still to send.
pub(crate) struct Channel {
    pub client: u64,
    request: OpenRequest,
    snapshot: Snapshot,
    seq: u64,
    /// Every delta sent, oldest first, while under [`RETAIN_OPS`] ops.
    log: VecDeque<Delta>,
    log_ops: usize,
    /// The seq the log starts after: a resume from before it is `too_old`.
    log_from: u64,
    pages: VecDeque<Page>,
    closed_at: Option<Instant>,
}

/// Channels by snapshot id.
static CHANNELS: LazyLock<Mutex<HashMap<String, Arc<Mutex<Channel>>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn channels() -> std::sync::MutexGuard<'static, HashMap<String, Arc<Mutex<Channel>>>> {
    CHANNELS.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Drops channels past their retention.
fn sweep(now: Instant) {
    channels().retain(|_, channel| {
        let channel = channel.lock().unwrap_or_else(PoisonError::into_inner);
        channel.closed_at.is_none_or(|closed| now.duration_since(closed) < RETAIN_AFTER_CLOSE)
    });
}

/// The Mac's list now, for `request`: the display sequence and each workspace's row (keyed by
/// its entry id), as `client` may see it.
pub(crate) fn display_now(
    mux: &Mux,
    client: u64,
    request: &OpenRequest,
) -> anyhow::Result<(Vec<DisplayEntry>, HashMap<String, Row>)> {
    let hidden = incognito_remote::list_view(mux, client);
    let mut tree = list_workspaces_reply(mux)?;
    if let Some(hidden) = &hidden {
        hidden.prune_reply(&mut tree);
    }
    let (session, doc) = crate::resource_api::read_committed_registry(mux, |connection, _| {
        let session = crate::state::values::local_registry_id(connection)?;
        let doc = if crate::state::sidebar_doc_store::is_migrated(connection)? {
            Some(crate::state::sidebar_doc_store::with_doc(connection, |doc| Ok(doc.clone()))?)
        } else {
            None
        };
        Ok((session, doc))
    })?;
    let mac = request.mac.clone().unwrap_or_else(|| session.clone());
    let rows: Vec<Value> = match tree.get_mut("workspaces").map(Value::take) {
        Some(Value::Array(rows)) => rows,
        _ => Vec::new(),
    };
    // Home is drawn apart from the list.
    let rows: Vec<Value> = rows
        .into_iter()
        .filter(|row| row.get("kind").and_then(Value::as_str) != Some("home"))
        .collect();
    let live: Vec<LiveRow> = rows
        .iter()
        .filter_map(|row| {
            let key = row.get("key").and_then(Value::as_str)?;
            let title = row
                .get("title")
                .and_then(Value::as_str)
                .filter(|title| !title.is_empty())
                .or_else(|| row.get("name").and_then(Value::as_str))
                .unwrap_or_default();
            Some(LiveRow {
                id: Arc::from(key),
                resource: row.get("resource_id").and_then(Value::as_str).map(Arc::from),
                title: Arc::from(title),
                last_activity: None,
            })
        })
        .collect();
    let needs = needs_you(mux, &rows);
    let order = order::mac_order(&session, doc.as_ref(), &live, &request.folds);
    let slots = [MacSlot { mac: &mac, order: &order, live: true }];
    let entries = display::display_sequence(
        &slots,
        SequenceOptions {
            presentation: request.presentation,
            other_sections_shown: request.other_sections_shown,
        },
        &mut |_, key| needs.contains(key),
    );
    let rows = rows
        .into_iter()
        .filter_map(|row| {
            let key = row.get("key").and_then(Value::as_str)?.to_owned();
            Some((display::workspace_id(&mac, &key), row))
        })
        .collect();
    Ok((entries, rows))
}

/// The keys of the workspaces whose agent waits for the person: an agent in one of their live
/// tabs reported `blocked`, or a tab is marked for the person's attention (`tab-attention-v1`).
/// The phone's own rule (`DaemonTree`) also counts an acpmux chat's pending permission, which
/// the daemon does not hold yet.
fn needs_you(mux: &Mux, rows: &[Value]) -> HashSet<String> {
    let blocked: HashSet<u64> = mux
        .list_agents(None, Some(crate::AgentState::Blocked))
        .into_iter()
        .map(|record| record.surface)
        .collect();
    let mut out = HashSet::new();
    for row in rows {
        let Some(key) = row.get("key").and_then(Value::as_str) else { continue };
        let tabs = row
            .get("screens")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|screen| screen.get("panes").and_then(Value::as_array))
            .flatten()
            .filter_map(|pane| pane.get("tabs").and_then(Value::as_array))
            .flatten();
        for tab in tabs {
            if tab.get("dead").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            let waiting =
                tab.get("surface").and_then(Value::as_u64).is_some_and(|s| blocked.contains(&s))
                    || tab.get("attention").is_some_and(|mark| !mark.is_null());
            if waiting {
                out.insert(key.to_owned());
                break;
            }
        }
    }
    out
}

fn snapshot_id(mux: &Mux) -> String {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    format!("{}-{nanos:x}-{n}", mux.session_public_id.as_str())
}

/// What `list-display-open` answers.
pub(crate) enum Opening {
    /// A new snapshot: S's ids and first page.
    Fresh { opened: Opened, too_old: bool },
    /// The channel the phone resumes: the deltas after its seq, the last one for what changed
    /// while it was away.
    Resumed { snapshot: String, deltas: Vec<Delta> },
}

impl Channel {
    /// Opens `request`'s channel: a resume of a held one when its log reaches back to the
    /// phone's seq, else a new snapshot.
    pub(crate) fn open(
        mux: &Mux,
        client: u64,
        request: OpenRequest,
    ) -> anyhow::Result<(Arc<Mutex<Channel>>, Opening)> {
        sweep(Instant::now());
        let mut too_old = false;
        if let Some(resume) = &request.resume {
            let held = channels().get(&resume.snapshot).cloned();
            if let Some(held) = held {
                let mut channel = held.lock().unwrap_or_else(PoisonError::into_inner);
                if channel.request.presentation == request.presentation
                    && let Some(mut deltas) = channel.deltas_after(resume.seq)
                {
                    channel.client = client;
                    channel.closed_at = None;
                    channel.request.folds = request.folds.clone();
                    if let Some(delta) = channel.advance(mux)? {
                        deltas.push(delta);
                    }
                    let snapshot = channel.snapshot.id.clone();
                    drop(channel);
                    return Ok((held, Opening::Resumed { snapshot, deltas }));
                }
            }
            too_old = true;
        }
        let (entries, rows) = display_now(mux, client, &request)?;
        let snapshot = Snapshot::new(snapshot_id(mux), 0, entries, rows);
        let mut pages: VecDeque<Page> = snapshot
            .pages_from(request.first_bytes.unwrap_or(FIRST_PAGE_BYTES).max(1), PAGE_BYTES)
            .into();
        let opened = snapshot.opened_with(pages.pop_front());
        let channel = Arc::new(Mutex::new(Channel {
            client,
            request,
            snapshot,
            seq: 0,
            log: VecDeque::new(),
            log_ops: 0,
            log_from: 0,
            pages,
            closed_at: None,
        }));
        channels().insert(opened.snapshot.clone(), channel.clone());
        Ok((channel, Opening::Fresh { opened, too_old }))
    }

    /// The logged deltas after `seq`, or `None` when the log no longer reaches back to it.
    fn deltas_after(&self, seq: u64) -> Option<Vec<Delta>> {
        if seq < self.log_from || seq > self.seq {
            return None;
        }
        Some(self.log.iter().filter(|delta| delta.seq > seq).cloned().collect())
    }

    /// The delta from what this channel last sent to the Mac's list now, logged; `None` when
    /// nothing the phone sees changed.
    pub(crate) fn advance(&mut self, mux: &Mux) -> anyhow::Result<Option<Delta>> {
        let (entries, rows) = display_now(mux, self.client, &self.request)?;
        let delta = self.snapshot.advance(self.seq + 1, entries, rows);
        if delta.ops.is_empty() {
            return Ok(None);
        }
        self.seq = delta.seq;
        self.log_ops += delta.ops.len();
        self.log.push_back(delta.clone());
        while self.log_ops > RETAIN_OPS
            && let Some(old) = self.log.pop_front()
        {
            self.log_ops -= old.ops.len();
            self.log_from = old.seq;
        }
        Ok(Some(delta))
    }

    /// The next page to push.
    pub(crate) fn next_page(&mut self) -> Option<Page> {
        self.pages.pop_front()
    }

    /// `list-display-want`: the page holding entry `from` of S goes next.
    pub(crate) fn want(&mut self, from: usize) {
        if let Some(at) = self
            .pages
            .iter()
            .position(|page| page.from <= from && from < page.from + page.entries.len())
            && let Some(page) = self.pages.remove(at)
        {
            self.pages.push_front(page);
        }
    }

    fn close(&mut self) {
        self.closed_at = Some(Instant::now());
    }
}

/// Whether `event` can change what the list shows.
fn moves_the_list(event: &MuxEvent) -> bool {
    matches!(
        event,
        MuxEvent::TreeChanged
            | MuxEvent::TreeDelta(_)
            | MuxEvent::WorkspacePresentationChanged(_)
            | MuxEvent::AgentChanged { .. }
            | MuxEvent::PersonalChanged { .. }
            | MuxEvent::TitleChanged { .. }
            | MuxEvent::Notification(_)
    )
}

/// `list-display-open`: answers S (or the resumed deltas), then pushes the rest on the
/// connection: a pending change's delta before each page, then deltas as the list changes.
pub(super) fn open(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
    request: OpenRequest,
) -> anyhow::Result<Value> {
    // Subscribed before S is cut: a change after the cut comes as a delta.
    let events = mux.subscribe_where(moves_the_list);
    let (channel, opening) = Channel::open(mux, client, request)?;
    let reply = match &opening {
        Opening::Fresh { opened, too_old } => {
            let mut reply = serde_json::to_value(opened)?;
            if *too_old {
                reply.set("too_old", json!(true));
            }
            reply
        }
        Opening::Resumed { snapshot, deltas } => {
            json!({"snapshot": snapshot, "resumed": true, "deltas": deltas})
        }
    };
    let writer = writer.clone();
    let outbound = writer.start_stream(&subscription_overflow_json())?;
    let stream_mux = mux.clone();
    std::thread::Builder::new().name("list-display-out".into()).spawn(move || {
        let interrupt = StreamInterrupt::new();
        writer.register_interrupt(&interrupt);
        outbound.register_interrupt(&interrupt);
        events.wake_on(&interrupt);
        let mut dirty = false;
        while writer.is_open() && outbound.is_open() {
            // Every change that landed: one delta, ahead of the next page.
            while let Ok(_event) = events.try_recv() {
                dirty = true;
            }
            if dirty {
                // The changes that land within COALESCE of the first go out with it.
                let until = Instant::now() + COALESCE;
                while events.recv_until_interrupted_or(&interrupt, Some(until)).is_ok() {}
                dirty = false;
                let delta =
                    channel.lock().unwrap_or_else(PoisonError::into_inner).advance(&stream_mux);
                match delta {
                    Ok(Some(delta)) => {
                        let mut value = serde_json::to_value(&delta).unwrap_or(Value::Null);
                        value.set("event", json!("list-display-delta"));
                        value.set("snapshot", json!(snapshot_of(&channel)));
                        if writer.send_stream_backpressured(&value, &outbound).is_err() {
                            break;
                        }
                    }
                    Ok(None) => {}
                    Err(error) => {
                        eprintln!("cmux-tui: list-display delta failed: {error:#}");
                        break;
                    }
                }
                continue;
            }
            let page = channel.lock().unwrap_or_else(PoisonError::into_inner).next_page();
            if let Some(page) = page {
                let mut value = serde_json::to_value(&page).unwrap_or(Value::Null);
                value.set("event", json!("list-display-page"));
                if writer.send_stream_backpressured(&value, &outbound).is_err() {
                    break;
                }
                continue;
            }
            match events.recv_until_interrupted(&interrupt) {
                Ok(_) => dirty = true,
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => continue,
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
            }
        }
        channel.lock().unwrap_or_else(PoisonError::into_inner).close();
    })?;
    Ok(reply)
}

fn snapshot_of(channel: &Arc<Mutex<Channel>>) -> String {
    channel.lock().unwrap_or_else(PoisonError::into_inner).snapshot.id.clone()
}

/// `list-display-want {snapshot, from}`: the page with entry `from` of S goes out next.
pub(super) fn want(client: u64, snapshot: &str, from: usize) -> anyhow::Result<Value> {
    let channel = channels()
        .get(snapshot)
        .cloned()
        .ok_or_else(|| anyhow::anyhow!("unknown list-display snapshot"))?;
    let mut channel = channel.lock().unwrap_or_else(PoisonError::into_inner);
    anyhow::ensure!(channel.client == client, "unknown list-display snapshot");
    channel.want(from);
    Ok(json!({}))
}

#[cfg(test)]
#[path = "list_display_tests.rs"]
mod list_display_tests;

#[cfg(test)]
#[path = "list_display_bench_tests.rs"]
mod list_display_bench_tests;
