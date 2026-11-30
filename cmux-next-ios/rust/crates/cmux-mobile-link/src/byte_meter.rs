//! Where the phone's link bytes go: a process-wide count of the bytes each channel's service
//! (`acpmux`, `daemon`, a terminal stream, `_link.park`, ...) sends and receives on the link,
//! split by carriage (stream frames, datagrams, media RTP) and by whether the device was on a
//! cellular path when the bytes moved ([`crate::dial::wireguard::cellular_path`]).
//!
//! Why: Leo saw ~40 GB of the app's cellular data in a month, and nothing on the phone said
//! which stream spent it. [`report`] is a short text table the app's Copy Logs appends, so a
//! report from a real phone attributes its bytes instead of guessing (video, terminal, chat
//! sync, keepalives, a reconnect replay).
//!
//! What is counted: link frame bytes as the codec writes and reads them (the 9-byte header plus
//! payload; a held frame's deflated size), every link datagram (liveness, class, screen and
//! their copies), and media RTP (header plus payload). Below that, transport overhead
//! (WireGuard, DTLS/SCTP, UDP/IP) is not counted here: the table's total is a floor of what the
//! OS charges. Services are named by the channel's `open` request; channel 0 is `_control`; a
//! channel whose open this side never saw (a resumed carrier) is `_unknown`.
//!
//! Cost: one short mutex per frame and per datagram; at most [`MAX_KEYS`] rows.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Instant;

use crate::frame::FrameType;

/// The most rows the table keeps; later services count under `_other`.
pub const MAX_KEYS: usize = 256;
/// Frame header bytes on the wire (`u32 length | u32 channel | u8 type`).
const FRAME_HEADER: u64 = 9;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Dir {
    /// Phone to Mac (or whichever side this process is).
    Sent,
    Received,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Carry {
    Stream,
    Datagram,
    Media,
}

impl Carry {
    fn name(self) -> &'static str {
        match self {
            Self::Stream => "stream",
            Self::Datagram => "dgram",
            Self::Media => "media",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
struct Key {
    service: Arc<str>,
    carry: Carry,
    cellular: bool,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Count {
    pub sent_bytes: u64,
    pub sent_frames: u64,
    pub received_bytes: u64,
    pub received_frames: u64,
}

impl Count {
    fn add(&mut self, dir: Dir, bytes: u64) {
        match dir {
            Dir::Sent => {
                self.sent_bytes += bytes;
                self.sent_frames += 1;
            }
            Dir::Received => {
                self.received_bytes += bytes;
                self.received_frames += 1;
            }
        }
    }

    pub fn bytes(&self) -> u64 {
        self.sent_bytes + self.received_bytes
    }
}

struct Table {
    since: Instant,
    rows: BTreeMap<Key, Count>,
}

static TABLE: Mutex<Option<Table>> = Mutex::new(None);

fn cellular() -> bool {
    crate::dial::wireguard::cellular_path()
}

/// Count `bytes` for `service`, on whatever path the device is on now.
pub fn record(service: &Arc<str>, carry: Carry, dir: Dir, bytes: u64) {
    record_on(service, carry, dir, bytes, cellular());
}

fn record_on(service: &Arc<str>, carry: Carry, dir: Dir, bytes: u64, cellular: bool) {
    let mut table = TABLE.lock().unwrap_or_else(PoisonError::into_inner);
    let table = table.get_or_insert_with(|| Table { since: Instant::now(), rows: BTreeMap::new() });
    let mut key = Key { service: Arc::clone(service), carry, cellular };
    if !table.rows.contains_key(&key) && table.rows.len() >= MAX_KEYS {
        key.service = Arc::from("_other");
    }
    table.rows.entry(key).or_default().add(dir, bytes);
}

/// One row of [`snapshot`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Row {
    pub service: String,
    pub carry: &'static str,
    pub cellular: bool,
    pub count: Count,
}

/// Every row, largest first, and the seconds the table has been counting.
pub fn snapshot() -> (Vec<Row>, u64) {
    let table = TABLE.lock().unwrap_or_else(PoisonError::into_inner);
    let Some(table) = table.as_ref() else { return (Vec::new(), 0) };
    let mut rows: Vec<Row> = table
        .rows
        .iter()
        .map(|(key, count)| Row {
            service: key.service.to_string(),
            carry: key.carry.name(),
            cellular: key.cellular,
            count: *count,
        })
        .collect();
    rows.sort_by(|a, b| b.count.bytes().cmp(&a.count.bytes()).then_with(|| a.service.cmp(&b.service)));
    (rows, table.since.elapsed().as_secs())
}

/// Start counting again from zero (a measurement run's start).
pub fn reset() {
    *TABLE.lock().unwrap_or_else(PoisonError::into_inner) = None;
}

fn human(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    let b = bytes as f64;
    if b >= KB * KB * KB {
        format!("{:.2} GB", b / (KB * KB * KB))
    } else if b >= KB * KB {
        format!("{:.1} MB", b / (KB * KB))
    } else if b >= KB {
        format!("{:.1} KB", b / KB)
    } else {
        format!("{bytes} B")
    }
}

/// The table as text for Copy Logs: totals by path, then one line per row.
pub fn report() -> String {
    let (rows, secs) = snapshot();
    let mut out =
        format!("Link bytes by stream (since {secs} s ago; frames+datagrams+RTP, no transport overhead):\n");
    if rows.is_empty() {
        out.push_str("(none)\n");
        return out;
    }
    for cellular in [true, false] {
        let (sent, received) = rows
            .iter()
            .filter(|row| row.cellular == cellular)
            .fold((0, 0), |(s, r), row| (s + row.count.sent_bytes, r + row.count.received_bytes));
        out.push_str(&format!(
            "  {}: sent {} received {}\n",
            if cellular { "cellular" } else { "other" },
            human(sent),
            human(received)
        ));
    }
    for row in &rows {
        out.push_str(&format!(
            "  {:<9} {:<6} {:<28} up {:>10} ({} msgs)  down {:>10} ({} msgs)\n",
            if row.cellular { "cellular" } else { "other" },
            row.carry,
            row.service,
            human(row.count.sent_bytes),
            row.count.sent_frames,
            human(row.count.received_bytes),
            row.count.received_frames,
        ));
    }
    out
}

/// One link's channel names: frames carry only a channel number, so the meter learns each
/// channel's service from its `open` and forgets it at `close`.
pub(crate) struct ChannelNames {
    names: Mutex<HashMap<u32, Arc<str>>>,
    control: Arc<str>,
    unknown: Arc<str>,
    datagram: Arc<str>,
}

impl ChannelNames {
    pub(crate) fn new() -> Self {
        Self {
            names: Mutex::new(HashMap::new()),
            control: Arc::from("_control"),
            unknown: Arc::from("_unknown"),
            datagram: Arc::from("_liveness"),
        }
    }

    fn name(&self, channel: u32) -> Arc<str> {
        if channel == 0 {
            return Arc::clone(&self.control);
        }
        let names = self.names.lock().unwrap_or_else(PoisonError::into_inner);
        names.get(&channel).cloned().unwrap_or_else(|| Arc::clone(&self.unknown))
    }

    /// One frame through the codec, in either direction.
    pub(crate) fn frame(&self, dir: Dir, channel: u32, kind: FrameType, payload: &[u8]) {
        let (inner_kind, inner_payload) = match kind {
            // `u64 seq | u8 inner type | inner payload`
            FrameType::Seq if payload.len() >= 9 => (FrameType::from_u8(payload[8]), &payload[9..]),
            _ => (Some(kind), payload),
        };
        if inner_kind == Some(FrameType::Open) && channel != 0 {
            let service = serde_json::from_slice::<OpenName>(inner_payload)
                .map(|open| open.service)
                .unwrap_or_else(|_| "_open?".to_owned());
            self.names.lock().unwrap_or_else(PoisonError::into_inner).insert(channel, Arc::from(service));
        }
        let service = self.name(channel);
        record(&service, Carry::Stream, dir, FRAME_HEADER + payload.len() as u64);
        if inner_kind == Some(FrameType::Close) {
            self.names.lock().unwrap_or_else(PoisonError::into_inner).remove(&channel);
        }
    }

    /// A reliable link's replay of `channel`'s unacknowledged frames onto a new carrier: counted
    /// as `<service>+replay`, so reconnect resends show apart from live traffic.
    pub(crate) fn replayed(&self, channel: u32, payload: &[u8]) {
        let service: Arc<str> = Arc::from(format!("{}+replay", self.name(channel)));
        record(&service, Carry::Stream, Dir::Sent, FRAME_HEADER + payload.len() as u64);
    }

    /// One datagram for `channel` (a class or screen datagram), or a liveness one (`None`).
    pub(crate) fn datagram(&self, dir: Dir, channel: Option<u32>, bytes: usize) {
        let service = channel.map_or_else(|| Arc::clone(&self.datagram), |channel| self.name(channel));
        record(&service, Carry::Datagram, dir, bytes as u64);
    }
}

#[derive(serde::Deserialize)]
struct OpenName {
    service: String,
}

/// Media RTP bytes (screen share and browser video), counted where packets enter or leave the
/// media lane.
pub fn media(dir: Dir, bytes: usize) {
    static VIDEO: std::sync::OnceLock<Arc<str>> = std::sync::OnceLock::new();
    record(VIDEO.get_or_init(|| Arc::from("_media.video")), Carry::Media, dir, bytes as u64);
}

#[cfg(test)]
mod tests {
    use super::*;

    // One test: the table is process-wide, and tests in this module run in parallel.
    #[test]
    fn names_channels_from_open_and_splits_by_path() {
        let names = ChannelNames::new();
        let open = br#"{"service":"meter-test-acpmux","args":{}}"#;
        names.frame(Dir::Sent, 5, FrameType::Open, open);
        names.frame(Dir::Received, 5, FrameType::Data, &[0; 100]);
        let mut seq = 7u64.to_be_bytes().to_vec();
        seq.push(FrameType::Data as u8);
        seq.extend([0; 50]);
        names.frame(Dir::Received, 5, FrameType::Seq, &seq);
        names.datagram(Dir::Sent, Some(5), 40);
        names.frame(Dir::Sent, 5, FrameType::Close, b"{}");
        names.frame(Dir::Received, 5, FrameType::Data, &[0; 10]);
        record_on(&Arc::from("meter-test-cell"), Carry::Stream, Dir::Received, 1000, true);

        let (rows, _) = snapshot();
        let stream = rows.iter().find(|r| r.service == "meter-test-acpmux" && r.carry == "stream").unwrap();
        assert_eq!(stream.count.sent_bytes, (9 + open.len() as u64) + (9 + 2));
        assert_eq!(stream.count.received_bytes, (9 + 100) + (9 + 59));
        assert_eq!(stream.count.received_frames, 2);
        let dgram = rows.iter().find(|r| r.service == "meter-test-acpmux" && r.carry == "dgram").unwrap();
        assert_eq!(dgram.count.sent_bytes, 40);
        // After close the channel is unnamed.
        assert!(rows.iter().any(|r| r.service == "_unknown" && r.count.received_bytes >= 19));
        let cell = rows.iter().find(|r| r.service == "meter-test-cell").unwrap();
        assert!(cell.cellular);
        let text = report();
        assert!(text.contains("meter-test-acpmux"), "{text}");
        assert!(text.contains("cellular: sent"), "{text}");
    }
}
