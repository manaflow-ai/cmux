//! The Mac app's own Feed requests on the phone (manaflow-ai/cmux#33818): PRs held for Leo's
//! trial (`GitHubFeedSource.heldForTrial`), sign-ins and consent cards. The phone reads acpmux
//! and the daemon's notification ledger, never the app's `FeedModel`, so the app hands hostd
//! its open requests over stdin (`{"type":"needs_you","items":[...]}`, the whole set each time
//! it changes) and hostd:
//!
//! - serves that set on the `needs-you` service (one JSON object per change,
//!   `{"items":[...]}`), so the phone's Feed lists each open request at its time as a Needs you
//!   row and drops it once it closes;
//! - pushes each request once (kind `question`, event id `feed-<id>`). Which ids were pushed is
//!   kept on disk (`needs-you-pushed.json`), so an app or host restart, a reconnect or a re-sent
//!   set never pushes one twice, and a request that closes and opens again is not new either.
//!
//! The app stays a thin forwarder: every rule (what is valid, what is new, what was pushed)
//! lives here.

use std::collections::{HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use bytes::Bytes;
use cmux_mobile_link::ChannelEvent;
use cmux_mobile_link::api::NotifyEvent;
use cmux_mobile_link::link::{ChannelReceiver, ChannelSender};
use serde::{Deserialize, Serialize};
use tokio::sync::watch;

use crate::notify::{Reporter, text_label, valid_id};
use crate::services::Refusal;

/// At most this many open requests are served and pushed (the Mac pins far fewer).
pub const MAX_ITEMS: usize = 64;
/// How many pushed ids are remembered beyond the open ones.
pub const PUSHED_LIMIT: usize = 512;
/// The push event id of a request is this and its id.
pub const EVENT_PREFIX: &str = "feed-";

/// One open request of the Mac app's Feed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Request {
    /// The Feed item id (`fi_...`, stable for one PR or one sign-in).
    pub id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub body: String,
    /// The prompt kind (`review`, `signIn`, `approve`, ...).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub kind: String,
    /// Who posted it ("GitHub").
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub source: String,
    /// Where it opens (the PR), `https` only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default)]
    pub created_at_ms: i64,
}

/// The app's list made safe to serve and push: valid ids only, each once, texts cut and
/// redacted, `https` links only, at most [`MAX_ITEMS`]. A request with no title is dropped.
pub fn sanitize(items: Vec<Request>) -> Vec<Request> {
    let mut seen = HashSet::new();
    items
        .into_iter()
        .filter_map(|item| {
            // `feed-` and the id must fit a push event id (64): the phone finds the row by it.
            let id = valid_id(&item.id, 64 - EVENT_PREFIX.len())?;
            let title = text_label(&item.title, 200);
            if title.is_empty() || !seen.insert(id.clone()) {
                return None;
            }
            let url = item.url.filter(|url| url.len() <= 2048 && url.starts_with("https://"));
            Some(Request {
                id,
                title,
                body: text_label(&item.body, 400),
                kind: valid_id(&item.kind, 64).unwrap_or_default(),
                source: text_label(&item.source, 60),
                url,
                created_at_ms: item.created_at_ms.max(0),
            })
        })
        .take(MAX_ITEMS)
        .collect()
}

/// The push for `request`: an ask (kind `question`, so every phone that wants asks gets it)
/// with no options, which opens the Feed, where the request is a Needs you row.
pub fn push_event(request: &Request) -> NotifyEvent {
    NotifyEvent {
        event_id: format!("{EVENT_PREFIX}{}", request.id).chars().take(64).collect(),
        kind: "question".into(),
        agent: Some(if request.source.is_empty() { "cmux".into() } else { request.source.clone() }),
        title: Some(request.title.clone()),
        body: Some(request.body.clone()).filter(|b| !b.is_empty()),
        state: Some("waiting".into()),
        ..NotifyEvent::default()
    }
}

/// Which requests were pushed, on disk when given a path.
#[derive(Debug, Default)]
pub struct Pushed {
    seen: HashSet<String>,
    order: VecDeque<String>,
    path: Option<PathBuf>,
}

impl Pushed {
    /// The ids pushed before (none when the file is missing or unreadable).
    pub fn load(path: Option<PathBuf>) -> Self {
        let ids: Vec<String> = path
            .as_deref()
            .and_then(|p| std::fs::read(p).ok())
            .and_then(|data| serde_json::from_slice(&data).ok())
            .unwrap_or_default();
        let mut pushed = Self { path, ..Self::default() };
        for id in ids {
            if pushed.seen.insert(id.clone()) {
                pushed.order.push_back(id);
            }
        }
        pushed
    }

    /// The pushes for the requests of `open` never pushed before, recorded (and saved).
    pub fn pushes(&mut self, open: &[Request]) -> Vec<NotifyEvent> {
        let fresh: Vec<&Request> = open.iter().filter(|r| !self.seen.contains(&r.id)).collect();
        if fresh.is_empty() {
            return Vec::new();
        }
        for request in &fresh {
            self.seen.insert(request.id.clone());
            self.order.push_back(request.id.clone());
        }
        // Forget the oldest closed ones first; an open one is never forgotten (it would push again).
        let open_ids: HashSet<&str> = open.iter().map(|r| r.id.as_str()).collect();
        while self.order.len() > PUSHED_LIMIT {
            let Some(index) = self.order.iter().position(|id| !open_ids.contains(id.as_str())) else { break };
            if let Some(old) = self.order.remove(index) {
                self.seen.remove(&old);
            }
        }
        if let Some(path) = &self.path
            && let Err(error) = save(path, &self.order)
        {
            tracing::warn!(error, "could not save the pushed Needs you ids");
        }
        fresh.into_iter().map(push_event).collect()
    }
}

fn save(path: &Path, ids: &VecDeque<String>) -> Result<(), String> {
    let parent = path.parent().ok_or("no parent")?;
    std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    let data = serde_json::to_vec(ids).map_err(|e| e.to_string())?;
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, data).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp, path).map_err(|e| e.to_string())
}

/// None until the app sent its first set: before that the open requests are not known, and an
/// empty list served then would read as "every request closed" on the phone.
fn open_sender() -> &'static watch::Sender<Option<Vec<Request>>> {
    static OPEN: OnceLock<watch::Sender<Option<Vec<Request>>>> = OnceLock::new();
    OPEN.get_or_init(|| watch::channel(None).0)
}

/// The app's whole set of open requests (`needs_you` control line). Phones and the pusher hear
/// it only when it changed.
pub fn set(items: Vec<Request>) {
    let items = sanitize(items);
    open_sender().send_if_modified(|current| {
        if current.as_ref() == Some(&items) {
            return false;
        }
        *current = Some(items);
        true
    });
}

/// The open requests now and as they change (None: not known yet).
pub fn subscribe() -> watch::Receiver<Option<Vec<Request>>> {
    open_sender().subscribe()
}

/// Pushes each new open request once, until the process stops.
pub async fn run(reporter: Reporter) {
    let mut pushed = Pushed::load(Some(crate::config::default_state_dir().join("needs-you-pushed.json")));
    let mut open = subscribe();
    loop {
        let current = open.borrow_and_update().clone();
        for event in current.map(|open| pushed.pushes(&open)).unwrap_or_default() {
            reporter.send(event);
        }
        if open.changed().await.is_err() {
            return;
        }
    }
}

/// The `needs-you` service: `{"items":[...]}` now and on each change, until the phone closes it.
pub async fn serve(sender: &ChannelSender, mut receiver: ChannelReceiver) -> Result<(), Refusal> {
    let mut open = subscribe();
    loop {
        let current = open.borrow_and_update().clone();
        // Not known yet: nothing is sent until the app's first set arrives.
        if let Some(items) = current {
            let message = serde_json::json!({ "items": items });
            if sender.send(Bytes::from(message.to_string())).await.is_err() {
                return Ok(());
            }
        }
        loop {
            tokio::select! {
                changed = open.changed() => {
                    if changed.is_err() {
                        return Ok(());
                    }
                    break;
                }
                event = receiver.recv() => match event {
                    // Nothing to read from the phone; it only closes.
                    Some(ChannelEvent::Data(_)) => {}
                    Some(ChannelEvent::Closed(_)) | None => return Ok(()),
                },
            }
        }
    }
}

#[cfg(test)]
#[path = "needs_you_tests.rs"]
mod tests;
