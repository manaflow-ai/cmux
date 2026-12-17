//! One link: reliable ordered byte streams carrying multiplexed channels
//! (PROTOCOL.md "Link"). The transport underneath (WebRTC data channels or
//! TCP streams inside WireGuard) is invisible here.
//!
//! A link has a main stream and, when both sides support it, an input lane:
//! a second stream for keystrokes, resizes and their replies (PROTOCOL.md
//! "Lanes"). Each stream's writer sends, in order of priority, control
//! frames (ping, pong, refusals), input-lane frames, then bulk channel data
//! round robin across channels in chunks of [`DATA_CHUNK`], so a keystroke
//! never waits behind a large write.

use std::any::Any;
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{Notify, mpsc, oneshot, watch};
use tokio::task::JoinHandle;
use tokio::time::Instant;
use tokio_util::codec::{FramedRead, FramedWrite};

use crate::frame::{Frame, FrameCodec, FrameType};

/// Events queued per channel before the link reader waits for the owner.
const CHANNEL_DEPTH: usize = 1024;
/// Largest data frame payload this side writes. Larger writes are split, so
/// one write cannot hold a stream for longer than one chunk. (The decoder
/// still accepts frames up to [`crate::frame::MAX_PAYLOAD`] from older peers.)
pub const DATA_CHUNK: usize = 16 * 1024;
/// Bytes one channel may have queued for the writer before its sender waits.
/// Bounds how much stale output sits in front of the link (a ^C stops a
/// flood sooner) and keeps the memory of a fast producer bounded.
const CHANNEL_QUEUE_BYTES: usize = 256 * 1024;
/// The writer flushes after this many bytes, so the transport sees frames
/// in priority order rather than one large batch.
const FLUSH_BYTES: usize = 64 * 1024;
/// How long an attached lane may stay silent before it is given up.
const LANE_CONFIRM: Duration = Duration::from_secs(10);
/// How long opening an input-lane channel waits for a negotiated lane that
/// is still connecting before it falls back to the main stream.
const LANE_WAIT: Duration = Duration::from_secs(2);
/// How long a probe waits for the main stream's pong before it also pings
/// on the input lane ([`Link::probe`]). Above the round trip of a healthy
/// relayed link, so an idle link sends one ping per probe as before.
const PROBE_HEDGE: Duration = Duration::from_millis(500);
/// Set in the nonce of a ping the link's own numbers do not count ([`Link::proof_ping`]). The
/// peer echoes a nonce as it came, and counted nonces count up from 1, far below this.
const UNCOUNTED_PING: u64 = 1 << 63;
/// How long a channel's owner may leave its full queue unread before that
/// channel is closed (`overflow`).
const CHANNEL_STALL: Duration = Duration::from_secs(3);
/// Bytes one channel may hold between the link reader and its owner's queue
/// ([`Inbox`]) before the reader waits for it. Above the god sessions' bursts
/// (20,000 deltas after an outage is about 20 MB), so a channel read slowly
/// never holds the others; still a bound on what one channel can hold.
const CHANNEL_BUFFER_BYTES: usize = 64 * 1024 * 1024;

/// Which end of the link this is: the phone opens odd channel ids, the Mac
/// even ones. Channel 0 carries pings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Role {
    Phone,
    Mac,
}

impl Role {
    fn first_channel(self) -> u32 {
        match self {
            Self::Phone => 1,
            Self::Mac => 2,
        }
    }

    /// Whether the peer may open `channel`.
    fn peer_owns(self, channel: u32) -> bool {
        channel != 0
            && match self {
                Self::Phone => channel.is_multiple_of(2),
                Self::Mac => !channel.is_multiple_of(2),
            }
    }
}

/// The lane a channel rides (PROTOCOL.md "Lanes"). `Input` is for small,
/// latency-bound traffic (terminal keystrokes and resizes and their
/// replies); everything else is `Bulk`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Lane {
    #[default]
    Bulk,
    Input,
    /// The chat the person has open: its words, row patches, tool-call
    /// updates and permission prompts, on a stream of its own so nothing
    /// another chat or a file sends can queue ahead of them. Without the
    /// stream (an older peer, a carrier without it) the channel is bulk.
    Chat,
    /// Large bodies (images, video, attachments, file previews) on a stream
    /// of their own, so they wait behind nothing and nothing waits behind
    /// them. Without the stream the channel is bulk.
    Body,
    /// The Workspaces list and its deltas, on a stream of their own: a list
    /// load never sits in front of a keystroke's echo on the input lane, and
    /// nothing a chat or a file sends sits in front of the list. Without the
    /// stream the channel is an input-lane channel, as the list's was before
    /// there was this lane.
    List,
}

impl Lane {
    fn is_bulk(&self) -> bool {
        *self == Self::Bulk
    }
}

/// The name both sides advertise in signaling when they support the input
/// lane (`lanes: ["input"]`).
pub const INPUT_LANE: &str = "input";

/// The name both sides advertise when they support the open chat's stream.
pub const CHAT_LANE: &str = "chat";

/// The name both sides advertise when they support the stream for large
/// bodies. Not `media` (PROTOCOL.md "Media lane" is browser video as RTP).
pub const BODY_LANE: &str = "body";

/// The name both sides advertise when they support the Workspaces list's stream.
pub const LIST_LANE: &str = "list";

impl Lane {
    /// The lanes that have a stream of their own, in the order the phone
    /// opens them.
    pub const OWN_STREAMS: [Lane; 4] = [Lane::Input, Lane::Chat, Lane::Body, Lane::List];

    /// The name in signaling's `lanes`; `None` for bulk.
    pub fn signal_name(self) -> Option<&'static str> {
        match self {
            Self::Bulk => None,
            Self::Input => Some(INPUT_LANE),
            Self::Chat => Some(CHAT_LANE),
            Self::Body => Some(BODY_LANE),
            Self::List => Some(LIST_LANE),
        }
    }

    /// The lane's fixed name in reports ([`LaneStats`]): `bulk`, `input`, `chat`, `body`, `list`.
    pub fn name(self) -> &'static str {
        self.signal_name().unwrap_or("bulk")
    }

    /// The lane's stream index (0 is the main stream).
    pub fn stream_index(self) -> u8 {
        match self {
            Self::Bulk => 0,
            Self::Input => 1,
            Self::Chat => 2,
            Self::Body => 3,
            Self::List => 4,
        }
    }

    /// The lane whose stream has `index`.
    pub fn of_stream_index(index: u8) -> Option<Self> {
        match index {
            0 => Some(Self::Bulk),
            1 => Some(Self::Input),
            2 => Some(Self::Chat),
            3 => Some(Self::Body),
            4 => Some(Self::List),
            _ => None,
        }
    }
}

/// One lane's counters since the link opened ([`Link::lane_stats`]): the read-only numbers a
/// bandwidth report needs, per stream. Payload bytes of data frames; control frames (pings,
/// opens, closes) are not counted. A lane without a stream of its own (`own_stream` false)
/// has zeros: its channels ride the main stream and count as `bulk`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct LaneStats {
    pub lane: Lane,
    /// Whether the lane's own stream is attached (always for `bulk`, the main stream).
    pub own_stream: bool,
    /// Bytes the stream's writer took to send.
    pub bytes_out: u64,
    /// Bytes read from the peer on the stream.
    pub bytes_in: u64,
    /// Bytes queued for the writer now, and how many channels they belong to.
    pub queued_bytes: u64,
    pub queued_channels: u32,
    /// How long the oldest frame queued now has waited for the writer.
    pub oldest_queued_ms: Option<u64>,
    /// The total time senders waited for room in their channel's queue
    /// ([`CHANNEL_QUEUE_BYTES`]: the link's flow control toward a slow path). Waits that
    /// ended; one in progress counts when it ends (at most one 16 KiB frame later).
    pub blocked_ms: u64,
}

/// Whether the input lane exists on this link.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LaneState {
    /// The peer does not support it (or the lane failed): input-lane
    /// channels ride the main stream at input priority.
    Unavailable,
    /// Negotiated; the second stream is opening, or attached but the peer
    /// has not been heard on it yet.
    Pending,
    /// Attached.
    Ready,
}

#[derive(Debug, Clone)]
pub struct LinkConfig {
    /// Interval between keepalive pings; `None` disables them.
    pub keepalive: Option<Duration>,
    /// How long the link may go without receiving anything (a pong or any
    /// other frame) after a keepalive ping before it closes.
    pub keepalive_timeout: Duration,
    /// Pings go out on the beats of `keepalive` ([`crate::keepalive`]), the
    /// same instants as the phone's other keepalives, instead of
    /// `keepalive` after the last pong.
    pub aligned: bool,
}

impl Default for LinkConfig {
    fn default() -> Self {
        Self {
            keepalive: Some(Duration::from_secs(15)),
            keepalive_timeout: Duration::from_secs(20),
            aligned: false,
        }
    }
}

impl LinkConfig {
    /// A phone link with Align Keepalives on: a ping on every 10 s beat. Its
    /// tunnel then sends no WireGuard keepalive of its own
    /// (`DialOptions::aligned_keepalives`): each ping is a tunnel datagram on
    /// the same routes, as often, so NAT bindings and the peer's `reach`
    /// answers keep today's 10 s rhythm.
    pub fn aligned() -> Self {
        Self { keepalive: Some(crate::keepalive::BEAT), aligned: true, ..Self::default() }
    }
}

/// `open` payload.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OpenRequest {
    pub service: String,
    #[serde(default)]
    pub args: serde_json::Value,
    /// Absent (bulk) on the wire unless `input`; older peers ignore it.
    #[serde(default, skip_serializing_if = "Lane::is_bulk")]
    pub lane: Lane,
}

/// `close` payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloseInfo {
    pub code: String,
    #[serde(default)]
    pub reason: String,
}

impl CloseInfo {
    pub fn new(code: impl Into<String>, reason: impl Into<String>) -> Self {
        Self { code: code.into(), reason: reason.into() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChannelEvent {
    Data(Bytes),
    Closed(CloseInfo),
}

#[derive(Debug, thiserror::Error, Clone, PartialEq, Eq)]
pub enum LinkError {
    #[error("the link is closed: {0}")]
    Closed(String),
    #[error("the channel is closed")]
    ChannelClosed,
    #[error("timed out")]
    Timeout,
}

/// A frame's scheduling class on its stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Class {
    /// Ping, pong, refusals: first.
    Control,
    /// Input-lane channels: before any bulk data.
    Input,
    /// Everything else, round robin per channel.
    Bulk,
}

impl From<Lane> for Class {
    fn from(lane: Lane) -> Self {
        match lane {
            // A chat or body channel has a stream of its own (or, without
            // one, is an ordinary bulk channel): its channels take turns.
            Lane::Bulk | Lane::Chat | Lane::Body | Lane::List => Self::Bulk,
            Lane::Input => Self::Input,
        }
    }
}

/// Main stream, input lane, the open chat's stream, the stream for bodies.
const MAIN: usize = 0;
const INPUT: usize = 1;
const CHAT: usize = 2;
const BODY: usize = 3;
const LIST: usize = 4;
const STREAMS: usize = 5;

fn stream_of(lane: Lane) -> usize {
    usize::from(lane.stream_index())
}

#[derive(Default)]
struct Queues {
    control: VecDeque<Frame>,
    input: VecDeque<Frame>,
    bulk: HashMap<u32, VecDeque<Frame>>,
    /// Bulk channels with queued frames, in round-robin order.
    turns: VecDeque<u32>,
    /// Queued payload bytes per channel (input and bulk).
    bytes: HashMap<u32, usize>,
    /// When each queued data frame was queued, per channel, oldest first ([`LaneStats`]).
    queued_at: HashMap<u32, VecDeque<Instant>>,
    /// Payload bytes the writer took, and the time senders waited for room ([`LaneStats`]).
    bytes_out: u64,
    blocked: Duration,
    shutdown: bool,
}

enum Next {
    Frame(Frame),
    Shutdown,
}

/// What became of a data frame [`Outbox::push_data`] was given.
enum Pushed {
    Queued,
    /// The writer is gone.
    Shutdown,
    /// Its channel closed while it waited for room.
    ChannelClosed,
}

/// One stream's outgoing frames, by priority.
#[derive(Default)]
struct Outbox {
    queues: Mutex<Queues>,
    /// Wakes the writer.
    ready: Notify,
    /// Wakes senders waiting for room in their channel's queue.
    room: Notify,
}

impl Outbox {
    fn lock(&self) -> std::sync::MutexGuard<'_, Queues> {
        self.queues.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn enqueue(queues: &mut Queues, class: Class, frame: Frame) {
        if class != Class::Control {
            queues.queued_at.entry(frame.channel).or_default().push_back(Instant::now());
        }
        match class {
            Class::Control => queues.control.push_back(frame),
            Class::Input => {
                *queues.bytes.entry(frame.channel).or_default() += frame.payload.len();
                queues.input.push_back(frame);
            }
            Class::Bulk => {
                let channel = frame.channel;
                *queues.bytes.entry(channel).or_default() += frame.payload.len();
                let queue = queues.bulk.entry(channel).or_default();
                if queue.is_empty() {
                    queues.turns.push_back(channel);
                }
                queue.push_back(frame);
            }
        }
    }

    /// Payload bytes queued on this stream (input and bulk channels).
    fn queued_bytes(&self) -> usize {
        self.lock().bytes.values().sum()
    }

    /// Queue without waiting (control frames, open, close). `false` once
    /// the writer is gone.
    fn push(&self, class: Class, frame: Frame) -> bool {
        {
            let mut queues = self.lock();
            if queues.shutdown {
                return false;
            }
            Self::enqueue(&mut queues, class, frame);
        }
        self.ready.notify_one();
        true
    }

    /// Queue a channel's data frame, waiting while that channel already
    /// has [`CHANNEL_QUEUE_BYTES`] queued. Gives up once the writer is gone
    /// or the channel is `closed` (its close wakes the wait).
    async fn push_data(&self, class: Class, frame: Frame, closed: &AtomicBool) -> Pushed {
        loop {
            let room = self.room.notified();
            tokio::pin!(room);
            room.as_mut().enable();
            {
                let mut queues = self.lock();
                if queues.shutdown {
                    return Pushed::Shutdown;
                }
                if closed.load(Ordering::Acquire) {
                    return Pushed::ChannelClosed;
                }
                let used = queues.bytes.get(&frame.channel).copied().unwrap_or(0);
                if used == 0 || used + frame.payload.len() <= CHANNEL_QUEUE_BYTES {
                    Self::enqueue(&mut queues, class, frame);
                    drop(queues);
                    self.ready.notify_one();
                    return Pushed::Queued;
                }
            }
            let waiting = Instant::now();
            room.await;
            self.lock().blocked += waiting.elapsed();
        }
    }

    /// The next frame by priority, without waiting.
    fn pop(&self) -> Option<Next> {
        let mut queues = self.lock();
        if let Some(frame) = queues.control.pop_front() {
            return Some(Next::Frame(frame));
        }
        let frame = if let Some(frame) = queues.input.pop_front() {
            frame
        } else if let Some(channel) = queues.turns.pop_front() {
            let queue = queues.bulk.get_mut(&channel).expect("a turn has a queue");
            let frame = queue.pop_front().expect("a turn has a frame");
            if queue.is_empty() {
                queues.bulk.remove(&channel);
            } else {
                queues.turns.push_back(channel);
            }
            frame
        } else if queues.shutdown {
            return Some(Next::Shutdown);
        } else {
            return None;
        };
        queues.bytes_out += frame.payload.len() as u64;
        if let Some(times) = queues.queued_at.get_mut(&frame.channel) {
            times.pop_front();
            if times.is_empty() {
                queues.queued_at.remove(&frame.channel);
            }
        }
        if let Some(used) = queues.bytes.get_mut(&frame.channel) {
            *used = used.saturating_sub(frame.payload.len());
            if *used == 0 {
                queues.bytes.remove(&frame.channel);
            }
            drop(queues);
            self.room.notify_waiters();
        }
        Some(Next::Frame(frame))
    }

    async fn next(&self) -> Next {
        loop {
            let ready = self.ready.notified();
            tokio::pin!(ready);
            ready.as_mut().enable();
            if let Some(next) = self.pop() {
                return next;
            }
            ready.await;
        }
    }

    /// Drop `channel`'s queued data frames: the peer closed the channel and
    /// discards anything still on its way. A terminal the phone gave up on a
    /// slow link left up to [`CHANNEL_QUEUE_BYTES`] of its output queued here,
    /// and its next attach then shared the link with that backlog until it
    /// drained (T12: each reattach added one).
    fn drop_channel(&self, channel: u32) {
        {
            let mut queues = self.lock();
            queues.bytes.remove(&channel);
            queues.queued_at.remove(&channel);
            if queues.bulk.remove(&channel).is_some() {
                queues.turns.retain(|turn| *turn != channel);
            }
            queues.input.retain(|frame| frame.channel != channel);
        }
        self.room.notify_waiters();
    }

    /// Stop accepting frames; the writer sends what is queued, then closes.
    fn shut(&self) {
        self.lock().shutdown = true;
        self.ready.notify_one();
        self.room.notify_waiters();
    }
}

/// Where a channel's inbound events go.
struct Route {
    inbox: Inbox,
    /// The channel's sender's closed flag: the peer's close sets it, so a send
    /// in progress stops instead of streaming into a channel the peer dropped.
    closed: Arc<AtomicBool>,
}

/// A channel's inbound events on their way to its owner. The link reader
/// hands each one over without waiting (up to [`CHANNEL_BUFFER_BYTES`]), and
/// a task per channel delivers them, in order, into the owner's queue. One
/// channel read slowly (a god session's backlog applied on a busy main
/// actor) used to hold the reader, so every other channel and the link's
/// pongs waited behind it, and the phone's 2 s probe redialed a healthy link
/// (iOS reliability matrix, degenerate_slow_consumer_after_outage). A channel
/// whose owner leaves its queue unread for [`CHANNEL_STALL`] is still closed
/// `overflow`.
#[derive(Clone)]
struct Inbox {
    tx: mpsc::UnboundedSender<ChannelEvent>,
    owner: mpsc::Sender<ChannelEvent>,
    buffered: Arc<AtomicUsize>,
    room: Arc<Notify>,
}

fn event_bytes(event: &ChannelEvent) -> usize {
    match event {
        ChannelEvent::Data(data) => data.len(),
        ChannelEvent::Closed(_) => 0,
    }
}

impl Inbox {
    fn new(owner: mpsc::Sender<ChannelEvent>, inner: &Arc<Inner>, stream: usize, channel: u32) -> Self {
        let (tx, mut rx) = mpsc::unbounded_channel::<ChannelEvent>();
        let buffered = Arc::new(AtomicUsize::new(0));
        let room = Arc::new(Notify::new());
        let link = Arc::downgrade(inner);
        let deliver = owner.clone();
        let (counted, woken) = (Arc::clone(&buffered), Arc::clone(&room));
        tokio::spawn(async move {
            while let Some(event) = rx.recv().await {
                let size = event_bytes(&event);
                let closing = matches!(event, ChannelEvent::Closed(_));
                let sent = tokio::time::timeout(CHANNEL_STALL, deliver.send(event)).await;
                counted.fetch_sub(size, Ordering::AcqRel);
                woken.notify_waiters();
                match sent {
                    Ok(Ok(())) if !closing => {}
                    // Delivered the close, or the owner dropped its receiver.
                    Ok(Ok(())) | Ok(Err(_)) => {
                        if let Some(inner) = link.upgrade() {
                            inner.lock_channels().remove(&channel);
                        }
                        return;
                    }
                    Err(_) => {
                        if !closing && let Some(inner) = link.upgrade() {
                            tracing::warn!(channel, "channel not read for {CHANNEL_STALL:?}; closing it");
                            if inner.lock_channels().remove(&channel).is_some() {
                                refuse(&inner, stream, channel, "overflow", "the channel was not read");
                            }
                        }
                        return;
                    }
                }
            }
        });
        Self { tx, owner, buffered, room }
    }

    /// Hands `event` to the channel. Waits only while the channel already
    /// holds [`CHANNEL_BUFFER_BYTES`], at most [`CHANNEL_STALL`]; false when
    /// it stayed full or is gone.
    async fn push(&self, event: ChannelEvent) -> bool {
        let size = event_bytes(&event);
        let deadline = Instant::now() + CHANNEL_STALL;
        loop {
            let room = self.room.notified();
            let held = self.buffered.load(Ordering::Acquire);
            if held == 0 || held + size <= CHANNEL_BUFFER_BYTES {
                break;
            }
            if tokio::time::timeout_at(deadline, room).await.is_err() {
                return false;
            }
        }
        self.buffered.fetch_add(size, Ordering::AcqRel);
        if self.tx.send(event).is_err() {
            self.buffered.fetch_sub(size, Ordering::AcqRel);
            return false;
        }
        true
    }

    /// Queues `event` behind what the channel holds, without waiting (a close).
    fn push_now(&self, event: ChannelEvent) {
        let _ = self.tx.send(event);
    }

    fn owner_gone(&self) -> bool {
        self.owner.is_closed()
    }
}

/// A link's pings for its path report: counts since the link opened, round trips since the
/// last [`Link::take_ping_stats`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PingStats {
    /// Pings sent since the link opened.
    pub sent: u64,
    /// Pongs to them received since the link opened (late ones too).
    pub answered: u64,
    /// Pings still waiting for their pong when taken.
    pub waiting: u64,
    /// Round trips (ms) since the last take, at most [`Self::MAX_SAMPLES`].
    pub samples: Vec<u32>,
}

impl PingStats {
    pub const MAX_SAMPLES: usize = 256;

    fn sample(&mut self, rtt: Duration) {
        if self.samples.len() < Self::MAX_SAMPLES {
            self.samples.push(u32::try_from(rtt.as_millis()).unwrap_or(u32::MAX));
        }
    }
}

struct Inner {
    role: Role,
    /// Per stream: [`MAIN`], [`INPUT`], [`CHAT`], [`BODY`].
    outboxes: [Outbox; STREAMS],
    /// Payload bytes of the data frames read on each stream ([`LaneStats`]).
    bytes_in: [AtomicU64; STREAMS],
    /// What the writers put on the wire and how long that took ([`crate::bandwidth`]).
    wire: crate::bandwidth::WireCounters,
    lane: watch::Sender<LaneState>,
    /// The lane's stream was attached (at most once).
    lane_attached: AtomicBool,
    /// The same pair for [`CHAT`] and [`BODY`].
    side_lanes: [watch::Sender<LaneState>; 3],
    side_attached: [AtomicBool; 3],
    /// When the reader last received a frame. Any inbound frame proves the
    /// peer is alive, so a busy link never times out on a slow pong.
    last_rx: Mutex<Instant>,
    /// When the reader last received a frame other than a ping or a pong:
    /// the link carries traffic, not only keepalives.
    last_traffic: Mutex<Instant>,
    channels: Mutex<HashMap<u32, Route>>,
    next_channel: AtomicU32,
    next_nonce: AtomicU64,
    pings: Mutex<HashMap<u64, oneshot::Sender<Instant>>>,
    rtt: watch::Sender<Option<Duration>>,
    /// Ping counts and round trips for the link's path report ([`Link::take_ping_stats`]).
    ping_stats: Mutex<PingStats>,
    closed: watch::Sender<Option<String>>,
    incoming: tokio::sync::Mutex<mpsc::Receiver<IncomingChannel>>,
    /// A sender for the input lane's reader; dropped when the link closes so
    /// `accept` ends once the readers are gone.
    incoming_tx: Mutex<Option<mpsc::Sender<IncomingChannel>>>,
    tasks: Mutex<Vec<JoinHandle<()>>>,
    /// Keeps the transport (peer connection, tunnel) alive with the link.
    transport: Mutex<Option<Box<dyn Any + Send>>>,
    /// The media lane, when the dial negotiated one.
    media: Mutex<Option<crate::media::MediaLane>>,
    /// Bytes, round trips and keystroke echoes for the person's link report
    /// ([`crate::link_report`]).
    meter: crate::link_report::LinkMeter,
    /// What a transport change should move ([`crate::link_proof`]).
    proof: crate::link_proof::ProofMeter,
}

impl Inner {
    fn lock_channels(&self) -> std::sync::MutexGuard<'_, HashMap<u32, Route>> {
        self.channels.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn closed_reason(&self) -> Option<String> {
        self.closed.borrow().clone()
    }

    fn closed_error(&self) -> LinkError {
        LinkError::Closed(self.closed_reason().unwrap_or_else(|| "writer stopped".into()))
    }

    /// Queue a frame that never waits (control, open, close).
    fn push(&self, stream: usize, class: Class, frame: Frame) -> Result<(), LinkError> {
        if self.closed_reason().is_some() || !self.outboxes[stream].push(class, frame) {
            return Err(self.closed_error());
        }
        Ok(())
    }

    /// Queue a ping or pong ahead of channel data.
    fn send_control(&self, frame: Frame) -> Result<(), LinkError> {
        self.push(MAIN, Class::Control, frame)
    }

    /// Ping on the input lane with no one waiting for the pong: its arrival is an inbound
    /// frame, which is what a probe hedged this way reads ([`Link::probe`]).
    fn ping_lane(&self) {
        let nonce = self.next_nonce.fetch_add(1, Ordering::Relaxed);
        if self
            .push(INPUT, Class::Control, Frame::new(0, FrameType::Ping, nonce.to_be_bytes().to_vec()))
            .is_ok()
        {
            self.ping_stats.lock().unwrap_or_else(PoisonError::into_inner).sent += 1;
        }
    }

    fn received(&self) {
        *self.last_rx.lock().unwrap_or_else(PoisonError::into_inner) = Instant::now();
    }

    fn received_traffic(&self) {
        *self.last_traffic.lock().unwrap_or_else(PoisonError::into_inner) = Instant::now();
    }

    fn last_received(&self) -> Instant {
        *self.last_rx.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Mark the link closed (once) and tell every channel.
    fn shut(&self, reason: &str) {
        let first = self.closed.send_if_modified(|state| {
            if state.is_none() {
                *state = Some(reason.to_owned());
                true
            } else {
                false
            }
        });
        if !first {
            return;
        }
        tracing::debug!(reason, "link closed");
        {
            let now = tokio::time::Instant::now();
            let transport = self.transport.lock().unwrap_or_else(PoisonError::into_inner);
            let repair = transport.as_deref().and_then(crate::dial::wireguard::repair_of);
            self.proof.closed(
                now,
                self.outboxes[MAIN].queued_bytes(),
                self.meter.last_seconds_bytes(now),
                repair,
            );
        }
        let channels: Vec<_> = self.lock_channels().drain().map(|(_, route)| route.inbox).collect();
        for inbox in channels {
            inbox.push_now(ChannelEvent::Closed(CloseInfo::new("link_closed", reason)));
        }
        self.pings.lock().unwrap_or_else(PoisonError::into_inner).clear();
        self.incoming_tx.lock().unwrap_or_else(PoisonError::into_inner).take();
        for outbox in &self.outboxes {
            outbox.shut();
        }
        for stream in [INPUT, CHAT, BODY, LIST] {
            self.lane_of(stream).send_if_modified(|state| {
                let changed = *state == LaneState::Pending;
                if changed {
                    *state = LaneState::Unavailable;
                }
                changed
            });
        }
        self.media.lock().unwrap_or_else(PoisonError::into_inner).take();
        // Dropping the transport tears down the peer connection or tunnel.
        let transport = self.transport.lock().unwrap_or_else(PoisonError::into_inner).take();
        drop(transport);
    }
}

/// A channel the peer opened.
pub struct IncomingChannel {
    pub service: String,
    pub args: serde_json::Value,
    /// The lane the peer asked for.
    pub lane: Lane,
    pub channel: Channel,
}

/// A running link. Cheap to clone; every clone is the same link. Call
/// [`Link::close`] to end it; it also ends when the transport does.
#[derive(Clone)]
pub struct Link {
    inner: Arc<Inner>,
}

impl std::fmt::Debug for Link {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Link").field("role", &self.inner.role).finish_non_exhaustive()
    }
}

impl Inner {
    /// The state of the lane whose stream is `stream` (never [`MAIN`]).
    fn lane_of(&self, stream: usize) -> &watch::Sender<LaneState> {
        match stream {
            CHAT => &self.side_lanes[0],
            BODY => &self.side_lanes[1],
            LIST => &self.side_lanes[2],
            _ => &self.lane,
        }
    }

    fn attached_of(&self, stream: usize) -> &AtomicBool {
        match stream {
            CHAT => &self.side_attached[0],
            BODY => &self.side_attached[1],
            LIST => &self.side_attached[2],
            _ => &self.lane_attached,
        }
    }
}

impl Link {
    /// Run a link over `stream`. `transport` is kept alive until the link
    /// closes (a peer connection, a tunnel, a task guard).
    pub fn new<S>(stream: S, role: Role, config: LinkConfig, transport: Option<Box<dyn Any + Send>>) -> Self
    where
        S: AsyncRead + AsyncWrite + Send + 'static,
    {
        let (incoming_tx, incoming_rx) = mpsc::channel(64);
        let inner = Arc::new(Inner {
            role,
            outboxes: std::array::from_fn(|_| Outbox::default()),
            bytes_in: std::array::from_fn(|_| AtomicU64::new(0)),
            wire: crate::bandwidth::WireCounters::default(),
            lane: watch::channel(LaneState::Unavailable).0,
            lane_attached: AtomicBool::new(false),
            side_lanes: std::array::from_fn(|_| watch::channel(LaneState::Unavailable).0),
            side_attached: std::array::from_fn(|_| AtomicBool::new(false)),
            last_rx: Mutex::new(Instant::now()),
            last_traffic: Mutex::new(Instant::now()),
            channels: Mutex::new(HashMap::new()),
            next_channel: AtomicU32::new(role.first_channel()),
            next_nonce: AtomicU64::new(1),
            pings: Mutex::new(HashMap::new()),
            rtt: watch::channel(None).0,
            ping_stats: Mutex::new(PingStats::default()),
            closed: watch::channel(None).0,
            incoming: tokio::sync::Mutex::new(incoming_rx),
            incoming_tx: Mutex::new(Some(incoming_tx.clone())),
            tasks: Mutex::new(Vec::new()),
            transport: Mutex::new(transport),
            media: Mutex::new(None),
            meter: crate::link_report::LinkMeter::default(),
            proof: crate::link_proof::ProofMeter::default(),
        });
        let (read_half, write_half) = tokio::io::split(stream);
        let writer =
            tokio::spawn(write_loop(Arc::clone(&inner), MAIN, FramedWrite::new(write_half, FrameCodec)));
        let reader = tokio::spawn(read_loop(
            Arc::clone(&inner),
            MAIN,
            FramedRead::new(read_half, FrameCodec),
            incoming_tx,
        ));
        let mut tasks = vec![writer, reader];
        if let Some(interval) = config.keepalive
            && config.aligned
        {
            let link = Self { inner: Arc::clone(&inner) };
            tasks.push(tokio::spawn(aligned_keepalive(link, interval, config.keepalive_timeout)));
        } else if let Some(interval) = config.keepalive {
            let link = Self { inner: Arc::clone(&inner) };
            tasks.push(tokio::spawn(async move {
                let mut closed = link.inner.closed.subscribe();
                loop {
                    tokio::select! {
                        () = tokio::time::sleep(interval) => {}
                        _ = closed.wait_for(Option::is_some) => return,
                    }
                    let sent = Instant::now();
                    let ping = link.ping();
                    tokio::pin!(ping);
                    loop {
                        // Wait for the pong, but count any inbound frame as
                        // life: a pong can trail a full transmit queue.
                        let deadline = link.inner.last_received().max(sent) + config.keepalive_timeout;
                        tokio::select! {
                            result = &mut ping => {
                                if result.is_err() {
                                    return;
                                }
                                break;
                            }
                            () = tokio::time::sleep_until(deadline) => {
                                let quiet_since = link.inner.last_received().max(sent);
                                if quiet_since + config.keepalive_timeout <= Instant::now() {
                                    link.inner.shut("keepalive timed out");
                                    return;
                                }
                            }
                        }
                    }
                }
            }));
        }
        *inner.tasks.lock().unwrap_or_else(PoisonError::into_inner) = tasks;
        Self { inner }
    }

    /// Attaches the media lane the dial negotiated.
    pub fn attach_media(&self, lane: crate::media::MediaLane) {
        *self.inner.media.lock().unwrap_or_else(PoisonError::into_inner) = Some(lane);
    }

    /// The media lane (browser video as RTP), if this link has one.
    pub fn media(&self) -> Option<crate::media::MediaLane> {
        self.inner.media.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    pub fn role(&self) -> Role {
        self.inner.role
    }

    /// The input lane was negotiated and its stream is on the way. Until
    /// [`Link::attach_input_lane`] (or [`Link::input_lane_failed`]), opening
    /// an input-lane channel waits briefly for it.
    pub fn expect_input_lane(&self) {
        self.expect_lane(Lane::Input);
    }

    /// [`Link::expect_input_lane`] for any lane with a stream of its own.
    pub fn expect_lane(&self, lane: Lane) {
        let stream = stream_of(lane);
        if stream != MAIN && !self.is_closed() {
            self.inner.lane_of(stream).send_if_modified(|state| {
                let changed = *state == LaneState::Unavailable;
                if changed {
                    *state = LaneState::Pending;
                }
                changed
            });
        }
    }

    /// The negotiated input lane could not be opened: input-lane channels
    /// ride the main stream.
    pub fn input_lane_failed(&self, why: &str) {
        self.lane_failed(Lane::Input, why);
    }

    /// [`Link::input_lane_failed`] for any lane with a stream of its own.
    pub fn lane_failed(&self, lane: Lane, why: &str) {
        let stream = stream_of(lane);
        if stream == MAIN {
            return;
        }
        let changed = self.inner.lane_of(stream).send_if_modified(|state| {
            let changed = *state == LaneState::Pending;
            if changed {
                *state = LaneState::Unavailable;
            }
            changed
        });
        if changed {
            tracing::info!(why, ?lane, "lane unavailable; its channels ride the main stream");
        }
    }

    /// Run the input lane over `stream` (the second data channel or TCP
    /// stream of the same transport). A second attach is ignored.
    pub fn attach_input_lane<S>(&self, stream: S)
    where
        S: AsyncRead + AsyncWrite + Send + 'static,
    {
        self.attach_lane(Lane::Input, stream);
    }

    /// Run `lane` over `stream` (one more data channel or TCP stream of the
    /// same transport). A second attach of a lane, and bulk, are ignored.
    pub fn attach_lane<S>(&self, lane: Lane, stream: S)
    where
        S: AsyncRead + AsyncWrite + Send + 'static,
    {
        let index = stream_of(lane);
        if index == MAIN || self.is_closed() || self.inner.attached_of(index).swap(true, Ordering::AcqRel) {
            return;
        }
        let (read_half, write_half) = tokio::io::split(stream);
        // Channels the peer opens on the lane arrive through the same
        // accept queue.
        let Some(incoming) = self.inner.incoming_tx.lock().unwrap_or_else(PoisonError::into_inner).clone()
        else {
            return;
        };
        let writer = tokio::spawn(write_loop(
            Arc::clone(&self.inner),
            index,
            FramedWrite::new(write_half, FrameCodec),
        ));
        let reader = tokio::spawn(read_loop(
            Arc::clone(&self.inner),
            index,
            FramedRead::new(read_half, FrameCodec),
            incoming,
        ));
        // The lane is used only once the peer is heard on it: each side
        // says hello (a ping) when it attaches, and the first frame that
        // arrives on the lane confirms it. A lane only one side attached
        // (one side's 10 s wait ran out) is never used.
        self.inner.lane_of(index).send_if_modified(|state| {
            let changed = *state == LaneState::Unavailable;
            if changed {
                *state = LaneState::Pending;
            }
            changed
        });
        let _ = self.inner.push(
            index,
            Class::Control,
            Frame::new(0, FrameType::Ping, 0u64.to_be_bytes().to_vec()),
        );
        let link = self.clone();
        let confirm = tokio::spawn(async move {
            let mut state = link.inner.lane_of(index).subscribe();
            let confirmed =
                tokio::time::timeout(LANE_CONFIRM, state.wait_for(|state| *state != LaneState::Pending))
                    .await;
            if confirmed.is_err() {
                link.lane_failed(lane, "the peer never answered on the lane");
            }
        });
        self.inner.tasks.lock().unwrap_or_else(PoisonError::into_inner).extend([writer, reader, confirm]);
        tracing::debug!(role = ?self.inner.role, ?lane, "lane attached");
    }

    /// The input lane's state.
    pub fn input_lane(&self) -> LaneState {
        *self.inner.lane.borrow()
    }

    /// The state of `lane`'s own stream ([`LaneState::Unavailable`] for bulk,
    /// which has none).
    pub fn lane_state(&self, lane: Lane) -> LaneState {
        match stream_of(lane) {
            MAIN => LaneState::Unavailable,
            stream => *self.inner.lane_of(stream).borrow(),
        }
    }

    /// Each lane's counters since the link opened, in the order `bulk`, `input`, `chat`,
    /// `body`, `list` ([`LaneStats`]). Read-only, and cheap enough for a report every second.
    pub fn lane_stats(&self) -> Vec<LaneStats> {
        let now = Instant::now();
        [Lane::Bulk, Lane::Input, Lane::Chat, Lane::Body, Lane::List]
            .into_iter()
            .map(|lane| {
                let stream = stream_of(lane);
                let own_stream = lane == Lane::Bulk || self.lane_state(lane) == LaneState::Ready;
                let mut stats = LaneStats {
                    lane,
                    own_stream,
                    bytes_out: 0,
                    bytes_in: 0,
                    queued_bytes: 0,
                    queued_channels: 0,
                    oldest_queued_ms: None,
                    blocked_ms: 0,
                };
                let (Some(outbox), Some(bytes_in)) =
                    (self.inner.outboxes.get(stream), self.inner.bytes_in.get(stream))
                else {
                    return stats;
                };
                let queues = outbox.lock();
                stats.bytes_out = queues.bytes_out;
                stats.bytes_in = bytes_in.load(Ordering::Relaxed);
                stats.queued_bytes = queues.bytes.values().map(|bytes| *bytes as u64).sum();
                stats.queued_channels = u32::try_from(queues.bytes.len()).unwrap_or(u32::MAX);
                stats.oldest_queued_ms =
                    queues.queued_at.values().filter_map(|times| times.front()).min().map(|oldest| {
                        u64::try_from(now.duration_since(*oldest).as_millis()).unwrap_or(u64::MAX)
                    });
                stats.blocked_ms = u64::try_from(queues.blocked.as_millis()).unwrap_or(u64::MAX);
                stats
            })
            .collect()
    }

    /// Open a channel to `service` on the main stream. A refusal arrives as
    /// a `Closed` event.
    pub async fn open(&self, service: &str, args: serde_json::Value) -> Result<Channel, LinkError> {
        self.open_on(service, args, Lane::Bulk).await
    }

    /// Open a channel on `lane`. An input-lane channel rides the input lane
    /// when the link has one (waiting up to 2 s for a lane that is still
    /// opening), else the main stream ahead of bulk data. The `open` frame
    /// carries the lane, so the peer schedules its replies the same way.
    pub async fn open_on(
        &self,
        service: &str,
        args: serde_json::Value,
        lane: Lane,
    ) -> Result<Channel, LinkError> {
        let mut lane = lane;
        let mut stream = self.own_stream(lane).await;
        if stream == MAIN && lane == Lane::List {
            // The list without its stream is what it was before the lane: an
            // input-lane channel.
            lane = Lane::Input;
            stream = self.own_stream(lane).await;
        }
        // A chat or body channel without its stream is an ordinary bulk
        // channel, and says so: a peer that does not know the lane (the only
        // way the stream is missing after a negotiation) must still parse it.
        let lane = if stream == MAIN && lane != Lane::Input { Lane::Bulk } else { lane };
        let class = Class::from(lane);
        let id = self.inner.next_channel.fetch_add(2, Ordering::Relaxed);
        let (tx, rx) = mpsc::channel(CHANNEL_DEPTH);
        let closed = Arc::new(AtomicBool::new(false));
        let inbox = Inbox::new(tx, &self.inner, stream, id);
        self.inner.lock_channels().insert(id, Route { inbox, closed: Arc::clone(&closed) });
        let payload = serde_json::to_vec(&OpenRequest { service: service.to_owned(), args, lane })
            .expect("open request serializes");
        if let Err(error) = self.inner.push(stream, class, Frame::new(id, FrameType::Open, payload)) {
            self.inner.lock_channels().remove(&id);
            return Err(error);
        }
        Ok(Channel::new(id, stream, class, Arc::clone(&self.inner), rx, closed))
    }

    /// `lane`'s own stream when the link has it (waiting up to [`LANE_WAIT`] for one that is
    /// still opening), else the main stream.
    async fn own_stream(&self, lane: Lane) -> usize {
        match stream_of(lane) {
            MAIN => MAIN,
            own => {
                let mut state = self.inner.lane_of(own).subscribe();
                let settled =
                    tokio::time::timeout(LANE_WAIT, state.wait_for(|state| *state != LaneState::Pending))
                        .await;
                match settled {
                    Ok(Ok(state)) if *state == LaneState::Ready => own,
                    _ => MAIN,
                }
            }
        }
    }

    /// The next channel the peer opened, or `None` once the link is closed.
    pub async fn accept(&self) -> Option<IncomingChannel> {
        self.inner.incoming.lock().await.recv().await
    }

    /// Round-trip one ping.
    pub async fn ping(&self) -> Result<Duration, LinkError> {
        let busy = self.carrying();
        let rtt = self.round_trip(true).await?;
        self.inner.ping_stats.lock().unwrap_or_else(PoisonError::into_inner).sample(rtt);
        self.inner.meter.on_rtt(rtt);
        self.inner.wire.on_rtt(rtt);
        self.inner.rtt.send_replace(Some(rtt));
        if busy {
            self.inner.proof.on_busy_rtt(rtt);
        }
        Ok(rtt)
    }

    /// Round-trip one ping on the main stream that the link's own numbers do not count: not in
    /// [`Self::take_ping_stats`] (sent, lost or its round trips), not in [`Self::rtt`].
    /// [`crate::link_proof::spawn`] times a path change and a stream that carries a transfer
    /// with it, and the ping numbers keep the meaning they had.
    pub async fn proof_ping(&self) -> Result<Duration, LinkError> {
        self.round_trip(false).await
    }

    /// One ping on the main stream and its pong. `counted`: it is one of the link's own pings.
    /// An uncounted ping's nonce has [`UNCOUNTED_PING`] set, so its pong is not read as an
    /// answer to a counted one.
    async fn round_trip(&self, counted: bool) -> Result<Duration, LinkError> {
        let nonce =
            self.inner.next_nonce.fetch_add(1, Ordering::Relaxed) | if counted { 0 } else { UNCOUNTED_PING };
        let (tx, rx) = oneshot::channel();
        self.inner.pings.lock().unwrap_or_else(PoisonError::into_inner).insert(nonce, tx);
        // A caller that stops waiting (a probe's timeout) takes its entry out.
        struct Pending<'a>(&'a Inner, u64);
        impl Drop for Pending<'_> {
            fn drop(&mut self) {
                self.0.pings.lock().unwrap_or_else(PoisonError::into_inner).remove(&self.1);
            }
        }
        let _pending = Pending(&self.inner, nonce);
        let started = Instant::now();
        self.inner.send_control(Frame::new(0, FrameType::Ping, nonce.to_be_bytes().to_vec()))?;
        if counted {
            self.inner.ping_stats.lock().unwrap_or_else(PoisonError::into_inner).sent += 1;
        }
        let answered = rx
            .await
            .map_err(|_| LinkError::Closed(self.inner.closed_reason().unwrap_or_else(|| "closed".into())))?;
        Ok(answered.saturating_duration_since(started))
    }

    /// Whether the link carries a transfer now: it moved enough in its last two seconds
    /// ([`crate::link_report::LinkMeter::carrying`]), or its main outbox is backed up
    /// ([`crate::link_proof::BACKLOG_BYTES`]), which is also true of an upload that stalled.
    pub fn carrying(&self) -> bool {
        self.inner.meter.carrying(tokio::time::Instant::now())
            || self.inner.outboxes[MAIN].queued_bytes() >= crate::link_proof::BACKLOG_BYTES
    }

    /// What a transport change should move, since the last call ([`crate::link_proof`]): one
    /// reader, the app, which sends it with its latency records.
    pub fn take_proof(&self) -> crate::link_proof::ProofWindow {
        self.inner.proof.take(self.inner.meter.take_peaks(), self.repair())
    }

    /// The link's proof meter: [`crate::link_proof::spawn`] feeds it the pings it times.
    pub fn proof(&self) -> &crate::link_proof::ProofMeter {
        &self.inner.proof
    }

    /// What `read` finds in the transport this link holds (a WireGuard tunnel's repair data).
    pub(crate) fn of_transport<R>(&self, read: impl FnOnce(&(dyn Any + Send)) -> Option<R>) -> Option<R> {
        let transport = self.inner.transport.lock().unwrap_or_else(PoisonError::into_inner);
        transport.as_deref().and_then(read)
    }

    /// Whether the link is alive, within `timeout`: `Ok(Some(rtt))` on the
    /// pong, `Ok(None)` as soon as any other frame arrives after the ping went
    /// out (a pong can trail a full transmit queue on a slow relay; the link's
    /// own keepalive counts any inbound frame as life too), `Err(Timeout)`
    /// only when nothing at all came back, `Err(Closed)` once closed.
    ///
    /// Any frame proves only the peer-to-us direction: a link whose uplink
    /// alone broke still reads alive here until the peer's own keepalive
    /// closes it (15 s ping, 20 s timeout), the bound the link already had.
    ///
    /// The ping rides the main stream, behind whatever that stream's
    /// transport already took: an upload through a narrow relay, or one
    /// recovering a loss, holds it there for seconds while the peer has
    /// nothing to send back, and the app redialed a link that was delivering
    /// (a 20 Mbit/s relayed upload, 2026-12-06: round trips of 29, 81, 258
    /// and 2 144 ms, then the probe failed and the upload ended early). So a
    /// pong that is late by [`PROBE_HEDGE`] (a quarter of a shorter timeout)
    /// gets a second ping on the input lane, a stream of its own that the
    /// upload does not fill; its pong is a frame from the peer, `Ok(None)`.
    /// A link with no lane, or one whose pong is on time, sends nothing more.
    pub async fn probe(&self, timeout: Duration) -> Result<Option<Duration>, LinkError> {
        /// How often arrivals are checked while the pong is outstanding.
        const TRAFFIC_CHECK: Duration = Duration::from_millis(50);
        let began = tokio::time::Instant::now();
        self.inner.proof.probe_began();
        let sent = Instant::now();
        let deadline = sent + timeout;
        let hedge_at = sent + (timeout / 4).min(PROBE_HEDGE);
        let mut hedged = false;
        let ping = self.ping();
        tokio::pin!(ping);
        loop {
            let next = (Instant::now() + TRAFFIC_CHECK).min(deadline);
            tokio::select! {
                // The pong (or the close) first when both are ready.
                biased;
                result = &mut ping => return result.map(Some),
                () = tokio::time::sleep_until(next) => {
                    if self.inner.last_received() > sent {
                        if hedged {
                            self.inner.proof.probe_heard(began);
                        }
                        return Ok(None);
                    }
                    if Instant::now() >= deadline {
                        self.inner.proof.probe_failed(tokio::time::Instant::now());
                        return Err(LinkError::Timeout);
                    }
                    if !hedged && Instant::now() >= hedge_at && self.input_lane() == LaneState::Ready {
                        hedged = true;
                        self.inner.proof.probe_late();
                        self.inner.ping_lane();
                    }
                }
            }
        }
    }

    /// This link's pings since it opened (sent, answered, waiting) and the round trips measured
    /// since the last call (at most [`PingStats::MAX_SAMPLES`]), which it takes: one reader, the
    /// path report ([`crate::link_stat`]).
    pub fn take_ping_stats(&self) -> PingStats {
        let waiting = self.inner.pings.lock().unwrap_or_else(PoisonError::into_inner).len() as u64;
        let mut stats = self.inner.ping_stats.lock().unwrap_or_else(PoisonError::into_inner);
        PingStats {
            sent: stats.sent,
            answered: stats.answered,
            waiting,
            samples: std::mem::take(&mut stats.samples),
        }
    }

    /// Everything [`crate::bandwidth::Windows`] reads of this link at one moment: totals since
    /// the link opened (atomics and a few short locks), never a per-frame record.
    pub fn bandwidth_reading(&self) -> crate::bandwidth::Reading {
        let (pings_sent, pings_answered) = {
            let stats = self.inner.ping_stats.lock().unwrap_or_else(PoisonError::into_inner);
            (stats.sent, stats.answered)
        };
        let pings_waiting = self.inner.pings.lock().unwrap_or_else(PoisonError::into_inner).len() as u64;
        let (frame_bytes_out, frame_bytes_in, echo_ms, echo_samples) = self.inner.meter.totals();
        crate::bandwidth::Reading {
            at: Instant::now(),
            frame_bytes_out,
            frame_bytes_in,
            wire: self.inner.wire.read(),
            pings_sent,
            pings_answered,
            pings_waiting,
            echo_ms,
            echo_samples,
            lanes: self.lane_stats(),
        }
    }

    /// The person's report of this link at this moment ([`crate::link_report`]): `transport`,
    /// `path`, `peer` and `candidates` come from the dial ([`crate::Connected`]).
    pub fn report(
        &self,
        transport: crate::TransportKind,
        path: crate::LinkPath,
        peer: Option<std::net::IpAddr>,
        candidates: crate::link_report::CandidatePair,
    ) -> crate::link_report::LinkReport {
        let mut report =
            self.inner.meter.report(transport, path, peer, candidates, tokio::time::Instant::now());
        report.proof = self.inner.proof.read(self.inner.meter.best_seconds(), self.repair());
        report
    }

    /// The latest measured round-trip time.
    pub fn rtt(&self) -> watch::Receiver<Option<Duration>> {
        self.inner.rtt.subscribe()
    }

    /// `Some(reason)` once closed.
    pub fn closed_state(&self) -> watch::Receiver<Option<String>> {
        self.inner.closed.subscribe()
    }

    pub fn is_closed(&self) -> bool {
        self.inner.closed_reason().is_some()
    }

    /// How long ago the reader last received any frame (a pong, channel
    /// data, a control frame). Measured where frames arrive, so a channel
    /// whose reader lags its buffer still shows a dead link going quiet.
    pub fn received_ago(&self) -> Duration {
        self.inner.last_received().elapsed()
    }

    /// How long ago the reader last received a frame other than a ping or a
    /// pong. A link whose only frames are keepalives is idle: with Align
    /// Keepalives on, the foreground heartbeat probes it on the beat.
    pub fn traffic_ago(&self) -> Duration {
        self.inner.last_traffic.lock().unwrap_or_else(PoisonError::into_inner).elapsed()
    }

    /// Resolves with the reason once the link is closed.
    pub async fn closed(&self) -> String {
        let mut state = self.inner.closed.subscribe();
        match state.wait_for(Option::is_some).await {
            Ok(reason) => reason.clone().unwrap_or_default(),
            Err(_) => "closed".into(),
        }
    }

    /// Close the link and its transport.
    pub fn close(&self, reason: &str) {
        self.inner.shut(reason);
    }
}

/// Frame header bytes on the wire (channel, type, length), counted with each payload.
const FRAME_OVERHEAD: usize = 9;

/// Counts a frame going out; a data frame on the input lane is a keystroke whose echo is timed.
fn meter_sent(inner: &Inner, stream: usize, frame: &Frame) {
    let now = tokio::time::Instant::now();
    inner.meter.on_sent(frame.payload.len() + FRAME_OVERHEAD, now);
    if frame.kind != FrameType::Data {
        return;
    }
    if stream == INPUT {
        inner.meter.on_input(now);
        inner.proof.on_lane_out(now);
    } else {
        let backed_up = inner.outboxes[MAIN].queued_bytes() >= crate::link_proof::BACKLOG_BYTES;
        inner.proof.on_upload(frame.payload.len() + FRAME_OVERHEAD, backed_up, now);
    }
}

async fn write_loop<W>(inner: Arc<Inner>, stream: usize, mut sink: FramedWrite<W, FrameCodec>)
where
    W: AsyncWrite + Send + Unpin,
{
    let outbox = &inner.outboxes[stream];
    loop {
        // Highest priority first; feed what is queued, flushing every
        // FLUSH_BYTES so the transport sees frames in priority order.
        let frame = match outbox.next().await {
            Next::Frame(frame) => frame,
            Next::Shutdown => {
                let _ = sink.close().await;
                return;
            }
        };
        let mut pending = frame.payload.len();
        // The batch's wire time, feed to flush: what [`crate::bandwidth`] divides its bytes by.
        let began = Instant::now();
        meter_sent(&inner, stream, &frame);
        let mut result = sink.feed(frame).await;
        while result.is_ok() && pending < FLUSH_BYTES {
            match outbox.pop() {
                Some(Next::Frame(frame)) => {
                    pending += frame.payload.len();
                    meter_sent(&inner, stream, &frame);
                    result = sink.feed(frame).await;
                }
                Some(Next::Shutdown) => {
                    let _ = sink.flush().await;
                    let _ = sink.close().await;
                    return;
                }
                None => break,
            }
        }
        let flushed = result.and(sink.flush().await);
        inner.wire.on_write(pending, began.elapsed());
        if let Err(error) = flushed {
            inner.shut(&format!("write failed: {error}"));
            return;
        }
    }
}

/// The keepalive with Align Keepalives on: a ping on every beat of
/// `interval` ([`crate::keepalive::next_beat`]), whether or not the last one
/// was answered, so the link's datagrams keep the beat even while a pong is
/// late. The link closes, as with the unaligned keepalive, only when
/// nothing at all arrived for `timeout` after the oldest ping that no frame
/// has answered since.
async fn aligned_keepalive(link: Link, interval: Duration, timeout: Duration) {
    let mut closed = link.inner.closed.subscribe();
    // When the oldest ping that no inbound frame followed went out.
    let mut unanswered: Option<Instant> = None;
    let mut beat = crate::keepalive::next_beat(Instant::now(), interval);
    loop {
        if unanswered.is_some_and(|sent| link.inner.last_received() >= sent) {
            unanswered = None;
        }
        let deadline = unanswered.map(|sent| link.inner.last_received().max(sent) + timeout);
        tokio::select! {
            _ = closed.wait_for(Option::is_some) => return,
            () = tokio::time::sleep_until(beat) => {
                // The pinger waits one beat for its pong (the RTT it reports);
                // any frame, the pong too, counts as the answer above.
                let pinger = link.clone();
                tokio::spawn(async move {
                    let _ = tokio::time::timeout(interval, pinger.ping()).await;
                });
                unanswered.get_or_insert(beat);
                beat = crate::keepalive::next_beat(beat, interval);
            }
            () = tokio::time::sleep_until(deadline.unwrap_or(beat)), if deadline.is_some() => {
                if let Some(sent) = unanswered
                    && link.inner.last_received() < sent
                    && sent + timeout <= Instant::now()
                {
                    link.inner.shut("keepalive timed out");
                    return;
                }
            }
        }
    }
}

async fn read_loop<R>(
    inner: Arc<Inner>,
    stream: usize,
    mut source: FramedRead<R, FrameCodec>,
    incoming: mpsc::Sender<IncomingChannel>,
) where
    R: AsyncRead + Send + Unpin,
{
    let reason = loop {
        let frame = match source.next().await {
            Some(Ok(frame)) => frame,
            Some(Err(error)) => break format!("read failed: {error}"),
            None => break "peer closed the link".to_owned(),
        };
        inner.received();
        if !matches!(frame.kind, FrameType::Ping | FrameType::Pong) {
            inner.received_traffic();
        }
        let now = tokio::time::Instant::now();
        inner.meter.on_received(frame.payload.len() + FRAME_OVERHEAD, now);
        if stream == MAIN {
            inner.proof.on_main_in(now);
        }
        if frame.kind == FrameType::Data {
            if let Some(counter) = inner.bytes_in.get(stream) {
                counter.fetch_add(frame.payload.len() as u64, Ordering::Relaxed);
            }
            if stream == MAIN {
                inner.meter.on_output(now);
            } else if stream == INPUT {
                inner.proof.on_lane_in(now);
            }
        }
        if stream != MAIN {
            // The peer is heard on the lane: use it.
            inner.lane_of(stream).send_if_modified(|state| {
                let changed = *state == LaneState::Pending;
                if changed {
                    *state = LaneState::Ready;
                }
                changed
            });
        }
        match frame.kind {
            FrameType::Ping => {
                let _ = inner.push(stream, Class::Control, Frame::new(0, FrameType::Pong, frame.payload));
            }
            FrameType::Pong => {
                if let Ok(bytes) = <[u8; 8]>::try_from(&frame.payload[..]) {
                    let nonce = u64::from_be_bytes(bytes);
                    let waiter = inner.pings.lock().unwrap_or_else(PoisonError::into_inner).remove(&nonce);
                    // A pong to a ping of ours counts as answered even when its caller stopped
                    // waiting (a probe that saw other traffic first): it was not lost.
                    if nonce & UNCOUNTED_PING == 0 && nonce < inner.next_nonce.load(Ordering::Relaxed) {
                        inner.ping_stats.lock().unwrap_or_else(PoisonError::into_inner).answered += 1;
                    }
                    if let Some(waiter) = waiter {
                        let _ = waiter.send(Instant::now());
                    }
                }
            }
            FrameType::Open => {
                if !inner.role.peer_owns(frame.channel) || inner.lock_channels().contains_key(&frame.channel)
                {
                    refuse(
                        &inner,
                        stream,
                        frame.channel,
                        "bad_channel",
                        "channel id is not the peer's or in use",
                    );
                    continue;
                }
                let Ok(request) = serde_json::from_slice::<OpenRequest>(&frame.payload) else {
                    refuse(&inner, stream, frame.channel, "bad_request", "open payload is not JSON");
                    continue;
                };
                // Replies go back on the stream the open came on, at the
                // priority of the lane the peer asked for.
                let class = Class::from(request.lane);
                let (tx, rx) = mpsc::channel(CHANNEL_DEPTH);
                let closed = Arc::new(AtomicBool::new(false));
                let inbox = Inbox::new(tx, &inner, stream, frame.channel);
                inner.lock_channels().insert(frame.channel, Route { inbox, closed: Arc::clone(&closed) });
                let channel = Channel::new(frame.channel, stream, class, Arc::clone(&inner), rx, closed);
                let accepted = IncomingChannel {
                    service: request.service,
                    args: request.args,
                    lane: request.lane,
                    channel,
                };
                if incoming.send(accepted).await.is_err() {
                    // Nobody accepts; the channel's drop refuses it.
                }
            }
            FrameType::Data => {
                let inbox = inner.lock_channels().get(&frame.channel).map(|route| route.inbox.clone());
                if let Some(inbox) = inbox {
                    // The reader never waits on one channel's owner (see
                    // `Inbox`), only on a channel holding its whole buffer.
                    // Past the stall budget that channel is closed `overflow`
                    // on both sides and the link goes on.
                    if inbox.owner_gone() {
                        inner.lock_channels().remove(&frame.channel);
                    } else if !inbox.push(ChannelEvent::Data(frame.payload)).await
                        && inner.lock_channels().remove(&frame.channel).is_some()
                    {
                        tracing::warn!(
                            channel = frame.channel,
                            "channel held {CHANNEL_BUFFER_BYTES} bytes for {CHANNEL_STALL:?}; closing it"
                        );
                        refuse(&inner, stream, frame.channel, "overflow", "the channel was not read");
                    }
                }
            }
            FrameType::Close => {
                let info = serde_json::from_slice::<CloseInfo>(&frame.payload)
                    .unwrap_or_else(|_| CloseInfo::new("closed", ""));
                let route = inner.lock_channels().remove(&frame.channel);
                if let Some(route) = route {
                    // The peer is gone from this channel: our sends stop, a
                    // send waiting for room included, and no close goes back.
                    route.closed.store(true, Ordering::Release);
                    for outbox in &inner.outboxes {
                        outbox.drop_channel(frame.channel);
                    }
                    route.inbox.push_now(ChannelEvent::Closed(info));
                }
            }
        }
    };
    inner.shut(&reason);
}

/// Refuse or end `channel` with a `close` frame on `stream`, ahead of data.
fn refuse(inner: &Inner, stream: usize, channel: u32, code: &str, reason: &str) {
    let payload = serde_json::to_vec(&CloseInfo::new(code, reason)).expect("close serializes");
    let _ = inner.push(stream, Class::Control, Frame::new(channel, FrameType::Close, payload));
}

/// Payload byte totals one or more channels add to: what their senders queued
/// for the peer and what their receivers handed to the owner. Opt-in
/// ([`ChannelSender::count_into`], [`ChannelReceiver::count_into`]); a channel
/// without one counts nothing. One relaxed atomic add per chunk, no lock and no
/// allocation, so a meter shared by every channel of a kind costs the same at
/// any rate.
#[derive(Debug, Default)]
pub struct ByteMeter {
    received: AtomicU64,
    sent: AtomicU64,
}

impl ByteMeter {
    /// Payload bytes received so far.
    pub fn received(&self) -> u64 {
        self.received.load(Ordering::Relaxed)
    }

    /// Payload bytes sent so far.
    pub fn sent(&self) -> u64 {
        self.sent.load(Ordering::Relaxed)
    }

    /// Adds `bytes` received (also for traffic that does not ride a channel).
    pub fn add_received(&self, bytes: usize) {
        self.received.fetch_add(bytes as u64, Ordering::Relaxed);
    }

    /// Adds `bytes` sent (also for traffic that does not ride a channel: a media lane's frames).
    pub fn add_sent(&self, bytes: usize) {
        self.sent.fetch_add(bytes as u64, Ordering::Relaxed);
    }
}

/// Sending half of a channel.
pub struct ChannelSender {
    id: u32,
    stream: usize,
    class: Class,
    inner: Arc<Inner>,
    /// Set by our close or drop, or by the peer's close (see [`Route`]).
    closed: Arc<AtomicBool>,
    /// Where queued payload bytes are counted, if anywhere.
    meter: Option<Arc<ByteMeter>>,
}

impl ChannelSender {
    pub fn id(&self) -> u32 {
        self.id
    }

    /// The lane this channel rides.
    pub fn lane(&self) -> Lane {
        match (self.stream, self.class) {
            (CHAT, _) => Lane::Chat,
            (BODY, _) => Lane::Body,
            (LIST, _) => Lane::List,
            (_, Class::Input) => Lane::Input,
            _ => Lane::Bulk,
        }
    }

    /// Whether this channel's frames travel on a stream of its lane's own
    /// (not the main stream).
    pub fn on_own_stream(&self) -> bool {
        self.stream != MAIN
    }

    /// Whether this channel's frames travel on the input lane's own stream
    /// (not the main stream).
    pub fn on_input_stream(&self) -> bool {
        self.stream == INPUT
    }

    /// Counts every payload byte this sender queues from now on into `meter`.
    pub fn count_into(&mut self, meter: Arc<ByteMeter>) {
        self.meter = Some(meter);
    }

    /// Send bytes; writes are split into [`DATA_CHUNK`] frames, and a
    /// channel with [`CHANNEL_QUEUE_BYTES`] already queued waits for room.
    pub async fn send(&self, data: Bytes) -> Result<(), LinkError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(LinkError::ChannelClosed);
        }
        let mut rest = data;
        while !rest.is_empty() {
            let chunk = rest.split_to(rest.len().min(DATA_CHUNK));
            if self.inner.closed_reason().is_some() {
                return Err(self.inner.closed_error());
            }
            let size = chunk.len();
            let frame = Frame::new(self.id, FrameType::Data, chunk);
            match self.inner.outboxes[self.stream].push_data(self.class, frame, &self.closed).await {
                Pushed::Queued => {
                    if let Some(meter) = &self.meter {
                        meter.add_sent(size);
                    }
                }
                Pushed::Shutdown => return Err(self.inner.closed_error()),
                Pushed::ChannelClosed => return Err(LinkError::ChannelClosed),
            }
        }
        Ok(())
    }

    /// Close the channel with `code` and `reason`. Idempotent. The close
    /// follows the channel's queued data.
    pub async fn close(&self, code: &str, reason: &str) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        self.inner.lock_channels().remove(&self.id);
        let payload = serde_json::to_vec(&CloseInfo::new(code, reason)).expect("close serializes");
        let _ = self.inner.push(self.stream, self.class, Frame::new(self.id, FrameType::Close, payload));
        // A send of this channel waiting for room gives up now, not when the link moves again.
        self.inner.outboxes[self.stream].room.notify_waiters();
    }
}

impl Drop for ChannelSender {
    fn drop(&mut self) {
        if !self.closed.swap(true, Ordering::AcqRel) {
            self.inner.lock_channels().remove(&self.id);
            let payload = serde_json::to_vec(&CloseInfo::new("dropped", "")).expect("close serializes");
            let _ = self.inner.push(self.stream, self.class, Frame::new(self.id, FrameType::Close, payload));
        }
    }
}

/// Receiving half of a channel.
pub struct ChannelReceiver {
    rx: mpsc::Receiver<ChannelEvent>,
    done: bool,
    /// Where delivered payload bytes are counted, if anywhere.
    meter: Option<Arc<ByteMeter>>,
}

impl ChannelReceiver {
    /// Counts every payload byte this receiver delivers from now on into `meter`.
    pub fn count_into(&mut self, meter: Arc<ByteMeter>) {
        self.meter = Some(meter);
    }

    /// The next event; `None` after `Closed` was delivered.
    pub async fn recv(&mut self) -> Option<ChannelEvent> {
        if self.done {
            return None;
        }
        match self.rx.recv().await {
            Some(event) => {
                match &event {
                    ChannelEvent::Data(data) => {
                        if let Some(meter) = &self.meter {
                            meter.add_received(data.len());
                        }
                    }
                    ChannelEvent::Closed(_) => self.done = true,
                }
                Some(event)
            }
            None => {
                self.done = true;
                Some(ChannelEvent::Closed(CloseInfo::new("link_closed", "")))
            }
        }
    }
}

/// One multiplexed channel.
pub struct Channel {
    pub sender: ChannelSender,
    pub receiver: ChannelReceiver,
}

impl Channel {
    fn new(
        id: u32,
        stream: usize,
        class: Class,
        inner: Arc<Inner>,
        rx: mpsc::Receiver<ChannelEvent>,
        closed: Arc<AtomicBool>,
    ) -> Self {
        Self {
            sender: ChannelSender { id, stream, class, inner, closed, meter: None },
            receiver: ChannelReceiver { rx, done: false, meter: None },
        }
    }

    pub fn id(&self) -> u32 {
        self.sender.id
    }

    pub fn lane(&self) -> Lane {
        self.sender.lane()
    }

    pub fn split(self) -> (ChannelSender, ChannelReceiver) {
        (self.sender, self.receiver)
    }

    pub async fn send(&self, data: impl Into<Bytes>) -> Result<(), LinkError> {
        self.sender.send(data.into()).await
    }

    pub async fn recv(&mut self) -> Option<ChannelEvent> {
        self.receiver.recv().await
    }

    pub async fn close(&self, code: &str, reason: &str) {
        self.sender.close(code, reason).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pair() -> (Link, Link) {
        let (a, b) = tokio::io::duplex(64 * 1024);
        (
            Link::new(a, Role::Phone, LinkConfig::default(), None),
            Link::new(b, Role::Mac, LinkConfig::default(), None),
        )
    }

    #[tokio::test]
    async fn open_echo_close_and_ping() {
        let (phone, mac) = pair();
        let server = tokio::spawn(async move {
            let mut incoming = mac.accept().await.expect("incoming");
            assert_eq!(incoming.service, "echo");
            assert_eq!(incoming.args["x"], 1);
            assert_eq!(incoming.channel.id() % 2, 1);
            while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                incoming.channel.send(bytes).await.unwrap();
            }
            mac
        });
        let mut channel = phone.open("echo", serde_json::json!({"x": 1})).await.unwrap();
        let big = Bytes::from(vec![7u8; crate::frame::MAX_PAYLOAD * 2 + 3]);
        channel.send(big.clone()).await.unwrap();
        let mut got = Vec::new();
        while got.len() < big.len() {
            match channel.recv().await.unwrap() {
                ChannelEvent::Data(bytes) => got.extend_from_slice(&bytes),
                other => panic!("unexpected {other:?}"),
            }
        }
        assert_eq!(&got[..], &big[..]);
        assert!(phone.ping().await.unwrap() < Duration::from_secs(1));
        channel.close("done", "").await;
        let mac = server.await.unwrap();
        phone.close("bye");
        assert_eq!(mac.closed().await, "peer closed the link");
    }

    /// Closing a channel wakes its own send that waits for queue room: a
    /// cancelled upload over a stalled link must not keep the phone's file open.
    #[tokio::test]
    async fn close_wakes_a_send_waiting_for_room() {
        // The peer never reads, so the channel's queue fills and the send waits.
        let (a, _stalled) = tokio::io::duplex(64 * 1024);
        let phone = Link::new(a, Role::Phone, LinkConfig::default(), None);
        let channel = phone.open("upload", serde_json::json!({})).await.unwrap();
        let sender = Arc::new(channel.sender);
        let sending = tokio::spawn({
            let sender = Arc::clone(&sender);
            async move { sender.send(Bytes::from(vec![0u8; CHANNEL_QUEUE_BYTES * 8])).await }
        });
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert!(!sending.is_finished(), "the send waits for room");

        sender.close("cancelled", "").await;
        let sent = tokio::time::timeout(Duration::from_secs(5), sending)
            .await
            .expect("the close wakes the waiting send")
            .unwrap();
        assert!(matches!(sent, Err(LinkError::ChannelClosed)), "{sent:?}");
        drop(phone);
    }

    /// The peer's close stops our sends: a Mac that refuses an upload before
    /// reading it must not have the phone stream the whole file anyway.
    #[tokio::test]
    async fn the_peers_close_stops_our_sends() {
        let (phone, mac) = pair();
        let server = tokio::spawn(async move {
            let incoming = mac.accept().await.expect("incoming");
            incoming.channel.send(Bytes::from_static(b"refused")).await.unwrap();
            incoming.channel.close("forbidden", "no").await;
            mac
        });
        let mut channel = phone.open("upload", serde_json::json!({})).await.unwrap();
        assert!(matches!(channel.recv().await, Some(ChannelEvent::Data(_))));
        assert!(matches!(channel.recv().await, Some(ChannelEvent::Closed(_))));
        let sent = channel.send(Bytes::from(vec![0u8; 16])).await;
        assert!(matches!(sent, Err(LinkError::ChannelClosed)), "{sent:?}");
        let _mac = server.await.unwrap();
    }

    /// A stream that accepts at most `chunk` bytes every `pause`, like a
    /// slow relay path.
    struct Throttled {
        inner: tokio::io::DuplexStream,
        chunk: usize,
        pause: Duration,
        sleep: Option<std::pin::Pin<Box<tokio::time::Sleep>>>,
    }

    impl AsyncRead for Throttled {
        fn poll_read(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.inner).poll_read(cx, buf)
        }
    }

    impl AsyncWrite for Throttled {
        fn poll_write(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &[u8],
        ) -> std::task::Poll<std::io::Result<usize>> {
            use std::task::Poll;
            if let Some(sleep) = self.sleep.as_mut() {
                if sleep.as_mut().poll(cx).is_pending() {
                    return Poll::Pending;
                }
                self.sleep = None;
            }
            let len = buf.len().min(self.chunk);
            let result = std::pin::Pin::new(&mut self.inner).poll_write(cx, &buf[..len]);
            if matches!(result, Poll::Ready(Ok(_))) {
                let pause = self.pause;
                self.sleep = Some(Box::pin(tokio::time::sleep(pause)));
            }
            result
        }

        fn poll_flush(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.inner).poll_flush(cx)
        }

        fn poll_shutdown(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
        }
    }

    use std::future::Future;

    /// Bytes `link` still has queued for `channel` (all streams).
    fn queued(link: &Link, channel: u32) -> usize {
        link.inner
            .outboxes
            .iter()
            .map(|outbox| {
                let queues = outbox.lock();
                queues.bytes.get(&channel).copied().unwrap_or(0)
                    + queues.bulk.get(&channel).map_or(0, |queue| queue.iter().map(|f| f.payload.len()).sum())
            })
            .sum()
    }

    /// The peer's close drops what the channel still has queued: a terminal the
    /// phone gave up on a slow link (to attach again) left its output backlog in
    /// the Mac's queue, and the next attach shared the link with it until it
    /// drained (T12).
    #[tokio::test]
    async fn the_peers_close_drops_the_channels_queued_data() {
        let (a, b) = tokio::io::duplex(64 * 1024);
        // About 40 KB/s from the Mac: a full channel queue takes over 6 s to drain.
        let b = Throttled { inner: b, chunk: 4 * 1024, pause: Duration::from_millis(100), sleep: None };
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let mac = Link::new(b, Role::Mac, config, None);
        let mut old = phone.open("old", serde_json::json!({})).await.unwrap();
        let mut fresh = phone.open("fresh", serde_json::json!({})).await.unwrap();
        let mut accepted = HashMap::new();
        for _ in 0..2 {
            let incoming = mac.accept().await.expect("incoming");
            accepted.insert(incoming.service.clone(), incoming);
        }
        let old_mac = accepted.remove("old").unwrap();
        let fresh_mac = accepted.remove("fresh").unwrap();
        let old_id = old_mac.channel.id();
        let flood = tokio::spawn(async move {
            while old_mac.channel.send(Bytes::from(vec![b'o'; 16 * 1024])).await.is_ok() {}
        });
        assert!(matches!(old.recv().await, Some(ChannelEvent::Data(_))));
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert!(queued(&mac, old_id) > CHANNEL_QUEUE_BYTES / 2, "the old channel's queue is full");

        old.close("reattach", "").await;
        tokio::time::timeout(Duration::from_secs(5), flood)
            .await
            .expect("the close stops the flood")
            .unwrap();
        let deadline = Instant::now() + Duration::from_millis(500);
        while queued(&mac, old_id) > 0 && Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(queued(&mac, old_id), 0, "the closed channel's backlog still waits to be sent");

        fresh_mac.channel.send(Bytes::from_static(b"fresh")).await.unwrap();
        let got =
            tokio::time::timeout(Duration::from_secs(2), fresh.recv()).await.expect("the new channel's data");
        assert!(matches!(got, Some(ChannelEvent::Data(bytes)) if &bytes[..] == b"fresh"));
    }

    /// A bandwidth reading carries every lane the link has, by the names the timeline's catalog
    /// lists, and its windows keep them.
    #[tokio::test]
    async fn a_bandwidth_reading_names_all_five_lanes() {
        let (a, b) = tokio::io::duplex(64 * 1024);
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let _mac = Link::new(b, Role::Mac, config, None);
        let reading = phone.bandwidth_reading();
        let names: Vec<_> = reading.lanes.iter().map(|stats| stats.lane.name()).collect();
        assert_eq!(names, ["bulk", "input", "chat", "body", "list"]);
        let catalog: serde_json::Value =
            serde_json::from_str(include_str!("../../../../contract/telemetry/timeline_event.json")).unwrap();
        let text = catalog.to_string();
        for name in names {
            assert!(text.contains(&format!("\"{name}\"")), "the catalog lists the {name} lane");
        }
    }

    /// The lanes' counters: what was sent and read, what waits, how long, and how long the
    /// sender was held for room.
    #[tokio::test]
    async fn lane_stats_count_bytes_the_queue_and_the_wait_for_room() {
        let (a, b) = tokio::io::duplex(64 * 1024);
        // About 1.6 MB/s from the phone.
        let a = Throttled { inner: a, chunk: 16 * 1024, pause: Duration::from_millis(10), sleep: None };
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let mac = Link::new(b, Role::Mac, config, None);
        let names: Vec<_> = phone.lane_stats().iter().map(|stats| stats.lane.name()).collect();
        assert_eq!(names, ["bulk", "input", "chat", "body", "list"]);
        let sink = tokio::spawn(async move {
            let mut incoming = mac.accept().await.expect("incoming");
            let mut total = 0;
            while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                total += bytes.len();
                if total >= 2 * 1024 * 1024 {
                    break;
                }
            }
            mac
        });
        let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
        let (sender, _receiver) = channel.split();
        let sending = tokio::spawn(async move {
            for _ in 0..32 {
                sender.send(Bytes::from(vec![1u8; 64 * 1024])).await.unwrap();
            }
        });
        tokio::time::sleep(Duration::from_millis(300)).await;
        let during = phone.lane_stats();
        let bulk = during.first().copied().expect("bulk");
        assert!(bulk.own_stream && bulk.queued_bytes > 0 && bulk.queued_channels == 1, "{bulk:?}");
        assert!(bulk.oldest_queued_ms.is_some(), "{bulk:?}");
        assert!(during.iter().skip(1).all(|stats| !stats.own_stream && stats.bytes_out == 0), "{during:?}");
        sending.await.unwrap();
        let mac = sink.await.unwrap();
        let after = phone.lane_stats().first().copied().expect("bulk");
        assert!(after.bytes_out >= 2 * 1024 * 1024 - 64 * 1024, "{after:?}");
        assert!(after.blocked_ms >= 200, "2 MiB through 1.6 MB/s held its sender: {after:?}");
        let read = mac.lane_stats().first().copied().expect("bulk");
        assert!(read.bytes_in >= 2 * 1024 * 1024, "{read:?}");
        assert_eq!(serde_json::to_value(after).unwrap()["lane"], "bulk");
    }

    /// A ping must not queue behind bulk data: on a slow relay a 10 MiB
    /// echo held the keepalive ping for 20 s and closed the link.
    #[tokio::test]
    async fn ping_overtakes_queued_bulk_data() {
        let (a, b) = tokio::io::duplex(64 * 1024);
        // About 1.6 MB/s from the phone.
        let a = Throttled { inner: a, chunk: 16 * 1024, pause: Duration::from_millis(10), sleep: None };
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let mac = Link::new(b, Role::Mac, config, None);
        let sink = tokio::spawn(async move {
            let mut incoming = mac.accept().await.expect("incoming");
            let mut total = 0;
            while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                total += bytes.len();
            }
            (mac, total)
        });
        let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
        // 4 MiB queued takes about 2.6 s to drain.
        for _ in 0..64 {
            channel.send(Bytes::from(vec![1u8; 64 * 1024])).await.unwrap();
        }
        let started = Instant::now();
        let rtt = phone.ping().await.unwrap();
        assert!(rtt < Duration::from_millis(1500), "ping waited {rtt:?} behind queued data");
        assert!(started.elapsed() < Duration::from_millis(1500));
        drop(channel);
        phone.close("done");
        let _ = sink.await;
    }

    /// A Mac that floods one channel through a slow stream and, meanwhile,
    /// answers on an input channel and a second bulk channel.
    async fn flood_then_measure(lane: bool) -> (Duration, Duration) {
        let (a, b) = tokio::io::duplex(64 * 1024);
        // About 1.6 MB/s from the Mac.
        let b = Throttled { inner: b, chunk: 16 * 1024, pause: Duration::from_millis(10), sleep: None };
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let mac = Link::new(b, Role::Mac, config, None);
        if lane {
            let (la, lb) = tokio::io::duplex(64 * 1024);
            phone.attach_input_lane(la);
            mac.attach_input_lane(lb);
        }
        let mut flood = phone.open("flood", serde_json::json!({})).await.unwrap();
        let mut other = phone.open("other", serde_json::json!({})).await.unwrap();
        let mut input = phone.open_on("input", serde_json::json!({}), Lane::Input).await.unwrap();
        assert_eq!(input.sender.on_input_stream(), lane);
        let server = tokio::spawn(async move {
            let mut channels = HashMap::new();
            for _ in 0..3 {
                let incoming = mac.accept().await.expect("incoming");
                channels.insert(incoming.service.clone(), incoming);
            }
            let flood = channels.remove("flood").unwrap();
            let mut other = channels.remove("other").unwrap();
            let mut input = channels.remove("input").unwrap();
            assert_eq!(input.lane, Lane::Input);
            let flooder = tokio::spawn(async move {
                // 8 MiB: about 5 s through the throttle.
                for _ in 0..128 {
                    if flood.channel.send(Bytes::from(vec![b'y'; 64 * 1024])).await.is_err() {
                        return;
                    }
                }
            });
            // Echo input and the other channel.
            loop {
                tokio::select! {
                    Some(ChannelEvent::Data(bytes)) = input.channel.recv() => { let _ = input.channel.send(bytes).await; }
                    Some(ChannelEvent::Data(bytes)) = other.channel.recv() => { let _ = other.channel.send(bytes).await; }
                    else => break,
                }
            }
            flooder.abort();
            mac
        });
        // Let the flood fill the queues.
        let mut received = 0;
        while received < 512 * 1024 {
            if let Some(ChannelEvent::Data(bytes)) = flood.recv().await {
                received += bytes.len();
            }
        }
        let drain = tokio::spawn(async move { while flood.recv().await.is_some() {} });
        let started = Instant::now();
        input.send(Bytes::from_static(b"k")).await.unwrap();
        assert_eq!(input.recv().await, Some(ChannelEvent::Data(Bytes::from_static(b"k"))));
        let input_echo = started.elapsed();
        let started = Instant::now();
        other.send(Bytes::from_static(b"o")).await.unwrap();
        assert_eq!(other.recv().await, Some(ChannelEvent::Data(Bytes::from_static(b"o"))));
        let other_echo = started.elapsed();
        phone.close("done");
        drain.abort();
        server.abort();
        (input_echo, other_echo)
    }

    /// Head-of-line blocking: an input-lane reply overtakes a flood queued
    /// on the same stream, and another bulk channel waits for at most its
    /// round-robin turn, not for the flood's whole backlog.
    #[tokio::test]
    async fn input_and_other_channels_overtake_a_flood_on_one_stream() {
        let (input, other) = flood_then_measure(false).await;
        eprintln!("one stream: input {input:?}, other {other:?}");
        assert!(input < Duration::from_millis(400), "input echo took {input:?}");
        assert!(other < Duration::from_millis(800), "other channel echo took {other:?}");
    }

    /// With the input lane attached, input does not share the flooded
    /// stream at all.
    #[tokio::test]
    async fn input_lane_stream_bypasses_a_flood() {
        let (input, _) = flood_then_measure(true).await;
        assert!(input < Duration::from_millis(100), "input echo took {input:?}");
    }

    /// A lane only this side attached (the peer's wait ran out) is never
    /// used: input falls back to the main stream instead of vanishing.
    #[tokio::test]
    async fn a_lane_the_peer_never_attached_is_not_used() {
        let (phone, mac) = pair();
        let (la, _lb_unread) = tokio::io::duplex(64 * 1024);
        phone.expect_input_lane();
        phone.attach_input_lane(la);
        assert_eq!(phone.input_lane(), LaneState::Pending);
        let server = tokio::spawn(async move {
            let mut incoming = mac.accept().await.expect("incoming");
            assert_eq!(incoming.lane, Lane::Input);
            while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                incoming.channel.send(bytes).await.unwrap();
            }
        });
        let mut channel = phone.open_on("input", serde_json::json!({}), Lane::Input).await.unwrap();
        assert!(!channel.sender.on_input_stream());
        channel.send(Bytes::from_static(b"k")).await.unwrap();
        assert_eq!(channel.recv().await, Some(ChannelEvent::Data(Bytes::from_static(b"k"))));
        phone.close("done");
        let _ = server.await;
    }

    /// Writes are split into DATA_CHUNK frames.
    #[tokio::test]
    async fn large_writes_are_chunked() {
        let (a, b) = tokio::io::duplex(1024 * 1024);
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let mac = Link::new(b, Role::Mac, config, None);
        let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
        channel.send(Bytes::from(vec![1u8; DATA_CHUNK * 3 + 1])).await.unwrap();
        let mut incoming = mac.accept().await.unwrap();
        let mut sizes = Vec::new();
        while sizes.iter().sum::<usize>() < DATA_CHUNK * 3 + 1 {
            if let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                sizes.push(bytes.len());
            }
        }
        assert_eq!(sizes, vec![DATA_CHUNK, DATA_CHUNK, DATA_CHUNK, 1]);
    }

    /// The `open` frame names the lane only for input; older peers ignore it.
    #[test]
    fn open_request_lane_on_the_wire() {
        let bulk = serde_json::to_value(OpenRequest {
            service: "echo".into(),
            args: serde_json::json!({}),
            lane: Lane::Bulk,
        })
        .unwrap();
        assert!(bulk.get("lane").is_none());
        let input = serde_json::to_value(OpenRequest {
            service: "daemon".into(),
            args: serde_json::json!({}),
            lane: Lane::Input,
        })
        .unwrap();
        assert_eq!(input["lane"], "input");
        let old: OpenRequest = serde_json::from_str(r#"{"service":"daemon"}"#).unwrap();
        assert_eq!(old.lane, Lane::Bulk);
    }

    #[tokio::test]
    async fn a_channel_read_slowly_does_not_delay_the_others() {
        // A god session's backlog applied 1 ms per delta: the owner reads, just
        // slowly. Another channel's reply and the link's pong must not wait
        // behind it (they used to: the reader sat on the full channel).
        let (phone, mac) = pair();
        const BACKLOG: usize = CHANNEL_DEPTH * 4;
        let server = tokio::spawn(async move {
            let backlog = mac.accept().await.expect("backlog");
            let mut echo = mac.accept().await.expect("echo");
            let flooder = tokio::spawn(async move {
                let channel = backlog.channel;
                for _ in 0..BACKLOG {
                    if channel.send(Bytes::from_static(&[7u8; 256])).await.is_err() {
                        break;
                    }
                }
                channel
            });
            while let Some(ChannelEvent::Data(bytes)) = echo.channel.recv().await {
                echo.channel.send(bytes).await.unwrap();
            }
            (mac, flooder.await.unwrap())
        });
        let mut backlog = phone.open("backlog", serde_json::json!({})).await.unwrap();
        let mut echo = phone.open("echo", serde_json::json!({})).await.unwrap();
        let reader = tokio::spawn(async move {
            let mut read = 0usize;
            while read < BACKLOG {
                match backlog.recv().await {
                    Some(ChannelEvent::Data(_)) => {
                        read += 1;
                        tokio::time::sleep(Duration::from_millis(1)).await;
                    }
                    _ => break,
                }
            }
            read
        });
        // Let the backlog fill the slow channel's queue first.
        tokio::time::sleep(Duration::from_millis(300)).await;
        let started = Instant::now();
        echo.send(Bytes::from_static(b"still here")).await.unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(5), echo.recv()).await.expect("echo answered");
        assert!(matches!(reply, Some(ChannelEvent::Data(b)) if &b[..] == b"still here"));
        let echoed = started.elapsed();
        let pong = tokio::time::timeout(Duration::from_secs(5), phone.ping()).await.unwrap().unwrap();
        assert!(echoed < Duration::from_millis(500), "echo behind a slow channel took {echoed:?}");
        assert!(pong < Duration::from_millis(500), "pong behind a slow channel took {pong:?}");
        // Nothing lost or reordered on the slow channel, and it was not closed.
        assert_eq!(reader.await.unwrap(), BACKLOG);
        assert!(!phone.is_closed());
        drop(echo);
        phone.close("done");
        let _ = server.await.unwrap();
    }

    /// A channel its owner never reads (a terminal screen that never got
    /// attached) fills up; the link reader must not stall behind it, or
    /// pings and every other channel stop and the peer's keepalive closes a
    /// healthy link. The stuck channel is closed `overflow` instead.
    #[tokio::test]
    async fn an_unread_channel_does_not_stall_the_link() {
        let (phone, mac) = pair();
        let server = tokio::spawn(async move {
            // The first channel floods; the second echoes.
            let flood = mac.accept().await.expect("flood");
            let mut echo = mac.accept().await.expect("echo");
            let flooder = tokio::spawn(async move {
                let mut channel = flood.channel;
                let mut sent = 0usize;
                while channel.send(Bytes::from_static(&[9u8; 64])).await.is_ok() {
                    sent += 1;
                    if sent > CHANNEL_DEPTH * 4 {
                        break;
                    }
                }
                // The phone closed it once it stalled the reader.
                loop {
                    match channel.recv().await {
                        Some(ChannelEvent::Closed(info)) => return info.code,
                        Some(_) => {}
                        None => return "gone".to_owned(),
                    }
                }
            });
            while let Some(ChannelEvent::Data(bytes)) = echo.channel.recv().await {
                echo.channel.send(bytes).await.unwrap();
            }
            (mac, flooder.await.unwrap())
        });
        let _unread = phone.open("flood", serde_json::json!({})).await.unwrap();
        let mut echo = phone.open("echo", serde_json::json!({})).await.unwrap();
        tokio::time::sleep(CHANNEL_STALL + Duration::from_millis(500)).await;
        echo.send(Bytes::from_static(b"still here")).await.unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(5), echo.recv()).await.expect("echo answered");
        assert!(matches!(reply, Some(ChannelEvent::Data(b)) if &b[..] == b"still here"));
        assert!(tokio::time::timeout(Duration::from_secs(2), phone.ping()).await.unwrap().is_ok());
        assert!(!phone.is_closed());
        drop(echo);
        phone.close("done");
        let (_mac, code) = server.await.unwrap();
        assert_eq!(code, "overflow");
    }

    /// Any inbound frame proves the peer is alive: a link receiving data
    /// stays up even when no pong comes back, and closes once it goes quiet.
    #[tokio::test]
    async fn keepalive_counts_any_inbound_frame() {
        let (a, b) = tokio::io::duplex(1024 * 1024);
        let config = LinkConfig {
            keepalive: Some(Duration::from_millis(50)),
            keepalive_timeout: Duration::from_millis(600),
            aligned: false,
        };
        let phone = Link::new(a, Role::Phone, config, None);
        // A peer that streams data frames and never answers pings.
        let (_read, write) = tokio::io::split(b);
        let mut peer = FramedWrite::new(write, FrameCodec);
        let started = Instant::now();
        while started.elapsed() < Duration::from_millis(1200) {
            peer.send(Frame::new(2, FrameType::Data, vec![0u8; 16])).await.unwrap();
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        assert!(
            !phone.is_closed(),
            "closed while data was arriving: {:?}",
            phone.closed_state().borrow().clone()
        );
        let reason =
            tokio::time::timeout(Duration::from_secs(2), phone.closed()).await.expect("closes once quiet");
        assert_eq!(reason, "keepalive timed out");
    }

    /// Records when the phone writes to its stream (each write is a tunnel
    /// datagram's worth of link bytes).
    struct WriteTap {
        inner: tokio::io::DuplexStream,
        writes: Arc<Mutex<Vec<Instant>>>,
    }

    impl AsyncRead for WriteTap {
        fn poll_read(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.inner).poll_read(cx, buf)
        }
    }

    impl AsyncWrite for WriteTap {
        fn poll_write(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &[u8],
        ) -> std::task::Poll<std::io::Result<usize>> {
            self.writes.lock().unwrap().push(Instant::now());
            std::pin::Pin::new(&mut self.inner).poll_write(cx, buf)
        }

        fn poll_flush(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.inner).poll_flush(cx)
        }

        fn poll_shutdown(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
        }
    }

    /// The instants an idle phone link writes in one virtual minute.
    async fn idle_minute_writes(config: LinkConfig) -> Vec<Instant> {
        let (a, b) = tokio::io::duplex(1024 * 1024);
        let writes = Arc::new(Mutex::new(Vec::new()));
        let phone = Link::new(WriteTap { inner: a, writes: Arc::clone(&writes) }, Role::Phone, config, None);
        let mac = Link::new(b, Role::Mac, LinkConfig { keepalive: None, ..LinkConfig::default() }, None);
        tokio::time::sleep(Duration::from_secs(60)).await;
        assert!(!phone.is_closed(), "{:?}", phone.closed_state().borrow().clone());
        assert!(phone.traffic_ago() >= Duration::from_secs(60), "pings and pongs are not traffic");
        // Taken before closing: the close frame is not a keepalive.
        let mut taken = writes.lock().unwrap().clone();
        taken.dedup();
        phone.close("done");
        mac.close("done");
        taken
    }

    /// Off: a ping 15 s after the last pong, as before. On: a ping on every
    /// 10 s beat of the shared keepalive grid, and nothing in between.
    #[tokio::test(start_paused = true)]
    async fn an_aligned_keepalive_pings_on_every_beat_and_nowhere_else() {
        let today = idle_minute_writes(LinkConfig::default()).await;
        assert!((3..=4).contains(&today.len()), "15 s keepalive over 60 s: {}", today.len());
        let start = Instant::now();
        let aligned = idle_minute_writes(LinkConfig::aligned()).await;
        assert!(
            (5..=6).contains(&aligned.len()),
            "{:?}",
            aligned.iter().map(|at| at.duration_since(start)).collect::<Vec<_>>()
        );
        // On the beat, within the timer wheel's 1 ms resolution.
        for at in &aligned {
            let beat = crate::keepalive::next_beat(*at - Duration::from_millis(1), crate::keepalive::BEAT);
            assert!(
                beat <= *at && at.duration_since(beat) < Duration::from_millis(1),
                "{at:?} is not on {beat:?}"
            );
        }
    }

    /// Aligned, a peer that stops answering still closes the link 20 s
    /// after the first unanswered ping.
    #[tokio::test(start_paused = true)]
    async fn an_aligned_keepalive_still_closes_a_silent_link() {
        let (a, b) = tokio::io::duplex(1024 * 1024);
        let phone = Link::new(a, Role::Phone, LinkConfig::aligned(), None);
        // A peer that reads nothing and sends nothing.
        let _peer = b;
        let opened = Instant::now();
        let reason = tokio::time::timeout(Duration::from_secs(60), phone.closed()).await.expect("closes");
        assert_eq!(reason, "keepalive timed out");
        let after = opened.elapsed();
        assert!(after <= Duration::from_secs(30) + Duration::from_millis(1), "closed after {after:?}");
        assert!(after >= Duration::from_secs(20), "closed after {after:?}");
    }

    /// The app's probes (its 15 s heartbeat, a foreground, a presence change)
    /// ask whether the link is alive. A pong stuck behind a full transmit
    /// queue on a slow relay is not a dead link: any frame from the peer
    /// after the probe went out proves it alive, as for the link's own
    /// keepalive. Only silence fails it. (Live, 2026-10-23: the phone closed
    /// links whose tunnel was delivering, "peer closed the link" 22 to 24 s
    /// after link up, with no WireGuard handshake timeout on the Mac.)
    #[tokio::test]
    async fn a_probe_counts_any_inbound_frame_and_fails_only_on_silence() {
        let (a, b) = tokio::io::duplex(1024 * 1024);
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config, None);
        // A peer that streams data and never answers pings.
        let (_read, write) = tokio::io::split(b);
        let mut peer = FramedWrite::new(write, FrameCodec);
        let streaming = tokio::spawn(async move {
            for _ in 0..20 {
                if peer.send(Frame::new(2, FrameType::Data, vec![0u8; 16])).await.is_err() {
                    return peer;
                }
                tokio::time::sleep(Duration::from_millis(40)).await;
            }
            peer
        });
        let alive = phone.probe(Duration::from_millis(400)).await;
        assert!(matches!(alive, Ok(None)), "data arrived, yet the probe said {alive:?}");
        let _peer = streaming.await.unwrap();
        // Now silent: the probe fails at its timeout.
        let silent = phone.probe(Duration::from_millis(300)).await;
        assert!(matches!(silent, Err(LinkError::Timeout)), "{silent:?}");
        // A peer that answers pings: the round trip.
        let (phone, _mac) = pair();
        assert!(matches!(phone.probe(Duration::from_secs(2)).await, Ok(Some(_))));
    }

    /// A phone that uploads through a stream about as slow as a relay under
    /// loss recovery, to a Mac that only reads. Returns the probe's result,
    /// how long it took and how many pings the phone sent for it.
    async fn probe_behind_an_upload(lane: bool) -> (Result<Option<Duration>, LinkError>, Duration, u64) {
        let (a, b) = tokio::io::duplex(64 * 1024);
        // About 10 kB/s from the phone: the 64 KiB the writer already handed
        // to the stream takes 6 s, and the ping is behind it.
        let a = Throttled { inner: a, chunk: 1024, pause: Duration::from_millis(100), sleep: None };
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let mac = Link::new(b, Role::Mac, config, None);
        if lane {
            let (la, lb) = tokio::io::duplex(64 * 1024);
            phone.attach_input_lane(la);
            mac.attach_input_lane(lb);
            let mut state = phone.inner.lane.subscribe();
            state.wait_for(|state| *state == LaneState::Ready).await.unwrap();
        }
        let sink = tokio::spawn(async move {
            let mut incoming = mac.accept().await.expect("incoming");
            while let Some(ChannelEvent::Data(_)) = incoming.channel.recv().await {}
            mac
        });
        let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
        for _ in 0..3 {
            channel.send(Bytes::from(vec![1u8; 64 * 1024])).await.unwrap();
        }
        // The writer has taken its first batch.
        tokio::time::sleep(Duration::from_millis(300)).await;
        let before = phone.take_ping_stats().sent;
        let started = Instant::now();
        let alive = phone.probe(Duration::from_secs(2)).await;
        let took = started.elapsed();
        let pings = phone.take_ping_stats().sent - before;
        phone.close("done");
        sink.abort();
        (alive, took, pings)
    }

    /// The app's 2 s probe during an upload: the ping waits behind what the
    /// main stream already holds and the Mac has nothing to send back, so
    /// the phone redialed a link that was delivering (2026-12-06, a relayed
    /// upload: "the upload ended early"). With the input lane the probe asks
    /// there too once the pong is late, and that pong proves the link alive.
    /// A pong that is on time gets no second ping.
    #[tokio::test(start_paused = true)]
    async fn a_probe_behind_an_upload_asks_on_the_input_lane() {
        let (alive, took, pings) = probe_behind_an_upload(true).await;
        assert!(matches!(alive, Ok(None)), "the lane answered, yet the probe said {alive:?}");
        assert!(took < Duration::from_millis(700), "the probe took {took:?}");
        assert_eq!(pings, 2, "the main stream's ping and the lane's");
        // No lane (an older Mac): the bound the probe had before.
        let (silent, took, pings) = probe_behind_an_upload(false).await;
        assert!(matches!(silent, Err(LinkError::Timeout)), "{silent:?}");
        assert!(took >= Duration::from_secs(2), "{took:?}");
        assert_eq!(pings, 1);
        // An idle link with a lane: the pong is on time, one ping.
        let (phone, mac) = pair();
        let (la, lb) = tokio::io::duplex(64 * 1024);
        phone.attach_input_lane(la);
        mac.attach_input_lane(lb);
        let mut state = phone.inner.lane.subscribe();
        state.wait_for(|state| *state == LaneState::Ready).await.unwrap();
        let before = phone.take_ping_stats().sent;
        assert!(matches!(phone.probe(Duration::from_secs(2)).await, Ok(Some(_))));
        assert_eq!(phone.take_ping_stats().sent - before, 1);
    }

    /// The probe counters the app takes ([`crate::link_proof`]): the same two runs as the
    /// test above. With a lane the probe was late, asked there, and the lane answered while the
    /// main stream had delivered nothing; with none it heard nothing.
    #[tokio::test(start_paused = true)]
    async fn the_proof_counts_a_probe_the_lane_answered_and_one_that_failed() {
        use crate::link_proof::ProbeCounts;
        async fn run(lane: bool) -> ProbeCounts {
            let (a, b) = tokio::io::duplex(64 * 1024);
            let a = Throttled { inner: a, chunk: 1024, pause: Duration::from_millis(100), sleep: None };
            let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
            let phone = Link::new(a, Role::Phone, config.clone(), None);
            let mac = Link::new(b, Role::Mac, config, None);
            if lane {
                let (la, lb) = tokio::io::duplex(64 * 1024);
                phone.attach_input_lane(la);
                mac.attach_input_lane(lb);
                let mut state = phone.inner.lane.subscribe();
                state.wait_for(|state| *state == LaneState::Ready).await.unwrap();
            }
            let sink = tokio::spawn(async move {
                let mut incoming = mac.accept().await.expect("incoming");
                while let Some(ChannelEvent::Data(_)) = incoming.channel.recv().await {}
                mac
            });
            let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
            for _ in 0..3 {
                channel.send(Bytes::from(vec![1u8; 64 * 1024])).await.unwrap();
            }
            tokio::time::sleep(Duration::from_millis(300)).await;
            let _ = phone.probe(Duration::from_secs(2)).await;
            let probes = phone.take_proof().probes;
            phone.close("done");
            sink.abort();
            probes
        }
        assert_eq!(run(true).await, ProbeCounts::of(1, 1, 1, 0));
        assert_eq!(run(false).await, ProbeCounts::of(1, 0, 0, 1));
        // An idle link: a probe on time is only begun.
        let (phone, _mac) = pair();
        assert!(matches!(phone.probe(Duration::from_secs(2)).await, Ok(Some(_))));
        assert_eq!(phone.take_proof().probes, ProbeCounts::of(1, 0, 0, 0));
    }

    /// The proof task's pings are not the link's: its ping counts, losses and round trips keep
    /// the meaning they had before anything else timed the stream.
    #[tokio::test]
    async fn a_proof_ping_is_not_counted_with_the_links_own() {
        let (phone, _mac) = pair();
        phone.ping().await.unwrap();
        let before = phone.take_ping_stats();
        assert_eq!((before.sent, before.answered, before.samples.len()), (1, 1, 1));
        let shown = *phone.rtt().borrow();
        phone.proof_ping().await.unwrap();
        // The pong is counted (or not) by the reader before the waiter wakes.
        let after = phone.take_ping_stats();
        assert_eq!((after.sent, after.answered, after.waiting), (1, 1, 0));
        assert!(after.samples.is_empty(), "no round trip of the link's own");
        assert_eq!(*phone.rtt().borrow(), shown, "the shown round trip is the link's own ping");
        phone.ping().await.unwrap();
        let last = phone.take_ping_stats();
        assert_eq!((last.sent, last.answered, last.samples.len()), (2, 2, 1));
    }

    /// An upload through a slow stream: the proof has the time the stream wrote with its outbox
    /// backed up and the bytes it took then (their ratio is the stream's rate, about 10 kB/s
    /// here), a ping of the link's own that started during it counts as a busy round trip, and
    /// the close says a transfer was in flight.
    #[tokio::test(start_paused = true)]
    async fn the_proof_times_an_upload_the_stream_holds_back_and_its_close() {
        let (a, b) = tokio::io::duplex(8 * 1024);
        let a = Throttled { inner: a, chunk: 1024, pause: Duration::from_millis(100), sleep: None };
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let mac = Link::new(b, Role::Mac, config, None);
        let sink = tokio::spawn(async move {
            let mut incoming = mac.accept().await.expect("incoming");
            while let Some(ChannelEvent::Data(_)) = incoming.channel.recv().await {}
            mac
        });
        assert!(!phone.carrying());
        let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
        let sender = tokio::spawn(async move {
            for _ in 0..8 {
                if channel.send(Bytes::from(vec![1u8; 64 * 1024])).await.is_err() {
                    break;
                }
            }
            channel
        });
        tokio::time::sleep(Duration::from_secs(20)).await;
        assert!(phone.carrying());
        let rtt = tokio::time::timeout(Duration::from_secs(60), phone.ping()).await.unwrap().unwrap();
        let window = phone.take_proof();
        // The link's own ping counts too while the stream is busy: an answered one as its round
        // trip, one slower than the busy bound as given up.
        let rtt = u32::try_from(rtt.as_millis()).unwrap();
        if rtt < 30_000 {
            assert_eq!((window.busy_rtt, window.busy_given_up), (vec![rtt], 0));
        } else {
            assert_eq!((window.busy_rtt, window.busy_given_up), (vec![], 1));
        }
        assert!(window.upload_busy >= Duration::from_secs(10), "{:?}", window.upload_busy);
        let rate = window.upload_bytes as f64 / window.upload_busy.as_secs_f64();
        assert!((8_000.0..=12_000.0).contains(&rate), "{rate} bytes a second through a 10 kB/s stream");
        assert!(window.peak_up >= 16 * 1024, "the best second took a frame: {}", window.peak_up);
        assert_eq!(window.close, None);
        phone.close("closed by the app");
        let close = phone.take_proof().close.expect("closed");
        assert!(close.busy, "the outbox still held the upload");
        assert!(!close.after_probe);
        assert_eq!(phone.take_proof().close, None, "said once");
        sender.abort();
        sink.abort();
    }

    /// A key's frame on the input lane and the Mac's reply there: the lane's round trip. The
    /// reply also arrives while the main stream is quiet, so it is not read as an echo there.
    #[tokio::test]
    async fn the_proof_times_the_lanes_round_trip() {
        let (phone, mac) = pair();
        let (la, lb) = tokio::io::duplex(64 * 1024);
        phone.attach_input_lane(la);
        mac.attach_input_lane(lb);
        let mut input = phone.open_on("input", serde_json::json!({}), Lane::Input).await.unwrap();
        assert!(input.sender.on_input_stream());
        let server = tokio::spawn(async move {
            let mut incoming = mac.accept().await.expect("incoming");
            while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                let _ = incoming.channel.send(bytes).await;
            }
            mac
        });
        for key in [b"a", b"b", b"c"] {
            input.send(Bytes::from_static(key)).await.unwrap();
            assert!(matches!(input.recv().await, Some(ChannelEvent::Data(_))));
        }
        let report = phone.report(
            crate::TransportKind::WireGuard,
            crate::LinkPath::Direct,
            None,
            crate::link_report::CandidatePair::default(),
        );
        assert_eq!(report.proof.ack.samples, 3);
        assert_eq!(report.proof.repair, None, "no tunnel under this link");
        phone.close("done");
        server.abort();
    }

    #[tokio::test]
    async fn bad_channel_parity_is_refused() {
        let (phone, mac) = pair();
        // The Mac opening an odd id is a protocol error: simulate by having
        // the phone side receive an Open for its own parity.
        let frame = Frame::new(3, FrameType::Open, br#"{"service":"echo"}"#.to_vec());
        mac.inner.push(MAIN, Class::Control, frame).unwrap();
        // The phone answers with close on channel 3; the Mac has no such
        // channel so it is ignored. The link stays up.
        assert!(phone.ping().await.is_ok());
        assert!(!mac.is_closed());
    }
}
