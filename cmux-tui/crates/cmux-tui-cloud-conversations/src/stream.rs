//! One upstream `cmux.wire/1` stream as a pure state machine
//! (home-cloud-proxy.md sections 5 and 7): frames in, frames to send and
//! daemon events out. The position is the shared `cmux.wire/1` mirror
//! (cmux-cloud-wire `StreamMirror`, the engine the phone apps use): a
//! reconnect resumes with `after_seq`, a duplicate is dropped, a gap is
//! buffered and answered with `snapshot.request`, and the buffered events
//! replay after the snapshot, so events reach clients in seq order exactly once.
//! A snapshot that does not decode is asked for again after a backoff; after
//! the last attempt the connection drops and the next one resumes.

use cmux_cloud_wire::{
    Applied, ClientOut, PositionOnly, SnapshotBackoff, SnapshotRetry, StreamMirror,
};
use serde_json::{Value, json};

use super::contract::{
    AppKvRow, AppKvWrite, Target, appkv_snapshot_head, appkv_snapshot_rows, appkv_writes,
    conversation_change, inbox_entries, mux_pending, mux_wakes, snapshot_parts,
};
use cmux_json::JsonSet as _;

/// A daemon event of `cloud-conversations-v1`.
///
/// `account` is the cloud user id (JWT `sub`) of the lease the daemon used
/// for the upstream socket that produced the event, `None` when that lease
/// had no readable `sub` (or no lease was involved). Clients drop stream
/// events whose account is not the one signed in now.
#[derive(Debug, Clone, PartialEq)]
pub enum CloudEvent {
    ConversationChanged {
        conversation: String,
        rev: u64,
        seq: u64,
        transaction: String,
        change: Value,
        account: Option<String>,
    },
    ConversationResynced {
        conversation: String,
        rev: u64,
        seq: u64,
        summary: Value,
        messages: Vec<Value>,
        account: Option<String>,
    },
    InboxChanged {
        seq: u64,
        transaction: String,
        entries: Vec<Value>,
        account: Option<String>,
    },
    InboxReset {
        seq: u64,
        account: Option<String>,
    },
    /// The `appkv:<user>` stream's snapshot: every row (`None` when the
    /// owner sent none). Only the daemon's synced app storage hears it.
    AppKvReset {
        seq: u64,
        rows: Option<Vec<AppKvRow>>,
        /// The head revision the snapshot was taken at.
        revision: u64,
        /// Every row is here; `false`: the owner sent only its newest rows
        /// and `appkv.list` pages the rest.
        complete: bool,
        account: Option<String>,
    },
    /// One committed change of the `appkv:<user>` stream.
    AppKvChanged {
        seq: u64,
        writes: Vec<AppKvWrite>,
        account: Option<String>,
    },
    /// New wakes in the leased chief's MuxDO queue: ids only.
    MuxWake {
        seq: u64,
        wakes: Vec<Value>,
        account: Option<String>,
    },
    /// The queue's pending wakes after a (re)subscribe: a wake missed while
    /// the socket was down is here.
    MuxResynced {
        seq: u64,
        pending: Vec<Value>,
        account: Option<String>,
    },
    SubscriptionState {
        target: Target,
        state: &'static str,
        reason: Option<&'static str>,
        account: Option<String>,
    },
    SessionNeeded {
        reason: &'static str,
        expires_at: Option<u64>,
    },
    /// The host replica publisher needs a new install token lease
    /// (`cloud-host-replica-needed`, host_replica.rs): `expiring` before the
    /// lease ends, `unauthenticated` when the cloud refused it. Only the
    /// verified app connection hears it.
    HostReplicaNeeded {
        reason: &'static str,
        expires_at: Option<u64>,
    },
    /// A Chief's run in a subscribed conversation changed (the owner's
    /// `conversation-run-changed` frame: the run and the steps that changed;
    /// ephemeral, never stored by the owner's stream).
    RunChanged {
        conversation: String,
        run: Value,
        steps: Vec<Value>,
        account: Option<String>,
    },
    /// A Cloud Chief's live frame in a subscribed conversation
    /// (`chief-live-v1`: `step.delta`, `run.activity`, or the `run.live`
    /// snapshot the owner sends on join, on reconnect and on request), with
    /// its `type`; ephemeral, never stored by the owner or the daemon.
    Live {
        conversation: String,
        frame: Value,
        account: Option<String>,
    },
    /// Someone in a subscribed conversation started or stopped typing (the
    /// owner's `conversation-typing` broadcast: a Cloud Chief's reply, or
    /// another person); ephemeral, never stored or replayed.
    Typing {
        conversation: String,
        participant: String,
        on: bool,
        account: Option<String>,
    },
    /// Who views a subscribed conversation now (the owner's
    /// `conversation-presence`: always the whole set, on every change and
    /// once after each subscribe); ephemeral, never stored or replayed.
    Presence {
        conversation: String,
        /// `(participant, viewing)`, as the owner sent them.
        participants: Vec<(String, bool)>,
        account: Option<String>,
    },
}

impl CloudEvent {
    /// Tags a stream event with the account of the socket's lease.
    pub(crate) fn with_account(mut self, socket_account: Option<&str>) -> Self {
        match &mut self {
            Self::ConversationChanged { account, .. }
            | Self::ConversationResynced { account, .. }
            | Self::InboxChanged { account, .. }
            | Self::InboxReset { account, .. }
            | Self::AppKvReset { account, .. }
            | Self::AppKvChanged { account, .. }
            | Self::MuxWake { account, .. }
            | Self::MuxResynced { account, .. }
            | Self::SubscriptionState { account, .. }
            | Self::RunChanged { account, .. }
            | Self::Live { account, .. }
            | Self::Typing { account, .. }
            | Self::Presence { account, .. } => {
                *account = socket_account.map(str::to_string);
            }
            Self::SessionNeeded { .. } | Self::HostReplicaNeeded { .. } => {}
        }
        self
    }

    /// The account of the lease whose socket produced a stream event.
    pub fn account(&self) -> Option<&str> {
        match self {
            Self::ConversationChanged { account, .. }
            | Self::ConversationResynced { account, .. }
            | Self::InboxChanged { account, .. }
            | Self::InboxReset { account, .. }
            | Self::AppKvReset { account, .. }
            | Self::AppKvChanged { account, .. }
            | Self::MuxWake { account, .. }
            | Self::MuxResynced { account, .. }
            | Self::SubscriptionState { account, .. }
            | Self::RunChanged { account, .. }
            | Self::Live { account, .. }
            | Self::Typing { account, .. }
            | Self::Presence { account, .. } => account.as_deref(),
            Self::SessionNeeded { .. } | Self::HostReplicaNeeded { .. } => None,
        }
    }

    /// The `event` name of [`Self::wire_json`], read without building it.
    pub const fn wire_name(&self) -> &'static str {
        match self {
            Self::ConversationChanged { .. } => "cloud-conversation-changed",
            Self::ConversationResynced { .. } => "cloud-conversation-resynced",
            Self::InboxChanged { .. } => "cloud-inbox-changed",
            Self::InboxReset { .. } => "cloud-inbox-reset",
            Self::AppKvReset { .. } => "cloud-appkv-reset",
            Self::AppKvChanged { .. } => "cloud-appkv-changed",
            Self::MuxWake { .. } => "cloud-mux-wake",
            Self::MuxResynced { .. } => "cloud-mux-resynced",
            Self::SubscriptionState { .. } => "cloud-subscription-state",
            Self::SessionNeeded { .. } => "cloud-session-needed",
            Self::HostReplicaNeeded { .. } => "cloud-host-replica-needed",
            Self::RunChanged { .. } => "cloud-conversation-run-changed",
            Self::Live { .. } => "cloud-conversation-live",
            Self::Typing { .. } => "cloud-conversation-typing",
            Self::Presence { .. } => "cloud-conversation-presence",
        }
    }

    /// The event line sent to subscribed trusted local clients.
    pub fn wire_json(&self) -> Value {
        let mut value = match self {
            Self::ConversationChanged { conversation, rev, seq, transaction, change, .. } => {
                json!({
                    "event": "cloud-conversation-changed",
                    "conversation": conversation,
                    "rev": rev,
                    "seq": seq,
                    "transaction": transaction,
                    "change": change,
                })
            }
            Self::ConversationResynced { conversation, rev, seq, summary, messages, .. } => json!({
                "event": "cloud-conversation-resynced",
                "conversation": conversation,
                "rev": rev,
                "seq": seq,
                "summary": summary,
                "messages": messages,
            }),
            Self::InboxChanged { seq, transaction, entries, .. } => json!({
                "event": "cloud-inbox-changed",
                "seq": seq,
                "transaction": transaction,
                "entries": entries,
            }),
            Self::InboxReset { seq, .. } => json!({"event": "cloud-inbox-reset", "seq": seq}),
            // The daemon's own (apps/synced.rs): the mux hands these only to
            // the apps supervisor, so no client event exists for them.
            Self::AppKvReset { .. } | Self::AppKvChanged { .. } => return Value::Null,
            Self::MuxWake { seq, wakes, .. } => {
                json!({"event": "cloud-mux-wake", "seq": seq, "wakes": wakes})
            }
            Self::MuxResynced { seq, pending, .. } => {
                json!({"event": "cloud-mux-resynced", "seq": seq, "pending": pending})
            }
            Self::SubscriptionState { target, state, reason, .. } => {
                let mut value = json!({
                    "event": "cloud-subscription-state",
                    "scope": target.scope(),
                    "state": state,
                });
                if let Target::Conversation(id) = target {
                    value.set("conversation", json!(id));
                }
                if let Some(reason) = reason {
                    value.set("reason", json!(reason));
                }
                value
            }
            Self::SessionNeeded { reason, expires_at } => {
                let mut value = json!({"event": "cloud-session-needed", "reason": reason});
                if let Some(expires_at) = expires_at {
                    value.set("expires_at", json!(expires_at));
                }
                value
            }
            Self::HostReplicaNeeded { reason, expires_at } => {
                let mut value = json!({"event": "cloud-host-replica-needed", "reason": reason});
                if let Some(expires_at) = expires_at {
                    value.set("expires_at", json!(expires_at));
                }
                value
            }
            Self::RunChanged { conversation, run, steps, .. } => json!({
                "event": "cloud-conversation-run-changed",
                "conversation": conversation,
                "run": run,
                "steps": steps,
            }),
            Self::Live { conversation, frame, .. } => json!({
                "event": "cloud-conversation-live",
                "conversation": conversation,
                "frame": frame,
            }),
            Self::Typing { conversation, participant, on, .. } => json!({
                "event": "cloud-conversation-typing",
                "conversation": conversation,
                "participant": participant,
                "on": on,
            }),
            Self::Presence { conversation, participants, .. } => json!({
                "event": "cloud-conversation-presence",
                "conversation": conversation,
                "participants": participants
                    .iter()
                    .map(|(participant, viewing)| {
                        json!({"participant": participant, "viewing": viewing})
                    })
                    .collect::<Vec<_>>(),
            }),
        };
        if let Some(account) = self.account() {
            value.set("account", json!(account));
        }
        value
    }
}

/// What the connection driver does after a frame.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum StreamAction {
    Send(String),
    Emit(CloudEvent),
    /// The stream is subscribed.
    Live,
    /// Every attempt to get a readable snapshot failed: drop the connection
    /// and reconnect after the backoff.
    Drop,
    /// The owner refused the stream; stop without reconnecting.
    Forbidden,
}

#[derive(Debug)]
pub(crate) struct StreamState {
    target: Target,
    /// The stream position and the head, without rows (the daemon's clients
    /// hold the rows): the shared `cmux.wire/1` mirror decides which events
    /// apply, buffers a gap's events until the snapshot that closes it, and
    /// says where a new connection resumes.
    mirror: StreamMirror<PositionOnly>,
    /// The principal of the last `welcome` (also the inbox owner). A
    /// different principal (another account signed in) resets the mirror, so
    /// the stream starts again from a snapshot instead of resuming another
    /// user's position.
    user: Option<String>,
    /// This connection's `welcome` came and the subscribe went out.
    subscribed: bool,
    /// A snapshot or an event reached clients since the last
    /// [`StreamState::take_progress`].
    progressed: bool,
    /// The participants this socket heard typing `on` and not yet `off`: the
    /// owner sends their `off` only on a socket, so a socket that ends turns
    /// them off for the clients ([`StreamState::typing_ended`]).
    typing: std::collections::BTreeSet<String>,
    /// The last presence this socket emitted was not empty: a socket that
    /// ends empties it for the clients ([`StreamState::presence_ended`]).
    presence_shown: bool,
    /// Events of an op this build's catalog does not have, skipped (RFD 0246
    /// rule 3: readers skip and count what they do not know; a snapshot
    /// reload is for a sequence gap, never for novelty).
    skipped_events: u64,
    /// The op names skipped so far, each kept once (at most
    /// [`MAX_SKIPPED_KINDS`]): what a newer owner sends that this build does not read.
    skipped_kinds: std::collections::BTreeSet<String>,
}

/// At most this many unknown op names are remembered per stream.
const MAX_SKIPPED_KINDS: usize = 32;

/// At most this many participants are kept typing per socket (an owner that
/// sends more is not a real conversation's).
const MAX_TYPING: usize = 256;

/// A `conversation-presence` with more participants, or a participant id
/// longer than this, is not a real conversation's and is dropped.
const MAX_PRESENCE: usize = 256;
const MAX_PARTICIPANT_ID: usize = 256;

impl StreamState {
    pub(crate) fn new(target: Target, backoff: SnapshotBackoff) -> Self {
        // The daemon sends ops over HTTP, never on this socket, so the
        // mirror issues no keys; the prefix only names it.
        let mirror = StreamMirror::with_reducer(PositionOnly, "daemon-proxy", Value::Null)
            .without_rows()
            .with_snapshot_backoff(backoff);
        Self {
            target,
            mirror,
            user: None,
            subscribed: false,
            progressed: false,
            typing: std::collections::BTreeSet::new(),
            presence_shown: false,
            skipped_events: 0,
            skipped_kinds: std::collections::BTreeSet::new(),
        }
    }

    /// Events of an op this build does not know, skipped instead of resynced.
    #[cfg(test)]
    pub(crate) fn skipped_events(&self) -> u64 {
        self.skipped_events
    }

    /// The op names [`StreamState::skipped_events`] counted, each once.
    #[cfg(test)]
    pub(crate) fn skipped_kinds(&self) -> &std::collections::BTreeSet<String> {
        &self.skipped_kinds
    }

    /// Snapshots asked for because an applied frame could not be used (not
    /// counting the first subscribe's or a gap's).
    #[cfg(test)]
    pub(crate) fn desyncs(&self) -> u64 {
        self.mirror.desyncs()
    }

    /// True once after a snapshot or an event reached clients: the stream
    /// works (a welcome alone does not count).
    pub(crate) fn take_progress(&mut self) -> bool {
        std::mem::take(&mut self.progressed)
    }

    /// No snapshot failed since the last one that decoded.
    pub(crate) fn is_healthy(&self) -> bool {
        self.mirror.snapshot_failures() == 0
    }

    /// When the next snapshot request is due (Unix ms), after a snapshot
    /// that did not decode.
    pub(crate) fn snapshot_retry_at(&self) -> Option<i64> {
        self.mirror.snapshot_retry_at()
    }

    /// The snapshot request whose time came.
    pub(crate) fn snapshot_retry_due(&mut self, now: i64) -> Vec<StreamAction> {
        let out = self.mirror.snapshot_retry_due(now);
        self.send(out)
    }

    fn snapshot_unusable(&mut self, now: i64) -> Option<StreamAction> {
        match self.mirror.snapshot_unusable(now) {
            SnapshotRetry::At(_) => None,
            SnapshotRetry::Exhausted => Some(StreamAction::Drop),
        }
    }

    /// A new connection starts; the next `welcome` subscribes again.
    pub(crate) fn on_connect(&mut self) {
        self.mirror.disconnect();
        self.subscribed = false;
    }

    /// The stream sent its subscribe on this connection.
    pub(crate) fn is_live(&self) -> bool {
        self.subscribed
    }

    /// Asks the owner for a snapshot now (a subscriber that needs every row
    /// again: synced storage after an app starts syncing). The position is
    /// forgotten, so a reconnect before it comes subscribes fresh too.
    pub(crate) fn request_snapshot(&mut self) -> Vec<StreamAction> {
        self.mirror.forget_position();
        let out = self.mirror.resync();
        self.send(out)
    }

    fn stream_name(&self) -> Option<String> {
        match &self.target {
            Target::Conversation(id) => Some(format!("conv:{id}")),
            Target::Mux(agent) => Some(format!("mux:{agent}")),
            Target::Inbox => self.user.as_ref().map(|user| format!("inbox:{user}")),
            Target::AppKv => self.user.as_ref().map(|user| format!("appkv:{user}")),
        }
    }

    fn frame(&self, kind: &str) -> Value {
        let mut frame = json!({"t": kind});
        if let (Target::Inbox | Target::AppKv, Some(stream)) = (&self.target, self.stream_name()) {
            frame.set("stream", json!(stream));
        }
        frame
    }

    /// The mirror's frames as this socket sends them (the inbox names its
    /// stream on every frame).
    fn send(&self, out: Vec<ClientOut>) -> Vec<StreamAction> {
        out.into_iter()
            .map(|out| {
                let mut frame = out.to_value();
                if let (Target::Inbox | Target::AppKv, Some(stream)) =
                    (&self.target, self.stream_name())
                {
                    frame.set("stream", json!(stream));
                }
                StreamAction::Send(frame.to_string())
            })
            .collect()
    }

    fn subscribe(&mut self) -> Vec<StreamAction> {
        self.subscribed = true;
        // The log is always empty (ops go over HTTP), so no intent can expire
        // and the clock does not matter.
        let resume = self.mirror.resume(0);
        let mut frame = self.frame("subscribe");
        if let Some(after) = resume.after_seq {
            frame.set("after_seq", json!(after));
        }
        if !resume.pending.is_empty() {
            frame.set("pending", json!(resume.pending));
        }
        let mut actions = vec![StreamAction::Send(frame.to_string())];
        actions.extend(self.send(resume.send));
        actions.push(StreamAction::Live);
        actions
    }

    /// Handles one text frame from the owner; `now` is Unix ms.
    pub(crate) fn on_text(&mut self, text: &str, now: i64) -> Vec<StreamAction> {
        let Ok(frame) = serde_json::from_str::<Value>(text) else { return Vec::new() };
        // The live frames name their kind with `type` (the brain contract),
        // every other owner frame with `t`.
        let kind = frame.get("t").or_else(|| frame.get("type")).and_then(Value::as_str);
        if let Some(kind @ ("step.delta" | "run.activity" | "run.live")) = kind {
            return self.on_live(kind, frame.clone());
        }
        match frame.get("t").and_then(Value::as_str) {
            Some("welcome") => {
                let user = frame
                    .pointer("/principal/user")
                    .and_then(Value::as_str)
                    .filter(|user| !user.is_empty());
                match user {
                    Some(user) => {
                        if self.user.as_deref() != Some(user) {
                            self.mirror.reset(Value::Null);
                            self.user = Some(user.to_string());
                        }
                    }
                    // The inbox stream is named after the principal.
                    None if matches!(self.target, Target::Inbox | Target::AppKv) => {
                        return vec![StreamAction::Forbidden];
                    }
                    // Unknown principal: never resume a position it may not own.
                    None => {
                        self.mirror.reset(Value::Null);
                        self.user = None;
                    }
                }
                self.subscribe()
            }
            Some("snapshot" | "event") => self.on_stream_frame(frame, now),
            // A Chief run change for this conversation's members (no seq: it
            // is never replayed, a page reads the run again after a gap).
            Some("conversation-run-changed") => match &self.target {
                Target::Conversation(conversation)
                    if frame.get("conversation").and_then(Value::as_str)
                        == Some(conversation.as_str())
                        && frame.get("run").is_some_and(Value::is_object) =>
                {
                    vec![StreamAction::Emit(CloudEvent::RunChanged {
                        conversation: conversation.clone(),
                        run: frame.get("run").cloned().unwrap_or(Value::Null),
                        steps: frame
                            .get("steps")
                            .and_then(Value::as_array)
                            .cloned()
                            .unwrap_or_default(),
                        account: None,
                    })]
                }
                _ => Vec::new(),
            },
            // Someone types in this conversation (no seq: never replayed; the
            // owner turns a closed socket's typing off).
            Some("conversation-typing") => self.on_typing(&frame),
            // Who views this conversation (no seq: the owner sends the whole
            // set again after each subscribe).
            Some("conversation-presence") => self.on_presence(&frame),
            Some("error") => {
                let code = frame.get("code").and_then(Value::as_str).unwrap_or_default();
                if code == "auth.forbidden" { vec![StreamAction::Forbidden] } else { Vec::new() }
            }
            // result, reject and request-settled answer ops; the daemon sends
            // ops over HTTP, never on this socket.
            _ => Vec::new(),
        }
    }

    /// A live frame of this conversation goes to its subscribers unchanged,
    /// with both `type` and `t` (passed through, never kept: a page that
    /// missed one asks for the `run.live` snapshot again).
    fn on_live(&self, kind: &str, mut frame: Value) -> Vec<StreamAction> {
        let Target::Conversation(conversation) = &self.target else { return Vec::new() };
        if frame.get("conversation").and_then(Value::as_str) != Some(conversation.as_str()) {
            return Vec::new();
        }
        let Some(object) = frame.as_object_mut() else { return Vec::new() };
        // Both keys, as the owner sends them (`t` = `type`).
        object.insert("type".into(), json!(kind));
        object.insert("t".into(), json!(kind));
        vec![StreamAction::Emit(CloudEvent::Live {
            conversation: conversation.clone(),
            frame,
            account: None,
        })]
    }

    /// The owner's `conversation-typing {conversation, participant, on}` of
    /// this conversation; any other shape is dropped.
    fn on_typing(&mut self, frame: &Value) -> Vec<StreamAction> {
        let Target::Conversation(conversation) = &self.target else { return Vec::new() };
        if frame.get("conversation").and_then(Value::as_str) != Some(conversation.as_str()) {
            return Vec::new();
        }
        let participant =
            frame.get("participant").and_then(Value::as_str).filter(|id| !id.is_empty());
        let (Some(participant), Some(on)) = (participant, frame.get("on").and_then(Value::as_bool))
        else {
            return Vec::new();
        };
        if on {
            if self.typing.len() >= MAX_TYPING && !self.typing.contains(participant) {
                return Vec::new();
            }
            self.typing.insert(participant.to_string());
        } else {
            self.typing.remove(participant);
        }
        vec![StreamAction::Emit(CloudEvent::Typing {
            conversation: conversation.clone(),
            participant: participant.to_string(),
            on,
            account: None,
        })]
    }

    /// The socket ended: everyone it heard typing stops, because no `off`
    /// for them can come on it any more (the next socket hears only new
    /// typing).
    pub(crate) fn typing_ended(&mut self) -> Vec<CloudEvent> {
        let Target::Conversation(conversation) = &self.target else { return Vec::new() };
        std::mem::take(&mut self.typing)
            .into_iter()
            .map(|participant| CloudEvent::Typing {
                conversation: conversation.clone(),
                participant,
                on: false,
                account: None,
            })
            .collect()
    }

    /// The owner's `conversation-presence {conversation, participants:
    /// [{participant, viewing}]}` of this conversation; another
    /// conversation's, or a malformed or oversized one, is dropped.
    fn on_presence(&mut self, frame: &Value) -> Vec<StreamAction> {
        let Target::Conversation(conversation) = &self.target else { return Vec::new() };
        if frame.get("conversation").and_then(Value::as_str) != Some(conversation.as_str()) {
            return Vec::new();
        }
        let Some(entries) = frame.get("participants").and_then(Value::as_array) else {
            return Vec::new();
        };
        if entries.len() > MAX_PRESENCE {
            return Vec::new();
        }
        let participants: Option<Vec<(String, bool)>> = entries
            .iter()
            .map(|entry| {
                let id = entry
                    .get("participant")
                    .and_then(Value::as_str)
                    .filter(|id| !id.is_empty() && id.len() <= MAX_PARTICIPANT_ID)?;
                Some((id.to_string(), entry.get("viewing").and_then(Value::as_bool)?))
            })
            .collect();
        let Some(participants) = participants else { return Vec::new() };
        self.presence_shown = !participants.is_empty();
        vec![StreamAction::Emit(CloudEvent::Presence {
            conversation: conversation.clone(),
            participants,
            account: None,
        })]
    }

    /// The socket ended: the presence it showed empties, because the owner
    /// sends the set again only to the next socket after its subscribe.
    pub(crate) fn presence_ended(&mut self) -> Option<CloudEvent> {
        let Target::Conversation(conversation) = &self.target else { return None };
        std::mem::take(&mut self.presence_shown).then(|| CloudEvent::Presence {
            conversation: conversation.clone(),
            participants: Vec::new(),
            account: None,
        })
    }

    fn mine(&self, frame: &Value) -> bool {
        match (frame.get("stream").and_then(Value::as_str), self.stream_name()) {
            (Some(stream), Some(expected)) => stream == expected,
            _ => false,
        }
    }

    /// An event or a snapshot of this stream goes through the mirror; what
    /// it applies, in order, becomes daemon events.
    fn on_stream_frame(&mut self, frame: Value, now: i64) -> Vec<StreamAction> {
        // Before the welcome, nothing is subscribed on this connection.
        if !self.subscribed || !self.mine(&frame) {
            return Vec::new();
        }
        // An event that does not decode asks for a snapshot (which replaces
        // whatever it carried); a snapshot that does not decode is asked for
        // again after the backoff, and events wait for it.
        let received = self.mirror.receive_value(frame, now);
        let mut actions = self.send(received.send);
        if received.snapshot_retry == Some(SnapshotRetry::Exhausted) {
            actions.push(StreamAction::Drop);
        }
        for applied in received.applied {
            match self.translate(applied) {
                Translated::Emit(event) => {
                    self.progressed = true;
                    actions.push(StreamAction::Emit(event));
                }
                Translated::Nothing => self.progressed = true,
                // A newer owner's op: its position applied, nothing else
                // changes for this build's clients, so no snapshot.
                Translated::Skipped(op) => {
                    self.progressed = true;
                    self.skipped_events += 1;
                    if self.skipped_kinds.len() < MAX_SKIPPED_KINDS {
                        self.skipped_kinds.insert(op);
                    }
                }
                // The events after it are covered by the snapshot asked for;
                // a resume before it comes must not skip them.
                Translated::Resync => {
                    self.mirror.forget_position();
                    let out = self.mirror.resync();
                    actions.extend(self.send(out));
                    break;
                }
                // A snapshot clients cannot use: its position is forgotten
                // and the events after it wait for the one asked for after
                // the backoff, which covers them.
                Translated::SnapshotUnusable => {
                    actions.extend(self.snapshot_unusable(now));
                    break;
                }
            }
        }
        actions
    }

    fn translate(&self, applied: Applied) -> Translated {
        match applied {
            Applied::Snapshot(snapshot) => {
                let seq = snapshot.seq;
                let Ok(frame) = serde_json::to_value(&*snapshot) else {
                    return Translated::SnapshotUnusable;
                };
                match &self.target {
                    Target::Inbox => {
                        Translated::Emit(CloudEvent::InboxReset { seq, account: None })
                    }
                    Target::AppKv => {
                        let rows = appkv_snapshot_rows(&frame);
                        let held = rows.as_ref().map_or(0, Vec::len);
                        let (revision, complete) = appkv_snapshot_head(&frame, held);
                        Translated::Emit(CloudEvent::AppKvReset {
                            seq,
                            complete: complete && rows.is_some(),
                            rows,
                            revision,
                            account: None,
                        })
                    }
                    Target::Mux(_) => Translated::Emit(CloudEvent::MuxResynced {
                        seq,
                        pending: mux_pending(&frame),
                        account: None,
                    }),
                    // A snapshot without a conversation head has nothing to
                    // show: it is asked for again.
                    Target::Conversation(conversation) => match snapshot_parts(&frame) {
                        Ok((summary, messages, rev, seq)) => {
                            Translated::Emit(CloudEvent::ConversationResynced {
                                conversation: conversation.clone(),
                                rev,
                                seq,
                                summary,
                                messages,
                                account: None,
                            })
                        }
                        Err(_) => Translated::SnapshotUnusable,
                    },
                }
            }
            Applied::Event(event) => {
                let (seq, transaction) = (event.seq, event.tx.clone());
                let op = event.op.clone();
                let Ok(frame) = serde_json::to_value(&*event) else { return Translated::Resync };
                let translated = match &self.target {
                    Target::Conversation(conversation) => match conversation_change(&frame) {
                        Some((rev, change)) => Translated::Emit(CloudEvent::ConversationChanged {
                            conversation: conversation.clone(),
                            rev,
                            seq,
                            transaction,
                            change,
                            account: None,
                        }),
                        None => Translated::Resync,
                    },
                    Target::Mux(_) => {
                        let wakes = mux_wakes(&frame);
                        // An ack or a configure changes no wake the brain must see.
                        if wakes.is_empty() {
                            Translated::Nothing
                        } else {
                            Translated::Emit(CloudEvent::MuxWake { seq, wakes, account: None })
                        }
                    }
                    Target::Inbox => match inbox_entries(&frame) {
                        Some(entries) => Translated::Emit(CloudEvent::InboxChanged {
                            seq,
                            transaction,
                            entries,
                            account: None,
                        }),
                        None => Translated::Resync,
                    },
                    Target::AppKv => match appkv_writes(&frame) {
                        Some(writes) => Translated::Emit(CloudEvent::AppKvChanged {
                            seq,
                            writes,
                            account: None,
                        }),
                        None => Translated::Resync,
                    },
                };
                // An op the catalog has that does not map is a real desync;
                // one it does not have is a newer owner's: skip it.
                match translated {
                    Translated::Resync if !known_op(&op) => Translated::Skipped(op),
                    translated => translated,
                }
            }
        }
    }
}

/// The op is in this build's cloud op catalog. Every `conversation.import*`
/// op counts as known, a newer one too: an import rewrites the history, so
/// it always resyncs.
fn known_op(op: &str) -> bool {
    op.starts_with("conversation.import") || cmux_cloud_wire::op_names::ALL.contains(&op)
}

enum Translated {
    Emit(CloudEvent),
    Nothing,
    /// An event of an op this build does not know: skipped and counted.
    Skipped(String),
    /// The frame applied but has no daemon event: resync from a snapshot.
    Resync,
    /// The snapshot applied but has no daemon event: ask again after the backoff.
    SnapshotUnusable,
}

#[cfg(test)]
#[path = "stream_tests.rs"]
mod tests;
