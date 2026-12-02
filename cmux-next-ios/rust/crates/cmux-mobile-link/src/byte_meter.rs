//! Bytes the link moves, per stream, direction and path cost: the phone's
//! data counter. Every frame a [`crate::Link`] writes or reads is counted
//! here (header plus payload, so what the link puts on its transport before
//! WireGuard or DTLS overhead), split by the stream its channel carries
//! ([`Stream`]) and by whether the device's path is expensive (cellular or a
//! hotspot, `NWPath.isExpensive`) when the frame moved. Frames a reliable
//! link replays after a reconnect are also counted on their own
//! ([`Snapshot::replay_out`]), so a reconnect loop shows up as a number.
//!
//! Measures only: nothing here changes what the link sends.
//!
//! Process-wide: one phone runs links to several Macs, and the question is
//! "how much data did cmux use", not per link. Totals since launch plus the
//! last full minute's bytes ([`Snapshot::last_minute`]) for a bytes/min rate.

use std::sync::Mutex;
use std::sync::PoisonError;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use serde::Serialize;

use crate::frame::{Frame, FrameType};

/// What a channel carries, from the service it was opened to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Stream {
    /// Terminals: `daemon`, `terminal`, `shell`, `surface`, keys, frames.
    Terminal,
    /// Agent chat: `acpmux`, `chief`.
    Chat,
    /// Mac screen and video streams: `screen`, `stream`.
    Screen,
    /// Remote browser: `browser`, `localhost`, `tabs`.
    Browser,
    /// Files: `upload`, `file`, `file-preview`.
    Files,
    /// Pings and pongs.
    Keepalive,
    /// Channel 0: hello, ack, bye, and anything else not on a channel.
    Control,
    /// Every other service.
    Other,
}

impl Stream {
    pub const ALL: [Stream; 8] = [
        Stream::Terminal,
        Stream::Chat,
        Stream::Screen,
        Stream::Browser,
        Stream::Files,
        Stream::Keepalive,
        Stream::Control,
        Stream::Other,
    ];

    fn index(self) -> usize {
        self as usize
    }

    pub fn name(self) -> &'static str {
        match self {
            Stream::Terminal => "terminal",
            Stream::Chat => "chat",
            Stream::Screen => "screen",
            Stream::Browser => "browser",
            Stream::Files => "files",
            Stream::Keepalive => "keepalive",
            Stream::Control => "control",
            Stream::Other => "other",
        }
    }

    /// The stream of a channel opened to `service`.
    pub fn of_service(service: &str) -> Stream {
        match service {
            "daemon" | "terminal" | "shell" | "surface" | "keys" | "input" | "phone-frames" => {
                Stream::Terminal
            }
            "acpmux" | "chief" => Stream::Chat,
            "screen" | "stream" => Stream::Screen,
            "browser" | "localhost" | "tabs" => Stream::Browser,
            "upload" | "file" | "file-preview" => Stream::Files,
            _ => Stream::Other,
        }
    }
}

/// Which way a frame went.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    In,
    Out,
}

/// Bytes in and out.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
pub struct InOut {
    pub bytes_in: u64,
    pub bytes_out: u64,
}

impl InOut {
    fn add(&mut self, direction: Direction, bytes: u64) {
        match direction {
            Direction::In => self.bytes_in += bytes,
            Direction::Out => self.bytes_out += bytes,
        }
    }

    pub fn total(&self) -> u64 {
        self.bytes_in + self.bytes_out
    }
}

/// One stream's counts.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
pub struct StreamCount {
    /// While the path was expensive (cellular, hotspot).
    pub expensive: InOut,
    /// Every other path (Wi-Fi, wired, unknown).
    pub other: InOut,
}

impl StreamCount {
    pub fn total(&self) -> u64 {
        self.expensive.total() + self.other.total()
    }
}

/// What the meter has counted.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct Snapshot {
    /// Since launch (or the last [`reset`]), in [`Stream::ALL`] order.
    pub totals: Vec<(Stream, StreamCount)>,
    /// The last full minute, in [`Stream::ALL`] order: bytes per minute.
    pub last_minute: Vec<(Stream, StreamCount)>,
    /// Bytes a reliable link replayed after a reconnect (already in `totals`).
    pub replay_out: u64,
    /// The path is expensive now.
    pub expensive_now: bool,
}

impl Snapshot {
    /// One log line: `bytes total=… cell=… /min=… | terminal 1.2M (cell 0.3M) …`.
    pub fn summary(&self) -> String {
        let sum =
            |counts: &[(Stream, StreamCount)]| counts.iter().map(|(_, count)| count.total()).sum::<u64>();
        let cell = self.totals.iter().map(|(_, count)| count.expensive.total()).sum::<u64>();
        let mut line = format!(
            "bytes total={} cell={} last_min={} replay={} expensive_now={}",
            human(sum(&self.totals)),
            human(cell),
            human(sum(&self.last_minute)),
            human(self.replay_out),
            self.expensive_now,
        );
        for ((stream, total), (_, minute)) in self.totals.iter().zip(&self.last_minute) {
            if total.total() == 0 {
                continue;
            }
            line.push_str(&format!(
                " | {} {} (cell {}, /min {})",
                stream.name(),
                human(total.total()),
                human(total.expensive.total()),
                human(minute.total()),
            ));
        }
        line
    }
}

fn human(bytes: u64) -> String {
    const K: f64 = 1024.0;
    let b = bytes as f64;
    if b < K {
        format!("{bytes}B")
    } else if b < K * K {
        format!("{:.1}K", b / K)
    } else if b < K * K * K {
        format!("{:.1}M", b / K / K)
    } else {
        format!("{:.2}G", b / K / K / K)
    }
}

const MINUTE: Duration = Duration::from_secs(60);

#[derive(Debug)]
struct State {
    totals: [StreamCount; 8],
    /// The minute in progress.
    current: [StreamCount; 8],
    /// The last full minute.
    previous: [StreamCount; 8],
    minute_start: Instant,
    replay_out: u64,
}

impl State {
    fn new(now: Instant) -> Self {
        State {
            totals: Default::default(),
            current: Default::default(),
            previous: Default::default(),
            minute_start: now,
            replay_out: 0,
        }
    }

    /// Rolls the minute window forward to `now`.
    fn roll(&mut self, now: Instant) {
        let elapsed = now.saturating_duration_since(self.minute_start);
        if elapsed < MINUTE {
            return;
        }
        // A gap of two minutes or more had a silent full minute before now.
        self.previous = if elapsed < MINUTE * 2 { self.current } else { Default::default() };
        self.current = Default::default();
        let whole = (elapsed.as_secs() / MINUTE.as_secs()) as u32;
        self.minute_start += MINUTE * whole;
    }

    fn record(&mut self, now: Instant, stream: Stream, direction: Direction, expensive: bool, bytes: u64) {
        self.roll(now);
        for counts in [&mut self.totals, &mut self.current] {
            let count = &mut counts[stream.index()];
            if expensive {
                count.expensive.add(direction, bytes);
            } else {
                count.other.add(direction, bytes);
            }
        }
    }

    fn snapshot(&mut self, now: Instant, expensive_now: bool) -> Snapshot {
        self.roll(now);
        let pair = |counts: &[StreamCount; 8]| {
            Stream::ALL.iter().map(|stream| (*stream, counts[stream.index()])).collect()
        };
        Snapshot {
            totals: pair(&self.totals),
            last_minute: pair(&self.previous),
            replay_out: self.replay_out,
            expensive_now,
        }
    }
}

/// A byte meter. [`global`] is the process's; tests make their own.
#[derive(Debug)]
pub struct Meter {
    state: Mutex<State>,
    expensive: AtomicBool,
}

impl Default for Meter {
    fn default() -> Self {
        Self::new()
    }
}

impl Meter {
    pub fn new() -> Self {
        Meter { state: Mutex::new(State::new(Instant::now())), expensive: AtomicBool::new(false) }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The device's path is (or stopped being) expensive: what the app's
    /// `NWPathMonitor` says. Bytes counted from now on go to that side.
    pub fn set_expensive(&self, expensive: bool) {
        self.expensive.store(expensive, Ordering::Relaxed);
    }

    pub fn expensive(&self) -> bool {
        self.expensive.load(Ordering::Relaxed)
    }

    pub fn record(&self, stream: Stream, direction: Direction, bytes: u64) {
        self.record_at(Instant::now(), stream, direction, bytes);
    }

    fn record_at(&self, now: Instant, stream: Stream, direction: Direction, bytes: u64) {
        let expensive = self.expensive();
        self.lock().record(now, stream, direction, expensive, bytes);
    }

    /// A reliable link replayed `bytes` after a reconnect (counted in its
    /// stream too, when the writer sends the frames).
    pub fn record_replay(&self, bytes: u64) {
        self.lock().replay_out += bytes;
    }

    pub fn snapshot(&self) -> Snapshot {
        self.snapshot_at(Instant::now())
    }

    fn snapshot_at(&self, now: Instant) -> Snapshot {
        let expensive = self.expensive();
        self.lock().snapshot(now, expensive)
    }

    /// Starts counting from zero (a user's "Reset" in Diagnostics).
    pub fn reset(&self) {
        *self.lock() = State::new(Instant::now());
    }
}

/// The process's meter.
pub fn global() -> &'static Meter {
    static METER: std::sync::OnceLock<Meter> = std::sync::OnceLock::new();
    METER.get_or_init(Meter::new)
}

/// Starts counting from zero on the process's meter.
pub fn reset() {
    global().reset();
}

/// Bytes `frame` takes on the link's transport (header plus payload).
pub fn frame_bytes(frame: &Frame) -> u64 {
    9 + frame.payload.len() as u64
}

/// The stream a frame on a link belongs to, given the stream of its channel
/// (`None`: a channel the meter has not seen open).
pub fn stream_of(frame: &Frame, channel_stream: Option<Stream>) -> Stream {
    match frame.kind {
        FrameType::Ping | FrameType::Pong => Stream::Keepalive,
        _ if frame.channel == 0 => Stream::Control,
        _ => channel_stream.unwrap_or(Stream::Other),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bytes::Bytes;

    #[test]
    fn services_map_to_streams() {
        assert_eq!(Stream::of_service("daemon"), Stream::Terminal);
        assert_eq!(Stream::of_service("acpmux"), Stream::Chat);
        assert_eq!(Stream::of_service("screen"), Stream::Screen);
        assert_eq!(Stream::of_service("browser"), Stream::Browser);
        assert_eq!(Stream::of_service("upload"), Stream::Files);
        assert_eq!(Stream::of_service("echo"), Stream::Other);
    }

    #[test]
    fn frames_classify_keepalive_and_control_first() {
        let ping = Frame::new(5, FrameType::Ping, Bytes::from_static(b"12345678"));
        assert_eq!(stream_of(&ping, Some(Stream::Screen)), Stream::Keepalive);
        let hello = Frame::new(0, FrameType::Hello, Bytes::new());
        assert_eq!(stream_of(&hello, None), Stream::Control);
        let data = Frame::new(3, FrameType::Data, Bytes::from_static(b"abc"));
        assert_eq!(stream_of(&data, Some(Stream::Terminal)), Stream::Terminal);
        assert_eq!(stream_of(&data, None), Stream::Other);
        assert_eq!(frame_bytes(&data), 12);
    }

    #[test]
    fn counts_split_by_path_cost_and_roll_by_minute() {
        let meter = Meter::new();
        let start = meter.lock().minute_start;
        meter.record_at(start, Stream::Screen, Direction::In, 1000);
        meter.set_expensive(true);
        meter.record_at(start + Duration::from_secs(10), Stream::Screen, Direction::In, 500);
        meter.record_at(start + Duration::from_secs(20), Stream::Terminal, Direction::Out, 7);
        meter.record_replay(42);

        // Inside the first minute: totals, no full minute yet.
        let snap = meter.snapshot_at(start + Duration::from_secs(30));
        let screen = snap.totals[Stream::Screen.index()].1;
        assert_eq!(screen.other.bytes_in, 1000);
        assert_eq!(screen.expensive.bytes_in, 500);
        assert_eq!(snap.totals[Stream::Terminal.index()].1.expensive.bytes_out, 7);
        assert_eq!(snap.last_minute.iter().map(|(_, c)| c.total()).sum::<u64>(), 0);
        assert_eq!(snap.replay_out, 42);
        assert!(snap.expensive_now);

        // The next minute: the first is the last full minute.
        let snap = meter.snapshot_at(start + Duration::from_secs(70));
        assert_eq!(snap.last_minute[Stream::Screen.index()].1.total(), 1500);
        assert_eq!(snap.last_minute[Stream::Terminal.index()].1.total(), 7);

        // Two silent minutes later: the last full minute moved nothing.
        let snap = meter.snapshot_at(start + Duration::from_secs(200));
        assert_eq!(snap.last_minute.iter().map(|(_, c)| c.total()).sum::<u64>(), 0);
        assert_eq!(snap.totals[Stream::Screen.index()].1.total(), 1500);

        let line = snap.summary();
        assert!(line.starts_with("bytes total=1.5K cell=507B"), "{line}");
        assert!(line.contains("| screen 1.5K (cell 500B"), "{line}");

        meter.reset();
        assert_eq!(meter.snapshot().totals.iter().map(|(_, c)| c.total()).sum::<u64>(), 0);
    }
}
