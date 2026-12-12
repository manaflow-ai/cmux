//! What one machine's connect was made of, from the dial's own record: how long the dial was held
//! waiting for the machine's daemon, and how long the link itself took.
//!
//! A start's `connect` step ends when the link is up, so it holds two things that are not the same
//! (Leo, 2026-12-01, on a start whose link step read 76 s: "the p95s are also partially on our side"):
//! the wait for a machine that is not up yet, and the link. That start's dial tried 7 times; each
//! try was held about 10 s by the relay because the machine's daemon had not registered, and the
//! one that connected spent 0.6 s on its ticket, relay, handshake and mux stream. Read as one
//! number, the wait was blamed on the link.
//!
//! Every attempt already appends its steps to the connect log ([`super::contract::phases_line`]):
//! `parked_ms` is the hold (the relay keeps the connect until the machine's daemon registers), and
//! `ticket_ms`, `relay_ms`, `handshake_ms` and `mux_ms` are the link. [`of`] adds them up over one
//! machine's attempts, to the first that connected.

use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::Path;

use serde_json::{Value, json};

use super::connect_stats::parse_line;

/// One machine's connect, added up over its attempts ([`of`]).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Split {
    /// The dials tried, the one that connected included.
    pub attempts: u64,
    /// The time the relay held those dials because the machine's daemon had not registered.
    pub machine_wait_ms: u64,
    /// The time those dials spent on the link itself: ticket, relay, handshake and mux stream.
    pub link_ms: u64,
    /// The handshake and mux stream of the dial that connected: the link's last part, after the
    /// machine's daemon answered. None when no dial connected.
    pub joined_ms: Option<u64>,
}

impl Split {
    /// `{attempts, machine_wait_ms, link_ms, connected}`.
    pub(crate) fn json(&self) -> Value {
        json!({
            "attempts": self.attempts,
            "machine_wait_ms": self.machine_wait_ms,
            "link_ms": self.link_ms,
            "connected": self.joined_ms.is_some(),
        })
    }
}

/// The split of `machine`'s connect and reconnect attempts in `log`, up to the first that
/// connected (later ones are another connect). None when the log holds none of them.
pub(crate) fn of(log: &str, machine: &str) -> Option<Split> {
    let mut split = Split::default();
    for attempt in log.lines().filter_map(parse_line) {
        if attempt.machine != machine || attempt.phase == "stream" {
            continue;
        }
        let [ticket, relay, parked, handshake, mux, _] = attempt.ms;
        split.attempts += 1;
        split.machine_wait_ms = split.machine_wait_ms.saturating_add(parked);
        split.link_ms = split
            .link_ms
            .saturating_add(ticket)
            .saturating_add(relay)
            .saturating_add(handshake)
            .saturating_add(mux);
        if attempt.ok {
            split.joined_ms = Some(handshake.saturating_add(mux));
            break;
        }
    }
    (split.attempts > 0).then_some(split)
}

/// The most of the connect log one read takes: the log's own cap ([`super::route_log::MAX_BYTES`]).
const READ_MAX: u64 = super::route_log::MAX_BYTES;

/// The size of this `cmux`'s connect log now (0 with none yet): where a start's own attempts begin.
/// None with no state directory.
pub(crate) fn mark() -> Option<u64> {
    let path = super::route_log::default_path()?;
    Some(size(&path))
}

fn size(path: &Path) -> u64 {
    std::fs::metadata(path).map_or(0, |meta| meta.len())
}

/// [`of`] over what this `cmux`'s connect log gained since `mark` ([`mark`]).
pub(crate) fn since(mark: Option<u64>, machine: &str) -> Option<Split> {
    let path = super::route_log::default_path()?;
    of(&read_since(&path, mark?), machine)
}

/// The log at `path` from byte `mark` on. A log smaller than `mark` was moved aside and started
/// again ([`super::route_log::append`]): it is read from its start.
pub(super) fn read_since(path: &Path, mark: u64) -> String {
    let Ok(mut file) = std::fs::File::open(path) else { return String::new() };
    let from = if size(path) < mark { 0 } else { mark };
    let mut bytes = Vec::new();
    if file.seek(SeekFrom::Start(from)).is_err()
        || file.take(READ_MAX).read_to_end(&mut bytes).is_err()
    {
        return String::new();
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

#[cfg(test)]
#[path = "link_split_tests.rs"]
mod tests;
