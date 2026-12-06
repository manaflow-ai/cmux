//! The bytes of a chat's event log on disk (`historyBytes` in `session info`), without listing
//! and `stat`ing every segment on each read.
//!
//! A chat's log is `events/NNNNNN.ndjson`: only the highest-numbered segment is open for
//! appends, the lower ones are full and closed (`store/segment_writer.rs`). A read keeps the sum
//! of the lower ones with the folder's modify time and the time it listed them. Until the
//! folder's modify time changes (a segment made, removed or renamed in), or [`REUSE`] passes,
//! a read is one `stat` of the folder and one of the highest segment, not a listing and a `stat`
//! per segment. A chat with 250 segments cost 251 `stat`s and a full listing per read; this
//! is 2 `stat`s. (A sample of the NIGHTLY daemon put 5 to 9 % of its CPU here.)
//!
//! A folder modified within [`RACY`] of the listing is not kept: it may change again within the
//! same modify-time tick. The kept sum may be [`REUSE`] stale for a closed segment rewritten in
//! place (a cold archive replaces a segment by a rename, which changes the folder's modify
//! time at once).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime};

/// The longest a listing of a folder is reused, whatever its modify time says.
pub(super) const REUSE: Duration = Duration::from_secs(10);
/// A folder modified this recently is listed again (its modify time may not move on a change).
const RACY: Duration = Duration::from_millis(50);
/// The folders kept; past it the oldest listings are dropped.
const MAX_KEPT: usize = 4096;

struct Kept {
    modified: SystemTime,
    listed: Instant,
    /// The name of the highest segment, and the bytes of every lower one.
    last: String,
    lower: u64,
}

static KEPT: Mutex<Option<HashMap<PathBuf, Kept>>> = Mutex::new(None);

/// The bytes of the `.ndjson` segments in `events`; `None` when the folder cannot be read.
pub(super) fn of(events: &Path) -> Option<u64> {
    let modified = std::fs::metadata(events).and_then(|m| m.modified()).ok()?;
    if let Some(sum) = from_kept(events, modified) {
        return Some(sum);
    }
    let (last, lower, upper) = list(events)?;
    let calm = SystemTime::now().duration_since(modified).is_ok_and(|age| age >= RACY);
    if calm && let Some(last) = last {
        let mut kept = KEPT.lock().unwrap_or_else(|e| e.into_inner());
        let map = kept.get_or_insert_with(HashMap::new);
        if map.len() >= MAX_KEPT {
            map.retain(|_, k| k.listed.elapsed() < REUSE / 2);
            if map.len() >= MAX_KEPT {
                map.clear();
            }
        }
        map.insert(events.to_owned(), Kept { modified, listed: Instant::now(), last, lower });
    }
    Some(lower + upper)
}

fn from_kept(events: &Path, modified: SystemTime) -> Option<u64> {
    let (last, lower) = {
        let kept = KEPT.lock().unwrap_or_else(|e| e.into_inner());
        let k = kept.as_ref()?.get(events)?;
        if k.modified != modified || k.listed.elapsed() >= REUSE {
            return None;
        }
        (k.last.clone(), k.lower)
    };
    // The highest segment grows by appends, which do not move the folder's modify time.
    let upper = std::fs::metadata(events.join(&last)).ok()?.len();
    Some(lower + upper)
}

/// The highest segment's name, the bytes of the lower ones and the highest one's.
fn list(events: &Path) -> Option<(Option<String>, u64, u64)> {
    let mut segments: Vec<(String, u64)> = std::fs::read_dir(events)
        .ok()?
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().into_string().ok()?;
            name.ends_with(".ndjson").then_some(())?;
            Some((name, e.metadata().ok()?.len()))
        })
        .collect();
    let top = segments.iter().enumerate().max_by(|a, b| a.1.0.cmp(&b.1.0)).map(|(i, _)| i);
    let Some(top) = top else { return Some((None, 0, 0)) };
    let (last, upper) = segments.swap_remove(top);
    let lower = segments.iter().map(|(_, len)| len).sum();
    Some((Some(last), lower, upper))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "history_bytes_tests.rs"]
mod tests;
