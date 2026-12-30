//! The `FeedDO` stream over `cmux.wire/1` (`/v1/wire/feed`, feed.md
//! sections 4 and 6) as a pure state machine (Swift `CloudFeedSource` and
//! `FeedWireFrame`): frames in, frames to send and mirror changes out. The
//! owner sends a snapshot on subscribe and, on every commit, an event that
//! carries the items the commit changed and the ids still present; this
//! never replays ops itself. Intents go out as `op` frames with origin
//! `user`; an intent sent before a disconnect is resent with the same key
//! after the reconnect (the owner's ledger answers a decided key); nothing
//! new is sent while disconnected.
//!
//! Not `cmux_cloud_wire::StreamMirror`: the feed owner's events carry the
//! changed items, not the op log the mirror replays, and its subscribe asks
//! for the snapshot every time (resumed log events carry no items).

use std::collections::{HashMap, HashSet};

use std::fmt;

use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};
use serde_json::{Value, json};

use super::intent::{Intent, IntentKind};
use super::item::FeedItem;
use super::mirror::Reject;
use super::wire_de::{KeyStr, LenientFeedItem, LenientString, lenient_ignore};

/// The owner's path on the API origin.
pub const FEED_WIRE_PATH: &str = "/v1/wire/feed";

/// What the stream asks of the daemon.
#[derive(Clone, Debug, PartialEq)]
pub enum CloudAction {
    /// A text frame for the socket.
    Send(String),
    /// The welcome named the user (the reports mailbox is theirs).
    User(String),
    /// A snapshot made the mirror current: the stream is live.
    Snapshot { user: String, items: Vec<FeedItem> },
    /// One commit: the items it changed and the ids it removed.
    Event { items: Vec<FeedItem>, removed: Vec<String> },
    /// The owner settled one of this client's intents.
    Settled { key: String, reject: Option<Reject> },
    /// A provider's data changed for this person (`integration.changed`, a verified webhook): an
    /// invalidation with no payload the daemon passes on (the `github.changed` app stream).
    IntegrationChanged { provider: String },
    /// Whether the owner can push this provider's changes (`integration.watching {live}`): it
    /// has a usable, active connection. Not live, readers keep their slow re-read.
    IntegrationLive { provider: String, live: bool },
}

/// The providers whose changes the stream asks the owner to push (`integration.watch`).
pub const WATCHED_PROVIDERS: &[&str] = &["github"];

/// One decoded frame.
#[derive(Clone, Debug, PartialEq)]
pub enum Frame {
    Welcome { user: String },
    Snapshot { user: String, items: Vec<FeedItem> },
    Event { items: Vec<FeedItem>, present: Option<Vec<String>> },
    Reject { key: String, reject: Reject },
    Settled { key: String },
    IntegrationChanged { provider: String },
    IntegrationWatching { provider: String, live: bool },
    Ignored,
}

struct LenientBool(Option<bool>);
impl<'de> Deserialize<'de> for LenientBool {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<bool>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("json")
            }
            fn visit_bool<E>(self, v: bool) -> Result<Self::Value, E> {
                Ok(Some(v))
            }
            lenient_ignore!(None; i64, u64, f64, str, unit, seq, map);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

struct LenientPrincipal(Option<String>);
impl<'de> Deserialize<'de> for LenientPrincipal {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<String>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("json")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut user = None;
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    if key.as_ref() == "user" {
                        user = map.next_value::<LenientString>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(user)
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

struct LenientItemMap(Vec<FeedItem>);
impl<'de> Deserialize<'de> for LenientItemMap {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Vec<FeedItem>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("json")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::with_capacity(map.size_hint().unwrap_or(0));
                while let Some((_, item)) = map.next_entry::<IgnoredAny, LenientFeedItem>()? {
                    if let Some(item) = item.0 {
                        out.push(item);
                    }
                }
                Ok(out)
            }
            lenient_ignore!(Vec::new(); bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

#[derive(Default)]
struct LenientSnapshotState {
    user: String,
    items: Vec<FeedItem>,
}
impl<'de> Deserialize<'de> for LenientSnapshotState {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = LenientSnapshotState;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("json")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut user = None;
                let mut items = Vec::new();
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    match key.as_ref() {
                        "user" => user = map.next_value::<LenientString>()?.0,
                        "items" => items = map.next_value::<LenientItemMap>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(LenientSnapshotState { user: user.unwrap_or_default(), items })
            }
            lenient_ignore!(LenientSnapshotState::default(); bool, i64, u64, f64, str, unit, seq);
        }
        d.deserialize_any(V)
    }
}

struct LenientItemVec(Vec<FeedItem>);
impl<'de> Deserialize<'de> for LenientItemVec {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Vec<FeedItem>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("json")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0));
                while let Some(item) = seq.next_element::<LenientFeedItem>()? {
                    if let Some(item) = item.0 {
                        out.push(item);
                    }
                }
                Ok(out)
            }
            lenient_ignore!(Vec::new(); bool, i64, u64, f64, str, unit, map);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

struct LenientPresent(Option<Vec<String>>);
impl<'de> Deserialize<'de> for LenientPresent {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<Vec<String>>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("json")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0));
                while let Some(id) = seq.next_element::<LenientString>()? {
                    if let Some(id) = id.0 {
                        out.push(id);
                    }
                }
                Ok(Some(out))
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, map);
        }
        Ok(Self(d.deserialize_any(V)?))
    }
}

impl Frame {
    pub fn decode(text: &str) -> Self {
        struct FrameVisitor;
        impl<'de> Visitor<'de> for FrameVisitor {
            type Value = Frame;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("frame")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Frame, A::Error> {
                let (mut t, mut idempotency_key, mut principal_user, mut state) =
                    (None, None, None, None);
                let (mut items, mut present, mut code, mut message) = (None, None, None, None);
                let (mut details, mut provider, mut live): (Option<Value>, _, _) =
                    (None, None, None);
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    match key.as_ref() {
                        "t" => t = map.next_value::<LenientString>()?.0,
                        "idempotency_key" => idempotency_key = map.next_value::<LenientString>()?.0,
                        "principal" => principal_user = map.next_value::<LenientPrincipal>()?.0,
                        "state" => state = Some(map.next_value::<LenientSnapshotState>()?),
                        "items" => items = Some(map.next_value::<LenientItemVec>()?.0),
                        "present" => present = map.next_value::<LenientPresent>()?.0,
                        "code" => code = map.next_value::<LenientString>()?.0,
                        "message" => message = map.next_value::<LenientString>()?.0,
                        "details" => details = Some(map.next_value::<Value>()?),
                        "provider" => provider = map.next_value::<LenientString>()?.0,
                        "live" => live = map.next_value::<LenientBool>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(match t.as_deref() {
                    Some("welcome") => {
                        principal_user.map_or(Frame::Ignored, |user| Frame::Welcome { user })
                    }
                    Some("snapshot") => {
                        let (user, items) = state
                            .map_or_else(|| (String::new(), Vec::new()), |s| (s.user, s.items));
                        Frame::Snapshot { user, items }
                    }
                    Some("event") => Frame::Event { items: items.unwrap_or_default(), present },
                    Some("reject") => match idempotency_key {
                        Some(key) => Frame::Reject {
                            key,
                            reject: reject_owned(
                                code.as_deref().unwrap_or_default(),
                                message.as_deref().unwrap_or_default(),
                                details,
                            ),
                        },
                        None => Frame::Ignored,
                    },
                    Some("request-settled") => {
                        idempotency_key.map_or(Frame::Ignored, |key| Frame::Settled { key })
                    }
                    Some("integration.changed") => provider
                        .map_or(Frame::Ignored, |provider| Frame::IntegrationChanged { provider }),
                    Some("integration.watching") => match (provider, live) {
                        (Some(provider), Some(live)) => {
                            Frame::IntegrationWatching { provider, live }
                        }
                        _ => Frame::Ignored,
                    },
                    _ => Frame::Ignored,
                })
            }
            lenient_ignore!(Frame::Ignored; bool, i64, u64, f64, str, unit, seq);
        }
        struct Wrapper(Frame);
        impl<'de> Deserialize<'de> for Wrapper {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                Ok(Self(d.deserialize_any(FrameVisitor)?))
            }
        }
        serde_json::from_str::<Wrapper>(text).map_or(Frame::Ignored, |w| w.0)
    }
}

fn reject_owned(code: &str, message: &str, details: Option<Value>) -> Reject {
    match code {
        "feed.closed" => details
            .and_then(|d| match d {
                Value::Object(mut map) => map.remove("item"),
                _ => None,
            })
            .and_then(FeedItem::from_owned_value)
            .map_or_else(
                || Reject::Other(message.to_owned()),
                |item| Reject::Closed(Box::new(item)),
            ),
        "feed.moving" => Reject::Moving,
        "validation.invalid" => Reject::Invalid(message.to_owned()),
        _ => Reject::Other(format!("{code}: {message}")),
    }
}

/// A reject frame as the client's typed refusal.
pub fn reject(code: &str, message: &str, details: Option<&Value>) -> Reject {
    match code {
        "feed.closed" => details
            .and_then(|details| details.get("item"))
            .and_then(FeedItem::from_value)
            .map_or_else(
                || Reject::Other(message.to_owned()),
                |item| Reject::Closed(Box::new(item)),
            ),
        "feed.moving" => Reject::Moving,
        "validation.invalid" => Reject::Invalid(message.to_owned()),
        _ => Reject::Other(format!("{code}: {message}")),
    }
}

/// Most item ids one read, archive or snooze op carries (the cloud owner's limit). A longer
/// intent goes to the cloud as several ops (``CloudStream::send``), settled as one.
pub const MAX_INTENT_IDS: usize = 256;

/// Most item ids one `read` intent carries: every item the view shows (``MAX_VIEW_ENTRIES``),
/// so the Inbox's Mark All Read is one page call (one gesture) however long the Inbox is.
pub const MAX_READ_IDS: usize = super::view::MAX_VIEW_ENTRIES;

/// The owner's op params of one intent (Swift `FeedWireEncode.op`), one per op, or none when it
/// has nothing to send. An item list goes as ops of at most [`MAX_INTENT_IDS`] ids. Mark All Read
/// sends the owner's `all` (it also reads an item posted between the click and the commit), and
/// only while an unread item posted by `before` is known.
pub fn op_params(intent: &Intent, unread_before: impl Fn(i64) -> bool) -> Vec<Value> {
    let parts = |items: &[String], extra: Option<i64>| -> Vec<Value> {
        items
            .chunks(MAX_INTENT_IDS)
            .map(|chunk| match extra {
                Some(until) => json!({"items": chunk, "until": until}),
                None => json!({"items": chunk}),
            })
            .collect()
    };
    match &intent.kind {
        IntentKind::Answer { item, value } => vec![json!({"item": item, "answer": value})],
        IntentKind::Decline { item } => vec![json!({"item": item, "reason": "declined"})],
        IntentKind::Read { items } | IntentKind::Archive { items } => parts(items, None),
        IntentKind::Snooze { items, until } => parts(items, Some(*until)),
        IntentKind::MarkAllRead { before } => {
            if unread_before(*before) {
                vec![json!({"all": true})]
            } else {
                Vec::new()
            }
        }
    }
}

/// The idempotency key of part `index` of an intent sent as several ops: the first keeps the
/// intent's key, so an intent of one op is sent as before.
fn part_key(key: &str, index: usize) -> String {
    if index == 0 { key.to_owned() } else { format!("{key}:{}", index.saturating_add(1)) }
}

/// The stream's client state across connections.
#[derive(Default)]
pub struct CloudStream {
    stream: String,
    /// A snapshot arrived on this connection.
    live: bool,
    active: bool,
    /// Ops of intents sent and not settled, in send order (resent in that
    /// order on reconnect): the intent's key, the op's key, the frame.
    unsettled: Vec<(String, String, String)>,
    rejects: HashMap<String, Reject>,
    /// The first refusal of an intent sent as several ops, while another op is unsettled.
    part_rejects: HashMap<String, Reject>,
    /// Unread items and when they were posted, for Mark All Read.
    unread: HashMap<String, i64>,
    known: HashSet<String>,
}

impl CloudStream {
    pub fn new() -> Self {
        Self::default()
    }

    /// A snapshot arrived on the current connection: intents go out.
    pub fn is_live(&self) -> bool {
        self.live
    }

    /// A new socket opened: nothing is live until its snapshot.
    pub fn on_connect(&mut self) {
        self.live = false;
    }

    /// The socket closed.
    pub fn on_disconnect(&mut self) {
        self.live = false;
    }

    /// Sign-out or another account: forgets every intent and item. Returns
    /// the keys of the intents that never settled (refuse them).
    pub fn reset(&mut self) -> Vec<String> {
        let mut keys: Vec<String> = Vec::new();
        for (key, _, _) in self.unsettled.drain(..) {
            if !keys.contains(&key) {
                keys.push(key);
            }
        }
        *self = Self { active: self.active, ..Self::default() };
        keys
    }

    /// One intent for the owner: the frames to send (one per op; none when
    /// there is nothing to send, it settles at once), or `Err` while the
    /// stream is not live (refused, nothing queues). An intent of several ops
    /// settles once every op did, with the first refusal.
    pub fn send(&mut self, intent: &Intent) -> Result<Vec<String>, Reject> {
        if !self.live {
            return Err(Reject::Disconnected);
        }
        let unread = &self.unread;
        let parts = op_params(intent, |cut| unread.values().any(|posted| *posted <= cut));
        let mut frames = Vec::with_capacity(parts.len());
        for (index, params) in parts.into_iter().enumerate() {
            let key = part_key(&intent.key, index);
            let frame = json!({
                "t": "op",
                "op": intent.op(),
                "params": params,
                "idempotency_key": key,
                "origin": "user",
            })
            .to_string();
            self.unsettled.push((intent.key.clone(), key, frame.clone()));
            frames.push(frame);
        }
        Ok(frames)
    }

    /// The app's active state for the owner's push rule (a Mac in use gets
    /// banners, not iPhone pushes): the frame to send now, if live.
    pub fn set_presence(&mut self, active: bool) -> Option<String> {
        self.active = active;
        self.presence_frame()
    }

    /// Only on a live stream: a reconnect sends presence after its snapshot, never before the
    /// subscribe.
    fn presence_frame(&self) -> Option<String> {
        (self.live && !self.stream.is_empty()).then(|| {
            json!({"t": "presence.set", "stream": self.stream, "state": {"active": self.active, "client": "mac"}})
                .to_string()
        })
    }

    /// Applies one frame.
    pub fn on_text(&mut self, text: &str) -> Vec<CloudAction> {
        self.on_frame(Frame::decode(text))
    }

    pub fn on_frame(&mut self, frame: Frame) -> Vec<CloudAction> {
        let mut actions = Vec::new();
        match frame {
            Frame::Welcome { user } => {
                self.stream = format!("feed:{user}");
                // No `after_seq`: resumed log events carry no items, so a
                // (re)subscribe always takes the snapshot.
                let pending: Vec<&str> =
                    self.unsettled.iter().map(|(_, key, _)| key.as_str()).collect();
                actions.push(CloudAction::User(user));
                actions.push(CloudAction::Send(
                    json!({"t": "subscribe", "stream": self.stream, "pending": pending})
                        .to_string(),
                ));
            }
            Frame::Snapshot { user, items } => {
                self.live = true;
                self.known = items.iter().map(|item| item.id.clone()).collect();
                self.unread = items
                    .iter()
                    .filter(|item| item.is_unread())
                    .map(|item| (item.id.clone(), item.created_at))
                    .collect();
                actions.push(CloudAction::Snapshot { user, items });
                if let Some(frame) = self.presence_frame() {
                    actions.push(CloudAction::Send(frame));
                }
                // Every live connection asks again: the owner forgets a listener whose sockets closed.
                for provider in WATCHED_PROVIDERS {
                    actions.push(CloudAction::Send(
                        json!({"t": "integration.watch", "provider": provider}).to_string(),
                    ));
                }
                for (_, _, frame) in &self.unsettled {
                    actions.push(CloudAction::Send(frame.clone()));
                }
            }
            Frame::Event { items, present } => {
                for item in &items {
                    self.known.insert(item.id.clone());
                    if item.is_unread() {
                        self.unread.insert(item.id.clone(), item.created_at);
                    } else {
                        self.unread.remove(&item.id);
                    }
                }
                let mut removed = Vec::new();
                if let Some(present) = present {
                    let present: HashSet<String> = present.into_iter().collect();
                    removed = self.known.difference(&present).cloned().collect();
                    removed.sort();
                    for id in &removed {
                        self.known.remove(id);
                        self.unread.remove(id);
                    }
                }
                if !items.is_empty() || !removed.is_empty() {
                    actions.push(CloudAction::Event { items, removed });
                }
            }
            Frame::Reject { key, reject } => {
                self.rejects.insert(key, reject);
            }
            Frame::Settled { key } => {
                let reject = self.rejects.remove(&key);
                if let Some(index) = self.unsettled.iter().position(|(_, sent, _)| *sent == key) {
                    let (intent, _, _) = self.unsettled.remove(index);
                    if self.unsettled.iter().any(|(other, _, _)| *other == intent) {
                        if let Some(reject) = reject {
                            self.part_rejects.entry(intent).or_insert(reject);
                        }
                    } else {
                        let reject = self.part_rejects.remove(&intent).or(reject);
                        actions.push(CloudAction::Settled { key: intent, reject });
                    }
                }
            }
            Frame::IntegrationChanged { provider } => {
                if self.live && WATCHED_PROVIDERS.contains(&provider.as_str()) {
                    actions.push(CloudAction::IntegrationChanged { provider });
                }
            }
            Frame::IntegrationWatching { provider, live } => {
                if self.live && WATCHED_PROVIDERS.contains(&provider.as_str()) {
                    actions.push(CloudAction::IntegrationLive { provider, live });
                }
            }
            Frame::Ignored => {}
        }
        actions
    }
}
