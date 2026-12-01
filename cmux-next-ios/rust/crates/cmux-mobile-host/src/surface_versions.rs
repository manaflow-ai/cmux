//! `surface-versions`: where each surface the phone shows stands on this Mac, pushed as it
//! changes (Leo, 2026-11-30: "just because you have a link, the ui should probably update
//! intelligently"; "Can these be safely and quickly self-updating").
//!
//! The phone opens the channel with its focus as args (`{onScreen, pinned}`,
//! [`cmux_mobile_link::surface_freshness::Focus`]) and sends a new focus as a message whenever it
//! changes. hostd follows acpmux on its own connection (`_acpmux/watch`, the first
//! [`BACKGROUND_CHATS`] rows), and from each change takes the surface's version straight from the
//! store's own numbers: the chat list's `listSeq` and a chat's `lastSeq` under the daemon run's
//! `listEpoch`. Nothing here counts; a new acpmux run is a new epoch, which the phone refetches.
//!
//! Each message to the phone is [`surface_freshness::encode`]d (`{"v":[["c:<id>","<epoch>",
//! <seq>],...]}`):
//!
//! - a change to an on-screen surface goes out within [`PUSH_MIN_INTERVAL_MS`] (one per surface
//!   per window, at most [`surface_freshness::PUSH_BYTES_PER_SEC`] bytes a second);
//! - every [`HEARTBEAT`], and at once after the phone's focus changes, the versions of the list,
//!   the on-screen and pinned chats and the [`BACKGROUND_CHATS`] most recently active others, at
//!   most [`surface_freshness::HEARTBEAT_MAX_BYTES`], only those not told already.
//!
//! The rest of the chats are not followed at all: their rows come with the list. What hostd holds
//! per channel is bounded by that set ([`MacVersions`]), so the cost is the same with 500 chats as
//! with 40.
//!
//! Every acpmux message passes [`crate::acpmux_policy::filter_response`] under the link's session
//! exposure first, as the `acpmux` channel's do: a chat the phone may not see is never named.
//! Terminals are not here yet: their output keeps coming on their own `daemon` channel.

use std::collections::HashSet;
use std::time::{Duration, Instant};

use bytes::Bytes;
use cmux_mobile_link::ChannelEvent;
use cmux_mobile_link::link::{ChannelReceiver, ChannelSender};
use cmux_mobile_link::surface_freshness::{
    self, BACKGROUND_CHATS, Focus, MacVersions, PUSH_MIN_INTERVAL_MS, Surface, Version, VersionPush,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message;

use crate::config::ServiceConfig;
use crate::services::{Peer, Refusal};

/// How often the versions not pushed on change are said again.
pub const HEARTBEAT: Duration = Duration::from_secs(5);
/// The longest a focus message may be: a few dozen keys.
const MAX_FOCUS_BYTES: usize = 16 * 1024;

/// What one acpmux message says about the stores' versions.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Seen {
    pub epoch: Option<String>,
    pub list_seq: Option<u64>,
    /// Chats and their `lastSeq`, in the order acpmux sent them (a watch page is newest first).
    pub chats: Vec<(String, u64)>,
    pub gone: Vec<String>,
}

/// The versions in one acpmux message (already filtered): a `_acpmux/watch` reply's
/// `listEpoch`, `listSeq` and rows, or a `_acpmux/session_changed`'s `listSeq` and session.
pub fn seen(value: &Value) -> Seen {
    let mut out = Seen::default();
    if let Some(result) = value.get("result") {
        out.epoch = result.get("listEpoch").and_then(Value::as_str).map(str::to_owned);
        out.list_seq = result.get("listSeq").and_then(Value::as_u64);
        for row in result.get("sessions").and_then(Value::as_array).into_iter().flatten() {
            if let (Some(id), Some(seq)) =
                (row.get("sessionId").and_then(Value::as_str), row.get("lastSeq").and_then(Value::as_u64))
            {
                out.chats.push((id.to_owned(), seq));
            }
        }
        return out;
    }
    if value.get("method").and_then(Value::as_str) != Some("_acpmux/session_changed") {
        return out;
    }
    let Some(params) = value.get("params") else { return out };
    out.list_seq = params.get("listSeq").and_then(Value::as_u64);
    let session = params.get("session");
    let Some(id) =
        session.and_then(|s| s.get("sessionId")).or_else(|| params.get("sessionId")).and_then(Value::as_str)
    else {
        return out;
    };
    let kind = params.get("kind").and_then(Value::as_str);
    if kind == Some("purged") {
        out.gone.push(id.to_owned());
        return out;
    }
    // The summary's `lastSeq` is the chat's store; the record's own `seq` when an older acpmux
    // sends no summary seq.
    let seq = session.and_then(|s| s.get("lastSeq")).or_else(|| params.get("seq")).and_then(Value::as_u64);
    if let Some(seq) = seq {
        out.chats.push((id.to_owned(), seq));
    }
    out
}

/// One channel's state: the versions held and what is due to the phone.
#[derive(Debug, Default)]
pub struct Channel {
    epoch: Option<String>,
    versions: MacVersions,
    push: VersionPush,
}

impl Channel {
    pub fn new(focus: Focus) -> Self {
        let mut channel = Self::default();
        channel.focus(focus);
        channel
    }

    pub fn focus(&mut self, focus: Focus) {
        self.push.set_on_screen(focus.on_screen.clone());
        self.versions.set_focus(focus);
    }

    /// Takes what one acpmux message says.
    pub fn take(&mut self, seen: Seen) {
        if let Some(epoch) = seen.epoch {
            self.epoch = Some(epoch);
        }
        // Versions only under a known epoch: a change before the watch's reply waits for it.
        let Some(epoch) = self.epoch.clone() else { return };
        if let Some(seq) = seen.list_seq {
            let version = Version::of_store(epoch.clone(), seq);
            self.versions.list_changed(version.clone());
            self.push.changed(Surface::List, version);
        }
        // A watch page is newest first: the newest goes in last, so it ranks most recent.
        for (id, seq) in seen.chats.into_iter().rev() {
            let version = Version::of_store(epoch.clone(), seq);
            self.versions.chat_changed(&id, version.clone());
            self.push.changed(Surface::Chat(id), version);
        }
        for id in seen.gone {
            self.versions.chat_gone(&id);
        }
    }

    /// The pushes due now.
    pub fn due(&mut self, now_ms: u64) -> Vec<surface_freshness::Update> {
        self.push.due(now_ms)
    }

    /// The heartbeat's catch-up now.
    pub fn heartbeat(&mut self, now_ms: u64) -> Vec<surface_freshness::Update> {
        self.push.heartbeat(self.versions.current(), now_ms)
    }

    /// Chats held (a bound check).
    pub fn chat_count(&self) -> usize {
        self.versions.chat_count()
    }
}

/// Serves one phone's `surface-versions` channel until either side closes.
pub async fn serve(
    config: &ServiceConfig,
    peer: &Peer,
    args: &Value,
    sender: &ChannelSender,
    mut receiver: ChannelReceiver,
) -> Result<(), Refusal> {
    if let Some(exposure) = &peer.session_exposure
        && !exposure.borrow().available
    {
        return Err(Refusal::new("forbidden", "session exposure state is unavailable"));
    }
    let socket = crate::services::connect_acpmux(&config.acpmux).await?;
    let (mut sink, mut source) = socket.split();
    let requests = [
        json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientInfo":{"name":"cmux-mobile-host-surface-versions","version":"1"},"clientCapabilities":{}}}),
        json!({"jsonrpc":"2.0","id":2,"method":"_acpmux/watch","params":{"enabled":true,"limit":BACKGROUND_CHATS}}),
    ];
    for request in requests {
        sink.send(Message::Text(request.to_string().into()))
            .await
            .map_err(|e| Refusal::new("unavailable", e.to_string()))?;
    }
    let started = Instant::now();
    let now_ms = || started.elapsed().as_millis() as u64;
    let mut channel = Channel::new(Focus::from_value(args));
    let mut tick = tokio::time::interval(Duration::from_millis(PUSH_MIN_INTERVAL_MS));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut beat = tokio::time::interval(HEARTBEAT);
    beat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        let updates = tokio::select! {
            _ = tick.tick() => channel.due(now_ms()),
            _ = beat.tick() => channel.heartbeat(now_ms()),
            event = receiver.recv() => match event {
                Some(ChannelEvent::Data(bytes)) => {
                    if bytes.len() > MAX_FOCUS_BYTES {
                        return Err(Refusal::new("bad_request", "focus message too large"));
                    }
                    let Ok(value) = serde_json::from_slice::<Value>(&bytes) else { continue };
                    channel.focus(Focus::from_value(&value));
                    // A surface that just came on screen hears where it stands at once.
                    channel.heartbeat(now_ms())
                }
                Some(ChannelEvent::Closed(_)) | None => return Ok(()),
            },
            message = source.next() => {
                let text = match message {
                    Some(Ok(Message::Text(text))) => text.to_string(),
                    Some(Ok(Message::Close(_))) | None => {
                        return Err(Refusal::new("unavailable", "acpmux closed"));
                    }
                    Some(Ok(_)) => continue,
                    Some(Err(error)) => return Err(Refusal::new("unavailable", error.to_string())),
                };
                let exposure = peer.session_exposure.as_ref().map(|r| r.borrow().clone()).unwrap_or_default();
                let Some(text) = crate::acpmux_policy::filter_response(&text, &exposure, &HashSet::new()) else {
                    continue;
                };
                let Ok(value) = serde_json::from_str::<Value>(&text) else { continue };
                channel.take(seen(&value));
                continue;
            }
        };
        if updates.is_empty() {
            continue;
        }
        let message = surface_freshness::encode(&updates);
        if sender.send(Bytes::from(message)).await.is_err() {
            return Ok(());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn changed(id: &str, list_seq: u64, last_seq: u64) -> Value {
        json!({"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{
            "listSeq": list_seq, "seq": last_seq, "recordKind": "transcript",
            "session": {"sessionId": id, "lastSeq": last_seq}}})
    }

    #[test]
    fn a_watch_reply_and_changes_become_versions_under_its_epoch() {
        let reply = json!({"jsonrpc":"2.0","id":2,"result":{"listEpoch":"E","listSeq":7,"sessions":[
            {"sessionId":"new","lastSeq":40},{"sessionId":"old","lastSeq":3}]}});
        let mut channel =
            Channel::new(Focus { on_screen: vec![Surface::Chat("new".into())], pinned: vec![] });
        // A change before the reply has no epoch yet: nothing is said.
        channel.take(seen(&changed("new", 6, 39)));
        assert!(channel.heartbeat(0).is_empty());
        channel.take(seen(&reply));
        let beat = channel.heartbeat(1);
        let keys: Vec<String> = beat.iter().map(|u| u.surface.key()).collect();
        assert_eq!(keys, ["c:new", "l", "c:old"]);
        channel.take(seen(&changed("new", 8, 41)));
        let pushed = channel.due(1_000);
        assert_eq!(pushed.len(), 1);
        assert_eq!((pushed[0].surface.key(), pushed[0].version.seq()), ("c:new".to_owned(), 41));
        // The list is off screen: it waits for the heartbeat.
        let beat = channel.heartbeat(2_000);
        assert_eq!(beat.iter().map(|u| u.surface.key()).collect::<Vec<_>>(), ["l"]);
    }

    #[test]
    fn a_purged_chat_is_not_said_again() {
        let mut channel = Channel::new(Focus::default());
        channel.take(seen(&json!({"id":2,"result":{"listEpoch":"E","listSeq":1,"sessions":[{"sessionId":"s","lastSeq":1}]}})));
        channel.take(seen(&json!({"method":"_acpmux/session_changed","params":{"kind":"purged","listSeq":2,"session":{"sessionId":"s"}}})));
        let keys: Vec<String> = channel.heartbeat(0).iter().map(|u| u.surface.key()).collect();
        assert_eq!(keys, ["l"]);
    }

    /// Leo, 2026-11-30: "there may well be hundreds of chats. we need to cap a few dozen based off
    /// recency". The bytes and the chats held after a link are the same with 500 chats as with 40.
    #[test]
    fn five_hundred_chats_cost_what_forty_do() {
        fn run(chats: usize) -> (usize, usize, usize) {
            let rows: Vec<Value> =
                (0..chats).map(|n| json!({"sessionId": format!("s{n:03}"), "lastSeq": n + 1})).collect();
            let mut channel = Channel::new(Focus { on_screen: vec![Surface::List], pinned: vec![] });
            channel.take(seen(&json!({"id":2,"result":{"listEpoch":"E","listSeq":1,"sessions":rows}})));
            for n in 0..chats {
                channel.take(seen(&changed(&format!("s{n:03}"), 100_000 + n as u64, 1_000 + n as u64)));
            }
            let beat = channel.heartbeat(0);
            (channel.chat_count(), beat.len(), surface_freshness::encode(&beat).len())
        }
        let (held_40, updates_40, bytes_40) = run(40);
        let (held_500, updates_500, bytes_500) = run(500);
        assert_eq!(held_40, BACKGROUND_CHATS);
        assert_eq!((held_500, updates_500, bytes_500), (held_40, updates_40, bytes_40));
    }
}
