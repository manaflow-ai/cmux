//! The phone's journal of its links (`link-events`, `link-events-v1`).
//!
//! A drop seen from the Mac says only that the phone went quiet: whether the app left the
//! screen, iOS paused the process, the network changed or the phone chose to dial again is
//! known only on the phone. The phone keeps the last [`KEEP`] of those moments here, each a
//! timestamp, a kind ([`Kind`]) and a short detail (a close reason, which carries the OS
//! error and its errno; a path; how long the process was paused), never content or keys.
//! On the phone the journal survives a relaunch, in the app's own Application Support folder.
//!
//! On each new link ([`follow`]) the phone hands the lines the Mac has not had to the Mac's
//! `link-events` service: one data frame per line ([`Line`]), then `{"done":true}`. The Mac
//! writes each one into its phone-service log beside its own `link down` lines and answers
//! `{"logged":N}`; only then are they marked sent. A Mac without the service refuses the
//! channel (`unknown_service`) and the lines wait for one that has it.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::link::{ChannelEvent, Link};

/// The Mac's service that takes the journal.
pub const SERVICE: &str = crate::names::HostService::LinkEvents.as_str();
/// The `version` capability that says a Mac takes [`SERVICE`].
pub const CAPABILITY: &str = crate::names::LINK_EVENTS;
/// Lines kept on the phone.
pub const KEEP: usize = 300;
/// Longest detail kept (characters).
pub const MAX_DETAIL: usize = 240;
/// The journal's file in the app's Application Support folder.
pub const FILE_NAME: &str = "link-events.json";
/// How long the hand-over may take before the lines wait for the next link.
const DELIVER_TIMEOUT: Duration = Duration::from_secs(20);
/// The pause watch's tick, and the wall-clock gap past which a tick counts as a pause.
const PAUSE_TICK: Duration = Duration::from_secs(2);
const PAUSE_AFTER: Duration = Duration::from_secs(10);

/// What happened. The wire name is the snake-case variant name.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    /// The app process started (a relaunch after iOS ended it shows here).
    Launch,
    /// The app went to the background (a screen lock does too).
    Background,
    /// The app came back to the foreground.
    Foreground,
    /// The screen locked (iOS made protected data unavailable): tells a lock from leaving the app.
    ScreenLocked,
    /// The screen unlocked (protected data available again).
    ScreenUnlocked,
    /// The process did not run for a while (iOS suspended it, or the phone slept): the detail
    /// says how long.
    Paused,
    /// The network path changed (iOS `NWPathMonitor`).
    Path,
    /// The phone started a dial to a Mac.
    Dial,
    /// A dial failed: the detail is its error.
    DialFailed,
    /// A link came up: session, transport and path.
    LinkUp,
    /// A link ended: session, the reason (an I/O error carries its errno) and how long the Mac
    /// had been quiet.
    LinkClosed,
}

/// One journal line, as stored and as sent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Line {
    /// Increases by one per line, across relaunches.
    pub seq: u64,
    /// Epoch milliseconds on the phone's clock.
    pub at_ms: u64,
    pub kind: Kind,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub detail: String,
}

/// A detail as kept: control characters become spaces, at most [`MAX_DETAIL`] characters.
pub fn clean_detail(detail: &str) -> String {
    let cleaned: String =
        detail.chars().map(|c| if c.is_control() { ' ' } else { c }).take(MAX_DETAIL).collect();
    cleaned.trim().to_owned()
}

/// The first 8 characters of a session id: enough to match the Mac's `link down` line.
pub fn short_session(session_id: &str) -> &str {
    session_id.char_indices().nth(8).map_or(session_id, |(at, _)| &session_id[..at])
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct Stored {
    #[serde(default)]
    sent_through: u64,
    #[serde(default)]
    lines: Vec<Line>,
}

/// The journal: the last [`KEEP`] lines and how far the Mac has had them.
#[derive(Debug, Default)]
pub struct Journal {
    lines: VecDeque<Line>,
    sent_through: u64,
    file: Option<PathBuf>,
}

impl Journal {
    /// Add a line at `at_ms`; returns its `seq`.
    pub fn record(&mut self, at_ms: u64, kind: Kind, detail: &str) -> u64 {
        let seq = self.lines.back().map_or(self.sent_through, |line| line.seq) + 1;
        self.lines.push_back(Line { seq, at_ms, kind, detail: clean_detail(detail) });
        while self.lines.len() > KEEP {
            self.lines.pop_front();
        }
        self.save();
        seq
    }

    /// The lines the Mac has not had, oldest first.
    pub fn pending(&self) -> Vec<Line> {
        self.lines.iter().filter(|line| line.seq > self.sent_through).cloned().collect()
    }

    /// The Mac has had every line up to `seq`.
    pub fn mark_sent(&mut self, seq: u64) {
        if seq > self.sent_through {
            self.sent_through = seq;
            self.save();
        }
    }

    /// Keep the journal in `file`, taking the lines it already holds (a journal that does not
    /// parse is started again).
    pub fn set_file(&mut self, file: PathBuf) {
        let stored = std::fs::read(&file)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Stored>(&bytes).ok())
            .unwrap_or_default();
        let mut lines: VecDeque<Line> = stored.lines.into();
        // Lines recorded before the file was named (this launch's first) follow the stored ones.
        let mut next = lines.back().map_or(stored.sent_through, |line| line.seq).max(stored.sent_through);
        for mut line in self.lines.drain(..) {
            next += 1;
            line.seq = next;
            lines.push_back(line);
        }
        while lines.len() > KEEP {
            lines.pop_front();
        }
        self.lines = lines;
        self.sent_through = stored.sent_through;
        self.file = Some(file);
        self.save();
    }

    fn save(&self) {
        let Some(file) = &self.file else { return };
        let stored = Stored { sent_through: self.sent_through, lines: self.lines.iter().cloned().collect() };
        let Ok(bytes) = serde_json::to_vec(&stored) else { return };
        let temp = file.with_extension("json.tmp");
        if std::fs::write(&temp, bytes).is_ok() {
            let _ = std::fs::rename(&temp, file);
        }
    }
}

/// The process's journal. On the phone (iOS) it lives in the app's own Application Support
/// folder, so a relaunch keeps it and no other build sees it; elsewhere (tests, a Mac) it is
/// this process's only. Its first use records the launch and starts the pause watch.
static JOURNAL: LazyLock<Mutex<Journal>> = LazyLock::new(|| {
    let mut journal = Journal::default();
    if let Some(dir) = app_support_dir() {
        let _ = std::fs::create_dir_all(&dir);
        journal.set_file(dir.join(FILE_NAME));
    }
    journal.record(now_ms(), Kind::Launch, "");
    if cfg!(target_os = "ios") {
        let _ = std::thread::Builder::new().name("link-journal-pause".into()).spawn(watch_pauses);
    }
    Mutex::new(journal)
});

/// The app container's Application Support folder on iOS (`HOME` is the container there).
fn app_support_dir() -> Option<PathBuf> {
    if !cfg!(target_os = "ios") {
        return None;
    }
    let home = std::env::var_os("HOME")?;
    Some(Path::new(&home).join("Library").join("Application Support"))
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// Record `kind` now in the process's journal.
pub fn record(kind: Kind, detail: &str) {
    JOURNAL.lock().unwrap_or_else(PoisonError::into_inner).record(now_ms(), kind, detail);
}

/// A wall-clock gap between ticks longer than [`PAUSE_AFTER`], or `None`.
pub fn pause_between(before_ms: u64, after_ms: u64) -> Option<Duration> {
    let gap = Duration::from_millis(after_ms.saturating_sub(before_ms));
    (gap >= PAUSE_AFTER).then_some(gap)
}

/// A suspended process runs no thread: a tick that wakes long after it slept says how long
/// the process was held.
fn watch_pauses() {
    let mut last = now_ms();
    loop {
        std::thread::sleep(PAUSE_TICK);
        let now = now_ms();
        if let Some(gap) = pause_between(last, now) {
            record(Kind::Paused, &format!("{} s", gap.as_secs()));
        }
        last = now;
    }
}

/// A link came up: record it, hand the journal to the Mac, and record how it ends.
pub fn follow(link: Link, session_id: &str, detail: &str) {
    let session = short_session(session_id).to_owned();
    record(Kind::LinkUp, &format!("{session} {detail}"));
    tokio::spawn(async move {
        // A parked link must not be woken: any frame ends the Mac's park. Only the app hands
        // the journal over: a test's or a tool's link carries no extra channel.
        if cfg!(target_os = "ios") && !link.is_parked() {
            let _ = tokio::time::timeout(DELIVER_TIMEOUT, deliver(&link)).await;
        }
        let reason = link.closed().await;
        let quiet_ms = link.received_ago().as_millis();
        record(Kind::LinkClosed, &format!("{session} quiet_ms={quiet_ms} {reason}"));
    });
}

/// How many lines the Mac has not had.
pub fn pending_count() -> usize {
    JOURNAL.lock().unwrap_or_else(PoisonError::into_inner).pending().len()
}

/// Send the lines the Mac has not had; returns how many it logged.
pub async fn deliver(link: &Link) -> Result<usize, crate::link::LinkError> {
    let pending = JOURNAL.lock().unwrap_or_else(PoisonError::into_inner).pending();
    let Some(last) = pending.last().map(|line| line.seq) else { return Ok(0) };
    let mut channel = link.open(SERVICE, serde_json::json!({})).await?;
    for line in &pending {
        let Ok(bytes) = serde_json::to_vec(line) else { continue };
        channel.send(bytes).await?;
    }
    channel.send(br#"{"done":true}"#.to_vec()).await?;
    let logged = match channel.recv().await {
        Some(ChannelEvent::Data(bytes)) => serde_json::from_slice::<serde_json::Value>(&bytes)
            .ok()
            .and_then(|reply| reply.get("logged").and_then(serde_json::Value::as_u64)),
        _ => None,
    };
    channel.close("eof", "").await;
    let Some(logged) = logged else { return Ok(0) };
    JOURNAL.lock().unwrap_or_else(PoisonError::into_inner).mark_sent(last);
    Ok(usize::try_from(logged).unwrap_or(usize::MAX))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("link-journal-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn keeps_the_last_lines_and_what_the_mac_has_had() {
        let mut journal = Journal::default();
        for at in 0..(KEEP as u64 + 20) {
            journal.record(at, Kind::Path, "wifi");
        }
        let pending = journal.pending();
        assert_eq!(pending.len(), KEEP);
        assert_eq!(pending[0].seq, 21);
        journal.mark_sent(pending[9].seq);
        assert_eq!(journal.pending().len(), KEEP - 10);
        // An older answer does not take lines back.
        journal.mark_sent(3);
        assert_eq!(journal.pending().len(), KEEP - 10);
    }

    #[test]
    fn a_relaunch_keeps_the_lines_and_the_cursor() {
        let dir = temp_dir("relaunch");
        let file = dir.join(FILE_NAME);
        let mut first = Journal::default();
        first.set_file(file.clone());
        first.record(1, Kind::LinkUp, "abcd1234 WireGuard Direct");
        let closed = first.record(
            2,
            Kind::LinkClosed,
            "abcd1234 quiet_ms=60000 read failed: Connection reset by peer (os error 54)",
        );
        first.mark_sent(closed);
        first.record(3, Kind::Background, "");
        // The next process records its launch before it knows the file.
        let mut second = Journal::default();
        second.record(4, Kind::Launch, "");
        second.set_file(file);
        let pending = second.pending();
        assert_eq!(
            pending.iter().map(|line| line.kind).collect::<Vec<_>>(),
            [Kind::Background, Kind::Launch]
        );
        assert_eq!(pending.iter().map(|line| line.seq).collect::<Vec<_>>(), [3, 4]);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_detail_is_one_short_line() {
        assert_eq!(clean_detail("read failed:\nreset\t(os error 54) "), "read failed: reset (os error 54)");
        assert_eq!(clean_detail(&"x".repeat(1000)).chars().count(), MAX_DETAIL);
        assert_eq!(short_session("a7274e1234567890"), "a7274e12");
        assert_eq!(short_session("abc"), "abc");
    }

    #[test]
    fn a_long_gap_between_ticks_is_a_pause() {
        assert_eq!(pause_between(1_000, 3_000), None);
        assert_eq!(pause_between(1_000, 61_000), Some(Duration::from_secs(60)));
        // A clock stepped back is no pause.
        assert_eq!(pause_between(61_000, 1_000), None);
    }

    #[test]
    fn a_line_on_the_wire_is_snake_case_without_an_empty_detail() {
        let line = Line { seq: 7, at_ms: 9, kind: Kind::LinkClosed, detail: String::new() };
        assert_eq!(serde_json::to_string(&line).unwrap(), r#"{"seq":7,"at_ms":9,"kind":"link_closed"}"#);
        let line: Line =
            serde_json::from_str(r#"{"seq":1,"at_ms":2,"kind":"dial_failed","detail":"x"}"#).unwrap();
        assert_eq!(line.kind, Kind::DialFailed);
    }
}
