//! The paged window of a list a client reads a page at a time (`list-workspaces {window}`, and
//! next `list-notifications {window}` and `home-inbox {window}`): the rules alone, on ids and
//! digests, with no daemon type, so they are tested on their own (`list_window_tests.rs`,
//! `list_window_chunk_tests.rs`, std only). The daemon and the tests' model client both go through
//! [`compose`], so the model tests the daemon's rules, not a copy of them.
//!
//! The client says what it holds: its prefix of the list as 64-row chunks of ids (`[first, last,
//! n, hash]`), the rows whose bodies it keeps and wants checked as `[id, digest]` (the digest a
//! reply gave it: the FNV-1a of the row's serialized bytes), and where its reader is (`keep`). The
//! daemon reads the list as it is now, builds only the rows it must check or send, and answers
//! the difference: the new prefix as segments of kept chunks and ids, the bodies that changed or
//! entered, the listed rows that left and why. Nothing is kept per client, so a reply is right on
//! any connection, after any redial, and across daemon runs (a digest is a hash of the built row,
//! the same in every run), and "unchanged" is computed from built rows, never from a revision.
//!
//! The window is the prefix of the list's order plus the sticky rows (rows that are always there,
//! wherever they sit: a workspace that needs you, a pinned one, Home) and the needed rows (rows a
//! client asked for by what they hold). The prefix keeps what the client holds: rows that arrive
//! above its last row grow it (up to a bound), rows that leave above it are replaced from below
//! it, a client that held the whole list keeps holding the whole list, and nothing on screen or in
//! the read-ahead (through `keep.through`) ever leaves, however many rows arrive above it.

use std::collections::{HashMap, HashSet};

/// The most chunks a request may hold (262,144 rows); more is `bad_request`. Workspaces hold at
/// most 4,096 rows (64 chunks).
pub(crate) const MAX_CHUNKS: usize = 4_096;
/// The most body rows (`[id, digest]`) a request may list; more is `bad_request`. A client lists
/// at most 464: sticky (200), needed (64) and its band (200).
pub(crate) const MAX_ROWS: usize = 512;
/// The most ids a request's `need` may name, in all.
pub(crate) const MAX_NEED: usize = 64;
/// The most session ids a request's `pending_sessions`, and its `match_sessions`, may name.
pub(crate) const MAX_SESSIONS: usize = 256;
/// New prefix rows a request reads when it names none.
pub(crate) const DEFAULT_LIMIT: usize = 40;
/// The most new prefix rows one request may read.
pub(crate) const MAX_LIMIT: usize = 200;
/// The most sticky rows a window holds.
pub(crate) const MAX_STICKY: usize = 200;
/// The fewest arrivals above the anchor the prefix grows by before it lets bottom rows go.
pub(crate) const MIN_GROWTH: usize = 64;
/// The most rows `keep.below` may ask to keep under the reader's top row.
pub(crate) const MAX_BELOW: usize = 200;
/// The band: the rows around the reader whose bodies a client keeps checked (at most this many,
/// both sides together). A reply brings at most this many band bodies the client did not list.
pub(crate) const BAND_ROWS: usize = 200;

/// How many entries each bounded part of a request holds, checked by [`check_request`] before
/// any work: the request is bounded by what parsing it costs, not by how deep the client holds.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct RequestSize {
    /// The held prefix's chunks.
    pub(crate) chunks: usize,
    /// Body rows (`[id, digest]`).
    pub(crate) rows: usize,
    /// Ids `need` names, in all.
    pub(crate) need: usize,
    /// `pending_sessions` ids.
    pub(crate) pending_sessions: usize,
    /// `match_sessions` ids.
    pub(crate) match_sessions: usize,
}

/// A request past one of its bounds: the daemon answers `bad_request` with this text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct OverBound {
    /// The request field, as the wire names it.
    pub(crate) field: &'static str,
    pub(crate) got: usize,
    pub(crate) most: usize,
}

impl std::fmt::Display for OverBound {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "window.{} has {} entries; at most {}", self.field, self.got, self.most)
    }
}

impl std::error::Error for OverBound {}

/// `Err` names the first part of `size` past its bound ([`MAX_CHUNKS`], [`MAX_ROWS`],
/// [`MAX_NEED`], [`MAX_SESSIONS`] each for `pending_sessions` and `match_sessions`).
pub(crate) fn check_request(size: &RequestSize) -> Result<(), OverBound> {
    let bounds = [
        ("prefix", size.chunks, MAX_CHUNKS),
        ("rows", size.rows, MAX_ROWS),
        ("need", size.need, MAX_NEED),
        ("pending_sessions", size.pending_sessions, MAX_SESSIONS),
        ("match_sessions", size.match_sessions, MAX_SESSIONS),
    ];
    match bounds.into_iter().find(|(_, got, most)| got > most) {
        Some((field, got, most)) => Err(OverBound { field, got, most }),
        None => Ok(()),
    }
}

/// The new prefix rows a request reads: [`DEFAULT_LIMIT`] when it names none, at most
/// [`MAX_LIMIT`]; 0 is a check.
pub(crate) fn page_limit(asked: Option<u64>) -> usize {
    asked.map_or(DEFAULT_LIMIT, |asked| usize::try_from(asked).unwrap_or(MAX_LIMIT).min(MAX_LIMIT))
}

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
    if text.is_empty() || text.len() > 16 || !text.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return None;
    }
    u64::from_str_radix(text, 16).ok()
}

/// Where a client's prefix ended at its last reply.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Held {
    /// How many rows of the list's order its prefix holds (the last reply's `count`).
    pub(crate) count: usize,
    /// The prefix's last row (the last reply's `anchor`).
    pub(crate) anchor: Option<String>,
    /// The last reply said the prefix held the whole list (`more: false`).
    pub(crate) complete: bool,
}

/// Where the client's reader is (`keep`, r2 review H2): the id of the top row on screen, the id
/// of the lowest held row it draws or reads ahead, and how many rows that is under the top one.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Keep {
    pub(crate) focus: Option<String>,
    pub(crate) through: Option<String>,
    pub(crate) below: usize,
}

impl Keep {
    /// The fewest prefix rows that keep the reader's rows: through `through` where it is now, else
    /// `below` rows under `focus` where it is now, else none.
    pub(crate) fn floor(&self, at: &HashMap<&str, usize>) -> usize {
        if let Some(place) = self.through.as_deref().and_then(|id| at.get(id)) {
            return place.saturating_add(1);
        }
        if let Some(place) = self.focus.as_deref().and_then(|id| at.get(id)) {
            return place.saturating_add(1).saturating_add(self.below.min(MAX_BELOW));
        }
        0
    }

    /// Where the reader's top row is now (0 when it is gone or none was named).
    fn focus_at(&self, at: &HashMap<&str, usize>) -> usize {
        self.focus.as_deref().and_then(|id| at.get(id)).copied().unwrap_or(0)
    }
}

/// How far the prefix the client holds reaches in `order` now, before the page it asks for:
/// - `count` rows, by default;
/// - through its anchor, when rows arrived above the anchor (it is now further down): at most
///   `growth` more rows than `count`, so a burst far below the reader cannot make the window
///   unbounded (past it the anchor goes and the bottom rows leave);
/// - never short of `count` when the anchor moved up or left (rows above it went): rows below take
///   their place, so the prefix keeps its length;
/// - the whole list, up to `count + growth`, when the client held the whole list: a row added at
///   the end of a list it holds whole is a row it must see;
/// - and always at least `floor` (the reader's rows, [`Keep::floor`]), which overrides `growth`:
///   a burst of any size above the reader takes nothing on screen or in the read-ahead away.
pub(crate) fn kept_prefix(order: &[&str], held: &Held, growth: usize, floor: usize) -> usize {
    let total = order.len();
    let mut base = held.count.min(total);
    if let Some(anchor) = held.anchor.as_deref()
        && let Some(at) = order.iter().position(|id| *id == anchor)
    {
        let through = at.saturating_add(1);
        if (held.count..=held.count.saturating_add(growth)).contains(&through) {
            base = through;
        }
    }
    if held.complete {
        base = base.max(total.min(held.count.saturating_add(growth)));
    }
    base.max(floor).min(total)
}

/// The growth a request with `limit` allows above its anchor.
pub(crate) fn growth(limit: usize) -> usize {
    limit.max(MIN_GROWTH)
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
#[cfg(test)]
pub(crate) fn chunks_of(prefix: &[&str]) -> Vec<Chunk> {
    prefix
        .chunks(CHUNK_ROWS)
        .filter_map(|run| {
            Some(Chunk {
                first: (*run.first()?).to_owned(),
                last: (*run.last()?).to_owned(),
                rows: run.len(),
                hash: ids_hash(run.iter().copied()),
            })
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

/// Where each place of `prefix` is (the first place, when an id is there twice).
fn places_of<'a>(prefix: &[&'a str]) -> HashMap<&'a str, usize> {
    let mut at: HashMap<&str, usize> = HashMap::with_capacity(prefix.len());
    for (place, id) in prefix.iter().enumerate() {
        at.entry(*id).or_insert(place);
    }
    at
}

/// The chunks of `chunks` that `prefix` keeps, by the place in `prefix` each starts at, with the
/// chunk's index and rows: a chunk is kept when its first and last ids are in `prefix`, `rows - 1`
/// apart, and the ids between them hash to its hash (the first such chunk, when two start at one
/// place).
fn kept_runs(chunks: &[Chunk], prefix: &[&str]) -> HashMap<usize, (usize, usize)> {
    let at = places_of(prefix);
    let mut starts: HashMap<usize, (usize, usize)> = HashMap::new();
    for (index, chunk) in chunks.iter().enumerate() {
        let (Some(&first), Some(&last)) =
            (at.get(chunk.first.as_str()), at.get(chunk.last.as_str()))
        else {
            continue;
        };
        let Some(run) = prefix.get(first..=last) else { continue };
        if run.len() == chunk.rows && ids_hash(run.iter().copied()) == chunk.hash {
            starts.entry(first).or_insert((index, chunk.rows));
        }
    }
    starts
}

/// The new `prefix` described against the client's `chunks`: a chunk is kept when its first and
/// last ids are in `prefix`, `rows - 1` apart, and the ids between them hash to its hash; every
/// other row goes by id. Kept chunks that follow each other in the request merge into one segment.
/// `None` when the client's chunks are exactly the new prefix (nothing to send).
pub(crate) fn segments(chunks: &[Chunk], prefix: &[&str]) -> Option<Vec<Segment>> {
    let starts = kept_runs(chunks, prefix);
    let mut out: Vec<Segment> = Vec::new();
    let mut place = 0usize;
    while let Some(id) = prefix.get(place) {
        if let Some(&(index, rows)) = starts.get(&place) {
            match out.last_mut() {
                Some(Segment::Chunks { to, .. }) if to.checked_add(1) == Some(index) => *to = index,
                _ => out.push(Segment::Chunks { from: index, to: index }),
            }
            place = place.saturating_add(rows.max(1));
        } else {
            match out.last_mut() {
                Some(Segment::Ids(ids)) => ids.push((*id).to_owned()),
                _ => out.push(Segment::Ids(vec![(*id).to_owned()])),
            }
            place = place.saturating_add(1);
        }
    }
    let whole = match out.as_slice() {
        [] => chunks.is_empty(),
        [Segment::Chunks { from: 0, to }] => to.checked_add(1) == Some(chunks.len()),
        _ => false,
    };
    (!whole).then_some(out)
}

/// The prefix a client holds after `segments`, from the rows of the chunks it sent (`held`, in
/// the request's chunk order). `None` keeps the held prefix as it is.
#[cfg(test)]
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
        // Nothing with bytes sent yet: this body goes whatever it costs, so a read always makes
        // progress (bodies the client holds as they are cost nothing and do not count).
        let fits = used == 0 || used.saturating_add(*bytes) <= budget;
        match (page, fits && (!page || page_open)) {
            (_, true) => {
                used = used.saturating_add(*bytes);
                fit.send.push(index);
                if *page {
                    fit.page = fit.page.saturating_add(1);
                }
            }
            (true, false) => page_open = false,
            (false, false) => fit.stale.push(index),
        }
    }
    fit
}

/// The most bytes one reply carries.
pub(crate) const MAX_REPLY_BYTES: usize = 1024 * 1024;
/// What a reply's ids (segments' ids) may take: the reply less the bodies and room for the rest
/// (`sticky`, `left`, `needed`, the fields).
const REPLY_IDS_BYTES: usize = MAX_REPLY_BYTES - WINDOW_ROW_BYTES - 128 * 1024;

/// The list as the daemon reads it now, for one window.
pub(crate) struct Listing<'a> {
    /// Every row's id, in the list's order.
    pub(crate) order: &'a [&'a str],
    /// The places in `order` of the sticky rows, in the list's sticky order (capped by the caller
    /// at [`MAX_STICKY`]).
    pub(crate) sticky: &'a [usize],
    /// The places in `order` of the rows the request's `need` names.
    pub(crate) needed: &'a [usize],
    /// The digest of the sticky list as the reply would send it, and of the groups.
    pub(crate) sticky_digest: u64,
    pub(crate) groups_digest: u64,
}

/// What the client sends.
pub(crate) struct Ask<'a> {
    /// New prefix rows wanted (0: a check).
    pub(crate) limit: usize,
    pub(crate) held: &'a Held,
    pub(crate) keep: Option<&'a Keep>,
    /// Its prefix as chunks.
    pub(crate) chunks: &'a [Chunk],
    /// The rows whose bodies it keeps, with their digests.
    pub(crate) rows: &'a [(String, Option<u64>)],
    pub(crate) sticky_digest: Option<u64>,
    pub(crate) groups_digest: Option<u64>,
}

/// Where a body goes on the client: in its prefix, or held beside it as a sticky or needed row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Place {
    Prefix,
    Sticky,
    Needed,
}

impl Place {
    pub(crate) fn wire(self) -> &'static str {
        match self {
            Self::Prefix => "prefix",
            Self::Sticky => "sticky",
            Self::Needed => "needed",
        }
    }
}

/// Why a listed row left the window.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Left {
    /// It is not in the list any more.
    Closed,
    /// It is in the list, but the request's query or filter leaves it out.
    Filtered,
    /// It is in the list, past the window's edge.
    Outside,
}

impl Left {
    pub(crate) fn wire(self) -> &'static str {
        match self {
            Self::Closed => "closed",
            Self::Filtered => "filtered",
            Self::Outside => "outside",
        }
    }
}

/// One body a reply sends: the row at `at` in the order, as built.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Body {
    pub(crate) at: usize,
    pub(crate) bytes: Vec<u8>,
    pub(crate) digest: u64,
    pub(crate) place: Place,
}

/// The reply to one window request, on ids and bytes.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Composed {
    /// Nothing the client holds changed: the reply says only that.
    pub(crate) unchanged: bool,
    /// The new prefix against the client's chunks; `None` when its chunks are the prefix.
    pub(crate) segments: Option<Vec<Segment>>,
    pub(crate) bodies: Vec<Body>,
    /// Places in the order of rows whose new bodies did not fit: the client keeps what it has and
    /// reads them with its next check.
    pub(crate) stale: Vec<usize>,
    /// Listed rows no longer in the window, in request order, with why.
    pub(crate) left: Vec<(String, Left)>,
    /// The prefix's length after this reply.
    pub(crate) count: usize,
    /// The list's length.
    pub(crate) total: usize,
    pub(crate) sticky_changed: bool,
    pub(crate) groups_changed: bool,
    /// Rows built for this reply (the read's cost, section 3.2's table).
    pub(crate) built: usize,
}

/// One body the reply may send, before the budget.
struct Candidate {
    at: usize,
    page: bool,
    bytes: Vec<u8>,
    digest: u64,
    /// The client lists it with this digest: no body when it is equal.
    current: bool,
}

/// The reply to `ask` for `listing`. `exists(id)` says whether a row the list leaves out is still
/// in the whole list (its query or filter left it out: `filtered`, else `closed`); `build(at)`
/// builds the row at place `at` as the reply would send it. Only the rows the reply checks or
/// sends are built: the listed ones, sticky and needed rows the client does not list, rows that
/// entered the band, and the page.
pub(crate) fn compose(
    listing: &Listing<'_>,
    ask: &Ask<'_>,
    exists: impl Fn(&str) -> bool,
    mut build: impl FnMut(usize) -> Vec<u8>,
) -> Composed {
    let order = listing.order;
    let total = order.len();
    let at = places_of(order);
    let id_at = |place: usize| order.get(place).copied();
    let floor = ask.keep.map_or(0, |keep| keep.floor(&at).min(total));
    let limit = ask.limit.min(MAX_LIMIT);
    let kept = kept_prefix(order, ask.held, growth(limit), floor);
    let page_end = kept.saturating_add(limit).min(total);
    let sticky: HashSet<usize> = listing.sticky.iter().copied().collect();
    let needed: HashSet<usize> = listing.needed.iter().copied().collect();
    let mut listed: HashMap<&str, Option<u64>> = HashMap::with_capacity(ask.rows.len());
    let mut listed_order: Vec<&str> = Vec::with_capacity(ask.rows.len());
    for (id, digest) in ask.rows {
        if !listed.contains_key(id.as_str()) {
            listed.insert(id.as_str(), *digest);
            listed_order.push(id.as_str());
        }
    }
    let is_listed = |place: usize| id_at(place).is_some_and(|id| listed.contains_key(id));
    let focus = ask.keep.map_or(0, |keep| keep.focus_at(&at));
    let near = |place: usize| place.abs_diff(focus);
    let mut built = 0usize;
    let mut candidate = |place: usize, page: bool| {
        let bytes = build(place);
        built = built.saturating_add(1);
        let digest = digest(&bytes);
        let current = id_at(place).and_then(|id| listed.get(id)).copied().flatten() == Some(digest);
        Candidate { at: place, page, bytes, digest, current }
    };
    let in_page = |place: usize| (kept..page_end).contains(&place);
    let mut wanted: Vec<Candidate> = Vec::new();
    let mut taken: HashSet<usize> = HashSet::new();
    // Sticky rows, then needed rows, the client does not list (they entered).
    for &place in listing.sticky.iter().chain(listing.needed) {
        if place < total && !in_page(place) && !is_listed(place) && taken.insert(place) {
            wanted.push(candidate(place, false));
        }
    }
    // Listed rows still in the window, nearest the reader first.
    let mut checked: Vec<usize> = listed_order
        .iter()
        .filter_map(|id| at.get(id).copied())
        .filter(|place| {
            !in_page(*place) && (*place < kept || sticky.contains(place) || needed.contains(place))
        })
        .collect();
    checked.sort_by_key(|place| (near(*place), *place));
    for place in checked {
        if taken.insert(place) {
            wanted.push(candidate(place, false));
        }
    }
    // Rows that entered the band: around the reader, through `keep`'s floor, not in a chunk the
    // client kept and not listed (an arrival, or a row a changed chunk brought), nearest first.
    let covered = covered_rows(ask.chunks, prefix_of(order, kept));
    let band_end = floor.max(focus.saturating_add(BAND_ROWS / 2 + 1)).min(kept);
    let mut band: Vec<usize> = (focus.saturating_sub(BAND_ROWS / 2)..band_end)
        .filter(|place| {
            !covered.get(*place).copied().unwrap_or(false)
                && !is_listed(*place)
                && !taken.contains(place)
        })
        .collect();
    band.sort_by_key(|place| (near(*place), *place));
    band.truncate(BAND_ROWS);
    for place in band {
        taken.insert(place);
        wanted.push(candidate(place, false));
    }
    // The page, in order.
    for place in kept..page_end {
        wanted.push(candidate(place, true));
    }
    // The budget: a body the client holds as it is costs nothing.
    let sizes: Vec<(usize, bool)> = wanted
        .iter()
        .map(|row| (if row.current { 0 } else { row.bytes.len() }, row.page))
        .collect();
    let fit = fit_bodies(&sizes, WINDOW_ROW_BYTES);
    let mut count = kept.saturating_add(fit.page).min(total);
    let mut segments = segments(ask.chunks, prefix_of(order, count));
    // The reply's bound: ids past it wait for the next page, but never a row through the floor.
    if ids_bytes(segments.as_deref()) > REPLY_IDS_BYTES {
        count = cut_for_ids(ask.chunks, prefix_of(order, count), floor);
        segments = self::segments(ask.chunks, prefix_of(order, count));
    }
    let in_window =
        |place: usize| place < count || sticky.contains(&place) || needed.contains(&place);
    let place_of = |place: usize| {
        if place < count {
            Place::Prefix
        } else if sticky.contains(&place) {
            Place::Sticky
        } else {
            Place::Needed
        }
    };
    let sent: HashSet<usize> = fit.send.iter().copied().collect();
    let mut bodies = Vec::new();
    let mut stale = Vec::new();
    for (index, row) in wanted.into_iter().enumerate() {
        if row.current || !in_window(row.at) {
            continue;
        }
        if sent.contains(&index) {
            let place = place_of(row.at);
            bodies.push(Body { at: row.at, bytes: row.bytes, digest: row.digest, place });
        } else if !row.page || sticky.contains(&row.at) || needed.contains(&row.at) {
            // A page row past the page's end is simply not in the window yet; a sticky or needed
            // one there is, so it is stale.
            stale.push(row.at);
        }
    }
    let left: Vec<(String, Left)> = listed_order
        .iter()
        .filter_map(|id| match at.get(id) {
            Some(place) if in_window(*place) => None,
            Some(_) => Some(((*id).to_owned(), Left::Outside)),
            None if exists(id) => Some(((*id).to_owned(), Left::Filtered)),
            None => Some(((*id).to_owned(), Left::Closed)),
        })
        .collect();
    let sticky_changed = ask.sticky_digest != Some(listing.sticky_digest);
    let groups_changed = ask.groups_digest != Some(listing.groups_digest);
    let unchanged = limit == 0
        && segments.is_none()
        && bodies.is_empty()
        && stale.is_empty()
        && left.is_empty()
        && !sticky_changed
        && !groups_changed
        && count == ask.held.count
        && ask.held.complete == (count == total);
    Composed {
        unchanged,
        segments,
        bodies,
        stale,
        left,
        count,
        total,
        sticky_changed,
        groups_changed,
        built,
    }
}

/// The first `count` rows of `order` (all of it when `count` passes its end).
fn prefix_of<'o, 'a>(order: &'o [&'a str], count: usize) -> &'o [&'a str] {
    order.get(..count).unwrap_or(order)
}

/// For each place of `prefix`, whether a chunk the client sent and `prefix` keeps covers it.
fn covered_rows(chunks: &[Chunk], prefix: &[&str]) -> Vec<bool> {
    let mut covered = vec![false; prefix.len()];
    for (start, (_, rows)) in kept_runs(chunks, prefix) {
        covered.iter_mut().skip(start).take(rows).for_each(|row| *row = true);
    }
    covered
}

/// The bytes the ids of `segments` take on the wire (each id quoted, with a comma).
fn ids_bytes(segments: Option<&[Segment]>) -> usize {
    segments
        .unwrap_or_default()
        .iter()
        .map(|segment| match segment {
            Segment::Chunks { .. } => 16,
            Segment::Ids(ids) => ids.iter().map(|id| id.len().saturating_add(3)).sum(),
        })
        .fold(0, usize::saturating_add)
}

/// The longest start of `prefix` whose uncovered ids fit [`REPLY_IDS_BYTES`], and never shorter
/// than `floor` (the reader's rows go whatever they cost).
fn cut_for_ids(chunks: &[Chunk], prefix: &[&str], floor: usize) -> usize {
    let covered = covered_rows(chunks, prefix);
    let mut bytes = 0usize;
    for ((place, id), covered) in prefix.iter().enumerate().zip(covered) {
        if !covered {
            bytes = bytes.saturating_add(id.len().saturating_add(3));
        }
        if bytes > REPLY_IDS_BYTES {
            return place.max(floor.min(prefix.len()));
        }
    }
    prefix.len()
}

#[cfg(test)]
#[path = "list_window_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "list_window_chunk_tests.rs"]
mod chunk_tests;
