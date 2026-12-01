//! The paged window of a list a client reads a page at a time (`list-workspaces {window}`,
//! `list-notifications {window}`): the rules alone, on ids and digests, with no daemon type, so
//! they are tested on their own (`list_window_tests.rs`, std only).
//!
//! The client says what it holds: every row of the window as `[id, digest]` (the digest a reply
//! gave it), how many of them are the list's prefix (`count`) and the last prefix row (`anchor`).
//! The daemon renders the list as it is now, picks the window, and answers the difference: the
//! rows that entered or whose digest moved, the ids that left, and the window's order when it is
//! not "what was held, less what left, plus the new rows after it". Nothing is kept per client,
//! so a reply is right on any connection, after any redial, and across daemon runs (a digest is a
//! hash of the row's rendered text, the same in every run).
//!
//! The window is the prefix of the list's order plus the sticky rows (rows that must always be
//! there, wherever they sit: a workspace that needs you, a pinned one, an open question). The
//! prefix keeps the rows the client holds: rows that arrive above its last row grow it (up to a
//! bound), rows that leave above it are replaced from below it, and a client that held the whole
//! list keeps holding the whole list. So the window itself only ever changes at its bottom edge;
//! everything else that changes in it is the list's own content changing.

use std::collections::{HashMap, HashSet};

/// The deepest prefix a window keeps (its chunks are about 25 KB of request); far past any list
/// the design measures (5,000 workspaces), so the bound is the bytes, not a place a list ends.
pub(crate) const MAX_HELD: usize = 50_000;
/// The most body rows (`[id, digest]`) one request lists.
pub(crate) const MAX_BODY_ROWS: usize = 800;
/// New prefix rows a request reads when it names none.
pub(crate) const DEFAULT_LIMIT: usize = 40;
/// The most new prefix rows one request may read.
pub(crate) const MAX_LIMIT: usize = 200;
/// The most sticky rows a window holds.
pub(crate) const MAX_STICKY: usize = 200;
/// The fewest arrivals above the anchor the prefix grows by before it lets bottom rows go.
pub(crate) const MIN_GROWTH: usize = 64;

/// FNV-1a 64 of `bytes`: the same in every daemon run and Rust version (`DefaultHasher` is not
/// promised to be).
pub(crate) fn digest(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in bytes {
        hash = (hash ^ u64::from(*byte)).wrapping_mul(0x0100_0000_01b3);
    }
    hash
}

/// A digest as the wire carries it: 16 lowercase hex digits.
pub(crate) fn digest_text(digest: u64) -> String {
    format!("{digest:016x}")
}

/// A digest from the wire; `None` for anything that is not 1 to 16 hex digits (the row is then
/// sent again, as a row the client does not hold).
pub(crate) fn parse_digest(text: &str) -> Option<u64> {
    if text.is_empty() || text.len() > 16 {
        return None;
    }
    u64::from_str_radix(text, 16).ok()
}

/// What a client holds of one list.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Held {
    /// Every row of its window, in its order, with the digest it was given.
    pub(crate) rows: Vec<(String, Option<u64>)>,
    /// How many rows of the list's order its prefix holds (the last reply's `count`).
    pub(crate) count: usize,
    /// The prefix's last row (the last reply's `anchor`).
    pub(crate) anchor: Option<String>,
    /// The last reply said the prefix held the whole list (`more: false`).
    pub(crate) complete: bool,
}

/// How far the prefix the client holds reaches in `order` now, before the page it asks for:
/// - `count` rows, by default;
/// - through its anchor, when rows arrived above the anchor (it is now further down): at most
///   `growth` more rows than `count`, so a burst above cannot make the window unbounded (past it
///   the anchor goes and the bottom rows leave);
/// - never short of `count` when the anchor moved up or left (rows above it went): rows below take
///   their place, so the prefix keeps its length;
/// - the whole list, up to `count + growth`, when the client held the whole list: a row added at
///   the end of a list it holds whole is a row it must see.
pub(crate) fn kept_prefix(order: &[&str], held: &Held, growth: usize) -> usize {
    let total = order.len();
    let mut base = held.count.min(total);
    if let Some(anchor) = held.anchor.as_deref()
        && let Some(at) = order.iter().position(|id| *id == anchor)
    {
        let through = at + 1;
        if through >= held.count && through <= held.count.saturating_add(growth) {
            base = through;
        }
    }
    if held.complete {
        base = base.max(total.min(held.count.saturating_add(growth)));
    }
    base.min(total).min(MAX_HELD)
}

/// How far a keyed prefix the client holds reaches in `order` now: every row whose key sorts at or
/// before the anchor's (`order` is sorted by key; a key never changes, so the anchor bounds the
/// prefix even when its own row is gone). `None` anchor: nothing held.
pub(crate) fn kept_keyed_prefix<K: Ord>(order: &[K], anchor: Option<&K>) -> usize {
    match anchor {
        None => 0,
        Some(anchor) => order.partition_point(|key| key <= anchor).min(MAX_HELD),
    }
}

/// The growth a request with `limit` allows above its anchor.
pub(crate) fn growth(limit: usize) -> usize {
    limit.max(MIN_GROWTH)
}

/// The window's places in the list's order, ascending: the prefix `[0, prefix)` then the sticky
/// places past it. `sticky` need not be sorted or unique.
pub(crate) fn window_places(prefix: usize, sticky: &[usize]) -> Vec<usize> {
    let mut past: Vec<usize> = sticky.iter().copied().filter(|place| *place >= prefix).collect();
    past.sort_unstable();
    past.dedup();
    let mut places: Vec<usize> = (0..prefix).collect();
    places.extend(past);
    places
}

/// What a reply sends for one window against what the client holds.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Diff {
    /// Indices into the window of rows to send: new to the client, or with another digest.
    pub(crate) send: Vec<usize>,
    /// Held ids no longer in the window, in held order.
    pub(crate) left: Vec<String>,
    /// The window's ids in order, when the client cannot get it as "held, less `left`, plus the
    /// rows it did not hold in window order".
    pub(crate) order: Option<Vec<String>>,
}

/// The difference between the window (`[(id, digest)]` in order) and what the client holds.
pub(crate) fn diff(held: &[(String, Option<u64>)], window: &[(String, u64)]) -> Diff {
    let held_digest: HashMap<&str, Option<u64>> =
        held.iter().map(|(id, digest)| (id.as_str(), *digest)).collect();
    let in_window: HashSet<&str> = window.iter().map(|(id, _)| id.as_str()).collect();
    let send = window
        .iter()
        .enumerate()
        .filter(|(_, (id, digest))| held_digest.get(id.as_str()) != Some(&Some(*digest)))
        .map(|(at, _)| at)
        .collect();
    let mut seen = HashSet::new();
    let left = held
        .iter()
        .filter(|(id, _)| !in_window.contains(id.as_str()) && seen.insert(id.as_str()))
        .map(|(id, _)| id.clone())
        .collect();
    let mut kept = HashSet::new();
    let implied: Vec<&str> = held
        .iter()
        .map(|(id, _)| id.as_str())
        .filter(|id| in_window.contains(id) && kept.insert(*id))
        .chain(window.iter().map(|(id, _)| id.as_str()).filter(|id| !held_digest.contains_key(id)))
        .collect();
    let actual: Vec<&str> = window.iter().map(|(id, _)| id.as_str()).collect();
    let order = (implied != actual).then(|| actual.iter().map(|id| (*id).to_owned()).collect());
    Diff { send, left, order }
}

/// Applies a reply to what a client holds, as a client must: drop `left`, replace or add the sent
/// rows, then take `order` when there is one, else keep the held order with the new rows after
/// it. The tests' client, and the rule the phone's Rust core follows.
pub(crate) fn apply(
    held: &[(String, Option<u64>)],
    sent: &[(String, u64)],
    left: &[String],
    order: Option<&[String]>,
) -> Vec<(String, Option<u64>)> {
    let left: HashSet<&str> = left.iter().map(String::as_str).collect();
    let mut digests: HashMap<String, Option<u64>> = held
        .iter()
        .filter(|(id, _)| !left.contains(id.as_str()))
        .map(|(id, digest)| (id.clone(), *digest))
        .collect();
    let mut ids: Vec<String> = held
        .iter()
        .filter(|(id, _)| !left.contains(id.as_str()))
        .map(|(id, _)| id.clone())
        .collect();
    let mut seen: HashSet<String> = ids.iter().cloned().collect();
    for (id, digest) in sent {
        if seen.insert(id.clone()) {
            ids.push(id.clone());
        }
        digests.insert(id.clone(), Some(*digest));
    }
    let ids = order.map_or(ids, <[String]>::to_vec);
    ids.into_iter()
        .map(|id| {
            let digest = digests.get(&id).copied().flatten();
            (id, digest)
        })
        .collect()
}

/// Rows in one chunk of a held prefix: a client cuts its prefix into runs of this many from the top
/// (the last may be shorter), so the cut depends on the prefix alone.
pub(crate) const CHUNK_ROWS: usize = 64;

/// One run of a held prefix as the client sends it: its first and last ids, how many rows, and the
/// FNV-1a 64 of its ids (`id\n` each, in order). Ids only: a chunk says where rows are, not what
/// they say (body rows carry digests).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Chunk {
    pub(crate) first: String,
    pub(crate) last: String,
    pub(crate) rows: usize,
    pub(crate) hash: u64,
}

/// The FNV-1a 64 of `ids`, each followed by a newline.
pub(crate) fn ids_hash<'a>(ids: impl IntoIterator<Item = &'a str>) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for id in ids {
        for byte in id.as_bytes().iter().chain(b"\n") {
            hash = (hash ^ u64::from(*byte)).wrapping_mul(0x0100_0000_01b3);
        }
    }
    hash
}

/// A prefix cut into [`Chunk`]s of [`CHUNK_ROWS`] from the top: what a client sends of it.
pub(crate) fn chunks_of(prefix: &[&str]) -> Vec<Chunk> {
    prefix
        .chunks(CHUNK_ROWS)
        .map(|run| Chunk {
            first: run[0].to_owned(),
            last: run[run.len() - 1].to_owned(),
            rows: run.len(),
            hash: ids_hash(run.iter().copied()),
        })
        .collect()
}

/// One part of a reply's prefix: request chunks `from..=to` kept as the client holds them, or rows
/// given by id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Segment {
    Chunks { from: usize, to: usize },
    Ids(Vec<String>),
}

/// The new `prefix` described against the client's `chunks`: a chunk is kept when its first and
/// last ids are in `prefix`, `rows - 1` apart, and the ids between them hash to its hash; every
/// other row goes by id. Kept chunks that follow each other in the request merge into one segment.
/// `None` when the client's chunks are exactly the new prefix (nothing to send).
pub(crate) fn segments(chunks: &[Chunk], prefix: &[&str]) -> Option<Vec<Segment>> {
    let at: HashMap<&str, usize> = prefix.iter().enumerate().map(|(at, id)| (*id, at)).collect();
    // The chunk that starts at each place of `prefix`, when it is kept.
    let mut starts: HashMap<usize, usize> = HashMap::new();
    for (index, chunk) in chunks.iter().enumerate() {
        let (Some(&first), Some(&last)) =
            (at.get(chunk.first.as_str()), at.get(chunk.last.as_str()))
        else {
            continue;
        };
        if chunk.rows == 0 || last < first || last - first + 1 != chunk.rows {
            continue;
        }
        if ids_hash(prefix[first..=last].iter().copied()) == chunk.hash {
            starts.entry(first).or_insert(index);
        }
    }
    let mut out: Vec<Segment> = Vec::new();
    let mut place = 0;
    while place < prefix.len() {
        if let Some(&index) = starts.get(&place) {
            match out.last_mut() {
                Some(Segment::Chunks { to, .. }) if *to + 1 == index => *to = index,
                _ => out.push(Segment::Chunks { from: index, to: index }),
            }
            place += chunks[index].rows;
        } else {
            match out.last_mut() {
                Some(Segment::Ids(ids)) => ids.push(prefix[place].to_owned()),
                _ => out.push(Segment::Ids(vec![prefix[place].to_owned()])),
            }
            place += 1;
        }
    }
    let whole = matches!(out.as_slice(), [Segment::Chunks { from: 0, to }] if *to + 1 == chunks.len())
        || (out.is_empty() && chunks.is_empty());
    (!whole).then_some(out)
}

/// The prefix a client holds after `segments`, from the rows of the chunks it sent (`held`, in
/// the request's chunk order). `None` keeps the held prefix as it is.
pub(crate) fn expand(held: &[Vec<String>], segments: Option<&[Segment]>) -> Vec<String> {
    let Some(segments) = segments else { return held.concat() };
    let mut prefix = Vec::new();
    for segment in segments {
        match segment {
            Segment::Chunks { from, to } => {
                for chunk in held.iter().take(to + 1).skip(*from) {
                    prefix.extend(chunk.iter().cloned());
                }
            }
            Segment::Ids(ids) => prefix.extend(ids.iter().cloned()),
        }
    }
    prefix
}

/// The most bytes of row bodies one reply carries.
pub(crate) const WINDOW_ROW_BYTES: usize = 256 * 1024;

/// What a reply sends of the bodies it wants to: `wanted` is each body's size and whether it is a
/// new page row, in priority order (page rows last, in list order). A body that does not fit in
/// `budget` is stale (the client keeps what it has and reads again), except a page row: the page
/// stops there, so the prefix stays contiguous. The first body always goes, so a read makes
/// progress.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Fit {
    /// Indices into `wanted` of the bodies sent.
    pub(crate) send: Vec<usize>,
    /// Indices into `wanted` of the bodies left stale.
    pub(crate) stale: Vec<usize>,
    /// How many page rows the reply takes.
    pub(crate) page: usize,
}

pub(crate) fn fit_bodies(wanted: &[(usize, bool)], budget: usize) -> Fit {
    let mut fit = Fit::default();
    let mut used = 0usize;
    let mut page_open = true;
    for (index, (bytes, page)) in wanted.iter().enumerate() {
        let fits = used.saturating_add(*bytes) <= budget || (fit.send.is_empty() && used == 0);
        match (page, fits && (!page || page_open)) {
            (_, true) => {
                used = used.saturating_add(*bytes);
                fit.send.push(index);
                if *page {
                    fit.page += 1;
                }
            }
            (true, false) => page_open = false,
            (false, false) => fit.stale.push(index),
        }
    }
    fit
}

#[cfg(test)]
#[path = "list_window_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "list_window_chunk_tests.rs"]
mod chunk_tests;
