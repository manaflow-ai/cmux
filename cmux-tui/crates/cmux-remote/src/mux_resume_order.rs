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
//!
//! Lines this does not recognise pass through unchanged, so with the flag off
//! (READY on bulk, in order) it never changes anything.

use std::collections::HashMap;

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
        matches!(raw.trim().to_ascii_lowercase().as_str(), "0" | "off" | "false")
    })
}

pub(crate) fn snapshot_resume_from_env() -> bool {
    snapshot_resume_enabled(std::env::var(SNAPSHOT_RESUME_ENV).ok().as_deref())
}

/// History pages held per surface while its READY is still in flight.
const MAX_HELD_LINES: usize = 256;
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
}

#[derive(Default)]
struct SurfaceCut {
    /// The last READY: its generation and stream offset.
    ready: Option<(u64, u64)>,
    /// History pages of a generation newer than `ready`'s, in arrival order.
    held: Vec<(u64, Vec<u8>)>,
}

#[derive(Default)]
pub(crate) struct SnapshotResumeOrder {
    surfaces: HashMap<u64, SurfaceCut>,
    order: Vec<u64>,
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
                let Some(cut) = self.surfaces.get(&surface) else { return vec![line.to_vec()] };
                match cut.ready {
                    Some((ready_generation, ready_offset))
                        if ready_generation == generation && offset < ready_offset =>
                    {
                        trim_output(line, offset, ready_offset).into_iter().collect()
                    }
                    _ => vec![line.to_vec()],
                }
            }
            _ => vec![line.to_vec()],
        }
    }

    fn surface(&mut self, surface: u64) -> &mut SurfaceCut {
        if !self.surfaces.contains_key(&surface) {
            if self.order.len() >= MAX_SURFACES {
                let oldest = self.order.remove(0);
                self.surfaces.remove(&oldest);
            }
            self.order.push(surface);
        }
        self.surfaces.entry(surface).or_default()
    }
}

fn trim_newline(line: &[u8]) -> &[u8] {
    line.strip_suffix(b"\n").unwrap_or(line)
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
