//! `DaemonHomeSource`'s decisions (and the coalesced read `HomeInboxSource` and
//! `HomeSidebarLaunchCache` share): what a new subscriber is replayed, when a read starts or runs
//! once more, which intents the local owner takes, when a send moves the sender's own read cursor,
//! the inbox's revision and a message's link.

use crate::ops::{OpError, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

// MARK: replay

/// The kind of a published Home event, as the replay keeps it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EventKind {
    Connection,
    Inbox,
    #[serde(other)]
    Other,
}

/// What the replay becomes after one published event: the indices of the kept events, in order,
/// then the event itself when `append`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Replay {
    pub keep: Vec<usize>,
    pub append: bool,
}

/// `DaemonHomeSource.publish(_:)`: a connection change starts the replay over; an inbox replaces
/// the older inbox (the replay keeps the connection and the newest inbox only); any other event is
/// not replayed.
pub fn replay_keep(kept: &[EventKind], event: EventKind) -> Replay {
    match event {
        EventKind::Connection => Replay { keep: Vec::new(), append: true },
        EventKind::Inbox => Replay {
            keep: kept
                .iter()
                .enumerate()
                .filter(|(_, kind)| **kind != EventKind::Inbox)
                .map(|(index, _)| index)
                .collect(),
            append: true,
        },
        EventKind::Other => Replay { keep: (0..kept.len()).collect(), append: false },
    }
}

/// `DaemonHomeSource.events()`: a subscriber before any event is told the owner is connecting.
pub fn replay_first(kept: usize) -> bool {
    kept == 0
}

// MARK: coalesced reads

/// One read at a time; a request during a read runs one more read after it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ReadQueue {
    pub running: bool,
    pub again: bool,
}

/// An input to the read queue.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ReadEvent {
    /// A read is asked for.
    Request,
    /// The read answered; `stale`: its reply is for an older connection (dropped, read again).
    Finished {
        #[serde(default)]
        stale: bool,
    },
    /// The reads end (no connection, the cache wrote its newest snapshot).
    Stopped,
}

/// The queue after one input, and what Swift does: `start` a read now, or run one more (`again`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReadStep {
    pub state: ReadQueue,
    pub start: bool,
    pub again: bool,
}

/// `DaemonHomeSource.rereadInbox`, `HomeInboxSource.refresh` and `HomeSidebarLaunchCache.save`.
pub fn read_step(state: ReadQueue, event: ReadEvent) -> ReadStep {
    match event {
        ReadEvent::Request if state.running => {
            ReadStep { state: ReadQueue { running: true, again: true }, start: false, again: false }
        }
        ReadEvent::Request => {
            ReadStep { state: ReadQueue { running: true, again: false }, start: true, again: false }
        }
        ReadEvent::Finished { stale } if stale || state.again => {
            ReadStep { state: ReadQueue { running: true, again: false }, start: false, again: true }
        }
        ReadEvent::Finished { .. } | ReadEvent::Stopped => {
            ReadStep { state: ReadQueue::default(), start: false, again: false }
        }
    }
}

// MARK: submit

/// The refusal of an intent the local owner has no op for.
pub const UNSUPPORTED: &str = "unsupported_on_local_owner";

/// Where `DaemonHomeSource.submit` sends an intent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "route", rename_all = "camelCase")]
pub enum SubmitRoute {
    /// The owner's typing frame: typing is never stored.
    Typing,
    /// A local channel (`conversation-create`).
    Channel,
    /// The owner op `mapping.op` names (or refuses).
    Op,
    /// Refused: a local channel cannot invite.
    Refuse { reason: String },
}

/// `DaemonHomeSource.submit`: `kind` is the intent's case name, `invites` how many invites a
/// `createGroup` carries.
pub fn submit_route(kind: &str, invites: usize) -> SubmitRoute {
    match kind {
        "setTyping" => SubmitRoute::Typing,
        // The router sends a group with invites to the cloud; a local channel cannot invite.
        "createGroup" if invites > 0 => SubmitRoute::Refuse { reason: UNSUPPORTED.to_owned() },
        "createGroup" => SubmitRoute::Channel,
        _ => SubmitRoute::Op,
    }
}

/// A daemon from before `conversation-threads-v1` does not move the sender's cursor: a new send's
/// seq moves it here, so my own sends never count as unread.
pub fn read_through(send: bool, seq: Option<u64>, replayed: bool, threads: bool) -> Option<u64> {
    if send && !replayed && !threads { seq } else { None }
}

/// The inbox's revision: the newest of its conversations', 0 for none.
pub fn inbox_rev(revs: &[u64]) -> u64 {
    revs.iter().copied().max().unwrap_or(0)
}

/// `conversation-link-resolve`'s URL of a message.
pub fn link_url(conversation: &str, message: &str) -> String {
    format!("cmux://conversation/{conversation}/message/{message}")
}

// MARK: ops

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReplayKeepRequest {
    #[serde(default)]
    kept: Vec<EventKind>,
    event: EventKind,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct ReplayFirstRequest {
    kept: usize,
}

#[derive(Deserialize)]
struct ReadQueueRequest {
    #[serde(default)]
    state: ReadQueue,
    event: ReadEvent,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct SubmitRequest {
    kind: String,
    invites: usize,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct ReadThroughRequest {
    send: bool,
    seq: Option<u64>,
    replayed: bool,
    threads: bool,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct RevRequest {
    revs: Vec<u64>,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct LinkRequest {
    conversation: String,
    message: String,
}

pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "replayKeep" => {
            let req: ReplayKeepRequest = parse(request)?;
            reply(&replay_keep(&req.kept, req.event))
        }
        "replayFirst" => {
            let req: ReplayFirstRequest = parse(request)?;
            reply(&json!({ "connecting": replay_first(req.kept) }))
        }
        "readQueue" => {
            let req: ReadQueueRequest = parse(request)?;
            reply(&read_step(req.state, req.event))
        }
        "submitRoute" => {
            let req: SubmitRequest = parse(request)?;
            reply(&submit_route(&req.kind, req.invites))
        }
        "readThrough" => {
            let req: ReadThroughRequest = parse(request)?;
            reply(&json!({ "seq": read_through(req.send, req.seq, req.replayed, req.threads) }))
        }
        "inboxRev" => {
            let req: RevRequest = parse(request)?;
            reply(&json!({ "rev": inbox_rev(&req.revs) }))
        }
        "linkUrl" => {
            let req: LinkRequest = parse(request)?;
            reply(&json!({ "url": link_url(&req.conversation, &req.message) }))
        }
        _ => Err(OpError::Unknown),
    }
}
