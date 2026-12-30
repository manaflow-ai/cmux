//! RFD 0164 A6 (no dead view) on the mux path: the receiving half of
//! snapshot-first resume.
//!
//! With [`SNAPSHOT_RESUME_ENV`] on, the daemon sends a snapshot
//! viewer's READY on the control lane, so it can overtake output the bulk lane
//! still holds from before the link dropped. That reorders one byte stream, so
//! before a line reaches the local socket this restores the cut the bulk lane
//! used to give:
//! - `output` of the READY's generation that ends at or before its offset is
//!   already on the READY's screen: it is dropped, and a line that straddles
//!   the offset keeps only the bytes after it.
//! - `snapshot` history pages of a generation whose READY has not arrived are
//!   held (bounded) and released right after it.
//! - `output` from after the READY's cut can also win the race, when the READY
//!   is large. The app would show it and then wipe it with the READY. It is
//!   delivered at once and kept (bounded), and sent again right after such a
//!   READY. It is never held back: an attach that resumes without a snapshot
//!   gets output and no READY.
//!
//! Lines this does not recognise pass through unchanged, so with the flag off
//! (READY on bulk, in order) it never changes anything.

use std::borrow::Cow;
use std::collections::{HashMap, VecDeque};

use base64::Engine as _;
use serde::Deserialize;
use serde_json::Value;

/// RFD 0164 A6 (no dead view), on by default: sends terminal snapshots on the
/// control lane so a snapshot taken when the link returns is not queued behind
/// the bulk lane's replay of the output missed during the drop. Set to `0`,
/// `off`, or `false` to opt out.
pub const SNAPSHOT_RESUME_ENV: &str = "CMUX_REMOTE_SNAPSHOT_RESUME";

pub(crate) fn snapshot_resume_enabled(value: Option<&str>) -> bool {
    !value.is_some_and(|raw| {
        let trimmed = raw.trim();
        trimmed == "0"
            || trimmed.eq_ignore_ascii_case("off")
            || trimmed.eq_ignore_ascii_case("false")
    })
}

pub(crate) fn snapshot_resume_from_env() -> bool {
    snapshot_resume_enabled(std::env::var(SNAPSHOT_RESUME_ENV).ok().as_deref())
}

/// History pages held per surface while its READY is still in flight.
const MAX_HELD_LINES: usize = 256;
/// Delivered `output` lines, and their bytes, kept per surface for a READY that is still in flight.
const MAX_SENT_LINES: usize = 256;
const MAX_SENT_BYTES: usize = 128 * 1024;
/// Surfaces tracked at once; the oldest is forgotten past this.
const MAX_SURFACES: usize = 1024;

#[derive(Deserialize)]
struct Probe<'a> {
    #[serde(borrow)]
    event: Option<&'a str>,
    surface: Option<u64>,
    #[serde(borrow)]
    phase: Option<&'a str>,
    generation: Option<u64>,
    offset: Option<u64>,
    #[serde(borrow)]
    data: Option<Cow<'a, str>>,
}

#[derive(Default)]
struct SurfaceCut {
    /// The last READY: its generation and stream offset.
    ready: Option<(u64, u64)>,
    /// History pages of a generation newer than `ready`'s, in arrival order.
    held: Vec<(u64, Vec<u8>)>,
    sent: SentOutput,
}

struct SentLine {
    generation: u64,
    offset: u64,
    end: u64,
    line: Vec<u8>,
}

/// The newest `output` already delivered, in stream order.
#[derive(Default)]
struct SentOutput {
    lines: VecDeque<SentLine>,
    bytes: usize,
    /// Older lines were dropped for the bound, so the first one kept may not follow a READY's cut.
    cut_short: bool,
}

impl SentOutput {
    fn push(&mut self, sent: SentLine) {
        self.bytes += sent.line.len();
        self.lines.push_back(sent);
        while self.lines.len() > MAX_SENT_LINES || self.bytes > MAX_SENT_BYTES {
            let Some(old) = self.lines.pop_front() else { break };
            self.bytes -= old.line.len();
            self.cut_short = true;
        }
    }

    /// The delivered lines a READY at `(generation, offset)` wipes, cut to the bytes after it.
    /// Lines the READY's screen already holds are forgotten.
    fn after(&mut self, generation: u64, offset: u64) -> Vec<Vec<u8>> {
        self.lines.retain(|sent| (sent.generation, sent.end) > (generation, offset));
        self.bytes = self.lines.iter().map(|sent| sent.line.len()).sum();
        let first = self.lines.front().map(|sent| (sent.generation, sent.offset));
        if self.cut_short && first.is_some_and(|first| first > (generation, offset)) {
            // Bytes between the READY and the first line kept are gone here: sending the rest would
            // join the wrong text. The daemon's idle digest makes the app ask for a new READY.
            return Vec::new();
        }
        self.cut_short = false;
        self.lines
            .iter()
            .filter(|sent| sent.generation == generation)
            .filter_map(|sent| {
                if sent.offset >= offset {
                    Some(sent.line.clone())
                } else {
                    trim_output(&sent.line, sent.offset, offset)
                }
            })
            .collect()
    }
}

#[derive(Default)]
pub(crate) struct SnapshotResumeOrder {
    surfaces: HashMap<u64, SurfaceCut>,
    order: VecDeque<u64>,
}

impl SnapshotResumeOrder {
    /// The lines to write, in order, for one line read from the link.
    pub(crate) fn admit(&mut self, line: &[u8]) -> Vec<Vec<u8>> {
        let Ok(probe) = serde_json::from_slice::<Probe<'_>>(trim_newline(line)) else {
            return vec![line.to_vec()];
        };
        let (Some(event), Some(surface), Some(generation)) =
            (probe.event, probe.surface, probe.generation)
        else {
            return vec![line.to_vec()];
        };
        match (event, probe.phase) {
            ("snapshot", Some("ready")) => {
                let Some(offset) = probe.offset else { return vec![line.to_vec()] };
                let cut = self.surface(surface);
                cut.ready = Some((generation, offset));
                let mut out = vec![line.to_vec()];
                let held = std::mem::take(&mut cut.held);
                let (released, newer): (Vec<_>, Vec<_>) = held
                    .into_iter()
                    .partition(|(held_generation, _)| *held_generation == generation);
                cut.held = newer.into_iter().filter(|(g, _)| *g > generation).collect();
                out.extend(released.into_iter().map(|(_, line)| line));
                out.extend(cut.sent.after(generation, offset));
                out
            }
            ("snapshot", Some("history")) => {
                let cut = self.surface(surface);
                match cut.ready {
                    Some((ready, _)) if ready >= generation => vec![line.to_vec()],
                    _ if cut.held.len() < MAX_HELD_LINES => {
                        cut.held.push((generation, line.to_vec()));
                        Vec::new()
                    }
                    // Past the bound, deliver in arrival order rather than grow.
                    _ => vec![line.to_vec()],
                }
            }
            ("output", _) => {
                let Some(offset) = probe.offset else { return vec![line.to_vec()] };
                let end = offset.saturating_add(probe.data.as_deref().map_or(0, decoded_len));
                let cut = self.surface(surface);
                let (offset, line) = match cut.ready {
                    Some((ready_generation, ready_offset))
                        if ready_generation == generation && offset < ready_offset =>
                    {
                        if end <= ready_offset {
                            return Vec::new();
                        }
                        let Some(rest) = trim_output(line, offset, ready_offset) else {
                            return Vec::new();
                        };
                        (ready_offset, rest)
                    }
                    _ => (offset, line.to_vec()),
                };
                cut.sent.push(SentLine { generation, offset, end, line: line.clone() });
                vec![line]
            }
            _ => vec![line.to_vec()],
        }
    }

    fn surface(&mut self, surface: u64) -> &mut SurfaceCut {
        if !self.surfaces.contains_key(&surface) {
            if self.order.len() >= MAX_SURFACES
                && let Some(oldest) = self.order.pop_front()
            {
                self.surfaces.remove(&oldest);
            }
            self.order.push_back(surface);
        }
        self.surfaces.entry(surface).or_default()
    }
}

fn trim_newline(line: &[u8]) -> &[u8] {
    line.strip_suffix(b"\n").unwrap_or(line)
}

/// How many bytes padded base64 `data` stands for.
fn decoded_len(data: &str) -> u64 {
    let padding = data.bytes().rev().take_while(|byte| *byte == b'=').count();
    ((data.len() / 4 * 3).saturating_sub(padding)) as u64
}

/// `output` starting at `offset`, cut to the bytes at or after `ready_offset`;
/// `None` when the READY already holds all of it.
fn trim_output(line: &[u8], offset: u64, ready_offset: u64) -> Option<Vec<u8>> {
    let mut value: Value = serde_json::from_slice(trim_newline(line)).ok()?;
    let engine = &base64::engine::general_purpose::STANDARD;
    let data = engine.decode(value.get("data")?.as_str()?).ok()?;
    let skip = usize::try_from(ready_offset.checked_sub(offset)?).ok()?;
    let rest = data.get(skip..).filter(|rest| !rest.is_empty())?;
    let encoded = engine.encode(rest);
    let object = value.as_object_mut()?;
    object.insert("data".into(), Value::String(encoded));
    object.insert("offset".into(), Value::from(ready_offset));
    let mut out = serde_json::to_vec(&value).ok()?;
    if line.ends_with(b"\n") {
        out.push(b'\n');
    }
    Some(out)
}

#[cfg(test)]
#[path = "mux_resume_order_tests.rs"]
mod tests;
