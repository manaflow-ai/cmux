//! What a TURN allocation sends next.
//!
//! A TURN allocation over TCP or TLS (PROTOCOL.md "WireGuard over TURN")
//! carries WireGuard datagrams on one ordered stream, so it can be offered
//! far more than it can send: until a route is confirmed every datagram,
//! video included, also goes through TURN. The writer therefore takes, in
//! strict priority:
//!
//! 1. control: handshake messages and keepalives (they confirm and keep
//!    the route);
//! 2. input: what the tunnel's pacer sends as interactive (keystrokes, TCP
//!    ACKs, small requests, and terminal output at a terminal's pace,
//!    full-size segments included, so a keystroke can wait behind a few
//!    such segments);
//! 3. bulk (large transfers) and media (video): they share what is left by
//!    bytes, whichever sent fewer bytes goes next, so neither starves the
//!    other.
//!
//! Classes are bounded by bytes. Past its bound a class drops its oldest
//! datagram: what they carry (TCP in the tunnel, the media lane's RTP with
//! its own resends) already copes with loss, while a stale datagram only
//! delays the fresh ones behind it. Media older than [`MEDIA_MAX_AGE`] is
//! dropped too: a late video packet is worthless. A UDP allocation uses the
//! same queue; its writer rarely waits, so the queue stays empty.

use std::collections::VecDeque;
use std::net::SocketAddr;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use bytes::Bytes;
use tokio::sync::Notify;
use tokio::time::Instant;

/// How a WireGuard datagram is queued toward a TURN server (highest first).
/// The tunnel names the class of what its pacer sends; otherwise
/// [`send_class`] infers it from the datagram's outer shape, its type and
/// length.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum SendClass {
    /// Handshake messages, keepalives.
    Control,
    /// Small data datagrams: keystrokes, TCP ACKs, small requests.
    Input,
    /// Bulk data (large output, files), or full-size data of no known class.
    /// Shares the stream with [`SendClass::Media`] by bytes; both drop.
    Bulk,
    /// Media datagrams (the media lane's RTP: browser and screen video).
    Media,
}

impl SendClass {
    /// The Braid class of what this class carries (RFD 0164 B5). Handshakes and
    /// keepalives are reliable control; media is latest-wins state.
    pub const fn braid_class(self) -> cmux_braid_class::Class {
        use cmux_braid_class::Class;
        match self {
            Self::Control => Class::Ordered,
            Self::Input => Class::Input,
            Self::Bulk => Class::Bulk,
            Self::Media => Class::State,
        }
    }
}

/// Encrypted data datagrams up to this size are [`SendClass::Input`]: a
/// TCP segment with a few hundred bytes of payload, or a pure ACK.
pub const INPUT_MAX: usize = 400;

/// The class of a WireGuard datagram by its shape.
pub fn send_class(datagram: &[u8]) -> SendClass {
    use cmux_transport::classify::WG_DATA_MIN_LEN;
    use cmux_transport::{DatagramClass, classify};
    match classify(datagram) {
        DatagramClass::WireGuardData if datagram.len() > INPUT_MAX => SendClass::Bulk,
        DatagramClass::WireGuardData if datagram.len() > WG_DATA_MIN_LEN => SendClass::Input,
        _ => SendClass::Control,
    }
}

/// Bytes each class may hold. Control datagrams are small (a 148-byte
/// initiation); input is about 200 keystroke datagrams; bulk is about 200
/// full-size datagrams, a fifth of a second of a 10 Mbit/s stream: more
/// only adds latency.
pub(crate) const CONTROL_BYTES: usize = 16 * 1024;
pub(crate) const INPUT_BYTES: usize = 64 * 1024;
pub(crate) const BULK_BYTES: usize = 256 * 1024;
pub(crate) const MEDIA_BYTES: usize = 256 * 1024;
/// Media queued longer than this is dropped (the tunnel's own pacer drops
/// media after 50 ms; a stream allocation adds its own backlog).
pub(crate) const MEDIA_MAX_AGE: Duration = Duration::from_millis(250);

/// One datagram for the TURN server to send on to `to`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Queued {
    pub datagram: Bytes,
    pub to: SocketAddr,
}

#[derive(Default)]
struct Class {
    items: VecDeque<(Instant, Queued)>,
    bytes: usize,
    dropped: u64,
}

impl Class {
    /// Queue `item`, then drop the oldest items while the class is past
    /// `limit` (a single item larger than `limit` is still kept).
    fn push(&mut self, item: Queued, limit: usize) {
        self.bytes += item.datagram.len();
        self.items.push_back((Instant::now(), item));
        while self.bytes > limit && self.items.len() > 1 {
            let (_, oldest) = self.items.pop_front().expect("more than one item");
            self.bytes -= oldest.datagram.len();
            self.dropped += 1;
        }
    }

    fn pop(&mut self) -> Option<Queued> {
        let (_, item) = self.items.pop_front()?;
        self.bytes -= item.datagram.len();
        Some(item)
    }

    /// Drop items queued longer than `max_age`, oldest first.
    fn expire(&mut self, max_age: Duration) {
        let now = Instant::now();
        while let Some((queued_at, item)) = self.items.front()
            && now.saturating_duration_since(*queued_at) > max_age
        {
            self.bytes -= item.datagram.len();
            self.items.pop_front();
            self.dropped += 1;
        }
    }
}

#[derive(Default)]
struct Queues {
    classes: [Class; 4],
    /// Bytes bulk sent minus bytes media sent while both had items queued.
    bulk_lead: i64,
    closed: bool,
}

impl Queues {
    /// Bulk or media, whichever sent fewer bytes while both waited.
    fn pop_bulk_or_media(&mut self) -> Option<Queued> {
        let (bulk, media) = (index(SendClass::Bulk), index(SendClass::Media));
        self.classes[media].expire(MEDIA_MAX_AGE);
        let both = !self.classes[bulk].items.is_empty() && !self.classes[media].items.is_empty();
        let from =
            if self.classes[media].items.is_empty() || (both && self.bulk_lead <= 0) { bulk } else { media };
        let item = self.classes[from].pop()?;
        if both {
            let len = item.datagram.len() as i64;
            self.bulk_lead += if from == bulk { len } else { -len };
        } else {
            self.bulk_lead = 0;
        }
        Some(item)
    }

    fn pop(&mut self) -> Option<Queued> {
        self.classes[..2].iter_mut().find_map(Class::pop).or_else(|| self.pop_bulk_or_media())
    }
}

fn index(class: SendClass) -> usize {
    match class {
        SendClass::Control => 0,
        SendClass::Input => 1,
        SendClass::Bulk => 2,
        SendClass::Media => 3,
    }
}

fn limit(class: SendClass) -> usize {
    match class {
        SendClass::Control => CONTROL_BYTES,
        SendClass::Input => INPUT_BYTES,
        SendClass::Bulk => BULK_BYTES,
        SendClass::Media => MEDIA_BYTES,
    }
}

/// The outgoing side of one TURN allocation.
#[derive(Default)]
pub(crate) struct ClassQueue {
    queues: Mutex<Queues>,
    ready: Notify,
}

impl ClassQueue {
    fn lock(&self) -> std::sync::MutexGuard<'_, Queues> {
        self.queues.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Queue `item` in `class`; `false` once the queue is closed.
    pub(crate) fn push(&self, item: Queued, class: SendClass) -> bool {
        {
            let mut queues = self.lock();
            if queues.closed {
                return false;
            }
            queues.classes[index(class)].push(item, limit(class));
        }
        self.ready.notify_one();
        true
    }

    /// The next datagram by priority, waiting for one; `None` once closed.
    pub(crate) async fn next(&self) -> Option<Queued> {
        loop {
            let ready = self.ready.notified();
            {
                let mut queues = self.lock();
                if queues.closed {
                    return None;
                }
                if let Some(item) = queues.pop() {
                    return Some(item);
                }
            }
            ready.await;
        }
    }

    /// The next datagram by priority if one is queued now, without waiting
    /// (a writer packing what is ready into one relay frame); `None` when
    /// nothing is queued or the queue is closed.
    pub(crate) fn try_next(&self) -> Option<Queued> {
        let mut queues = self.lock();
        if queues.closed {
            return None;
        }
        queues.pop()
    }

    /// Drop what is queued and refuse more.
    pub(crate) fn close(&self) {
        {
            let mut queues = self.lock();
            queues.closed = true;
            for class in &mut queues.classes {
                class.items.clear();
                class.bytes = 0;
            }
        }
        self.ready.notify_waiters();
        self.ready.notify_one();
    }

    /// Datagrams of `class` dropped so far.
    #[allow(dead_code)]
    pub(crate) fn dropped(&self, class: SendClass) -> u64 {
        self.lock().classes[index(class)].dropped
    }

    /// Bytes of `class` waiting.
    #[cfg(test)]
    pub(crate) fn queued_bytes(&self, class: SendClass) -> usize {
        self.lock().classes[index(class)].bytes
    }
}

#[cfg(test)]
#[path = "class_queue_tests.rs"]
mod tests;
