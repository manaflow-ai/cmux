//! The phone's side of the stateless list window a Mac pages (`list-workspaces {window}`,
//! `list-notifications {window}`, `home-inbox {window}`; paging design r3, sections 3, 5 and 8).
//!
//! The phone holds, per list and per Mac:
//! - the list's prefix down to where it read, as ids in the daemon's order;
//! - for each row whose body it holds, the daemon's digest of that body (a row it holds by id
//!   only is a placeholder until a read brings its body);
//! - the daemon's sticky rows (Needs You, Pinned, Home) and the rows its `need` asked for.
//!
//! Each read sends that state compactly (the prefix as hashed 64-row chunks, the rows to check
//! as `[id, digest]`, where the reader is as `keep`), and [`PagedWindow::apply`] turns the
//! daemon's answer into the new state and into the edits the list applies (removals, inserts,
//! moves, bodies in place) plus, for a page read, the rows the list appends. Nothing about the
//! rows is decided here: the order, the sticky set and the bodies are the daemon's. What is
//! decided here is what to send, whether a reply still applies (one read in flight, on the line
//! it was asked on), and the one local rule the design allows: a held row enters or leaves
//! Needs You at once, before the read that confirms it (r2 review M7).

use std::collections::{HashMap, HashSet};
use std::ops::Range;

use serde_json::{Map, Value, json};

use crate::edits::{self, Edit};
use crate::wire::{self, WireError};

/// New prefix rows a page reads.
pub const DEFAULT_PAGE: usize = 40;
/// The most new prefix rows one read may ask for.
pub const MAX_PAGE: usize = 200;
/// The band: the held rows around the reader whose bodies are checked, both sides together.
pub const BAND_ROWS: usize = 200;
/// The most rows a request lists (the daemon refuses more).
pub const MAX_ROWS: usize = 512;
/// The most ids a request's `need` names, in all.
pub const MAX_NEED: usize = 64;
/// The top rows a refresh reads again whatever their digests.
pub const REFRESH_ROWS: usize = 40;
/// A placeholder this close to the rows on screen reads its body at once.
pub const NEAR_ROWS: usize = 20;
/// About how many rows show under the reader's top row (the visible range for "near").
pub const SCREEN_ROWS: usize = 20;
/// Check reads start at most this often unless one is urgent.
pub const CHECK_SPACING_MS: u64 = 250;
/// The sticky reason the phone may set locally.
pub const NEEDS_YOU: &str = "needs_you";

/// The request keys the window owns; a list's own parameters may not use them.
const RESERVED: [&str; 11] = [
    "limit",
    "count",
    "total",
    "anchor",
    "complete",
    "keep",
    "prefix",
    "rows",
    "need",
    "sticky_digest",
    "groups_digest",
];
/// The reply keys the window reads; the rest are kept for the list ([`PagedWindow::extras`]).
const CONSUMED: [&str; 15] = [
    "unchanged",
    "prefix",
    "rows",
    "stale",
    "left",
    "sticky",
    "needed",
    "count",
    "anchor",
    "more",
    "total",
    "registry_id",
    "generation",
    "sticky_digest",
    "groups_digest",
];

/// How a list draws its window.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Layout {
    /// The sticky rows first, in the daemon's sticky order, then the prefix without them
    /// (Workspaces: Needs You, Pinned, Home, then Recent; Home: pins, then the rest).
    StickyFirst,
    /// The prefix as it is; sticky rows past it are held beside the list, not drawn in it (the
    /// Feed's ledger, whose sticky rows are pending prompts the Feed shows by its own rules).
    Prefix,
}

/// One list's settings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    /// The key of a row's id in its body: `resource_id` for workspaces, `id` for notifications
    /// and conversations.
    pub id_key: String,
    pub layout: Layout,
    /// New prefix rows a page reads (at most [`MAX_PAGE`]).
    pub page: usize,
}

impl Config {
    pub fn workspaces() -> Self {
        Self { id_key: "resource_id".into(), layout: Layout::StickyFirst, page: DEFAULT_PAGE }
    }

    pub fn notifications() -> Self {
        Self { id_key: "id".into(), layout: Layout::Prefix, page: DEFAULT_PAGE }
    }

    pub fn home() -> Self {
        Self { id_key: "id".into(), layout: Layout::StickyFirst, page: DEFAULT_PAGE }
    }
}

/// What a read asks for. The order is how much a read covers: a later kind does what an earlier
/// one would.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum ReadKind {
    /// The rows that entered the band since they were last checked (the reader scrolled).
    Band,
    /// Every held row the phone checks: sticky, needed and the band (an event, a reconnect).
    Check,
    /// The next page past the prefix.
    Page,
    /// A check that also reads the top rows' bodies again (pull to refresh).
    Refresh,
    /// The first window (nothing held).
    First,
}

/// The read a call asks for next, if any, and whether it should skip the coalescing wait.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Want {
    pub read: Option<ReadKind>,
    pub urgent: bool,
}

impl Want {
    pub const NONE: Self = Self { read: None, urgent: false };

    fn of(kind: ReadKind, urgent: bool) -> Self {
        Self { read: Some(kind), urgent }
    }

    fn or(self, other: Self) -> Self {
        match (self.read, other.read) {
            (None, _) => other,
            (_, None) => self,
            (Some(a), Some(b)) => Self { read: Some(a.max(b)), urgent: self.urgent || other.urgent },
        }
    }
}

/// A request to send: the `window` object for the list's command, as JSON.
#[derive(Debug, Clone, PartialEq)]
pub struct Read {
    pub seq: u64,
    pub kind: ReadKind,
    pub window: Value,
}

/// Where a body belongs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Place {
    Prefix,
    Sticky,
    Needed,
}

impl Place {
    fn parse(text: Option<&str>) -> Self {
        match text {
            Some("sticky") => Self::Sticky,
            Some("needed") => Self::Needed,
            _ => Self::Prefix,
        }
    }
}

/// A row's body as the reply sent it (the row's JSON, with its `digest` and `place`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Body {
    pub id: String,
    pub place: Place,
    pub json: String,
}

/// What became of a reply.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// The reply changed the window; its edits apply.
    Applied,
    /// Nothing the phone holds changed.
    Unchanged,
    /// It answered a read that is no longer the one in flight (another line, a later read):
    /// nothing applied.
    Dropped,
    /// The reply has no `window`: this Mac does not page this list; the caller keeps today's
    /// whole-list path for it.
    NotPaged,
    /// The window was dropped (another registry, or a reply that does not fit what the phone
    /// held) and is read again from the start: every drawn row is removed, and the first window's
    /// rows come as inserts.
    Reset(String),
    /// The reply could not be read at all.
    Failed(String),
}

/// A reply applied.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Applied {
    pub outcome: Outcome,
    /// The drawn order's edits, in order.
    pub edits: Vec<Edit>,
    /// A page read's new rows at the end of the drawn order, for the list to append (bodies, or
    /// placeholders for rows whose bodies did not fit).
    pub page: Vec<String>,
    /// Every body the reply carried: of drawn rows (by id, for the edits and the page), and of
    /// rows held beside the list (needed rows, sticky rows a [`Layout::Prefix`] list does not draw).
    pub bodies: Vec<Body>,
    /// Rows the request listed that left the window, with the daemon's reason (`closed`,
    /// `filtered`, `outside`, `cleared`, `gone`).
    pub left: Vec<(String, String)>,
    /// The `position` the read was begun with: events after it apply again on top of the reply.
    pub position: u64,
    /// The read to start next.
    pub next: Want,
}

impl Applied {
    fn bare(outcome: Outcome, position: u64, next: Want) -> Self {
        Self {
            outcome,
            edits: Vec::new(),
            page: Vec::new(),
            bodies: Vec::new(),
            left: Vec::new(),
            position,
            next,
        }
    }
}

/// Where a held row is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RowPlace {
    /// A sticky row, with its reason (`needs_you`, `pinned`, `home`, ...).
    Sticky(String),
    Prefix,
    Needed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Overlay {
    on: bool,
    /// The first read that sees this change on the daemon: a reply to it or a later read replaces
    /// the local change with the daemon's sticky list.
    since: u64,
}

#[derive(Debug, Clone)]
struct Flight {
    seq: u64,
    line: u64,
    kind: ReadKind,
    listed: Vec<String>,
    position: u64,
}

/// One list's window from one Mac.
#[derive(Debug, Clone)]
pub struct PagedWindow {
    config: Config,
    registry: Option<String>,
    /// A window was applied: reads are checks and pages, not a first window.
    loaded: bool,
    /// The list has drawn this window's rows (a first window after a reset comes as inserts).
    delivered: bool,
    prefix: Vec<String>,
    at: HashMap<String, usize>,
    complete: bool,
    total: usize,
    /// The daemon's digest of each body the phone holds, for rows in the window.
    digests: HashMap<String, u64>,
    sticky: Vec<(String, String)>,
    /// `sticky` by id.
    sticky_why: HashMap<String, String>,
    sticky_digest: Option<String>,
    groups_digest: Option<String>,
    need: Map<String, Value>,
    needed: Map<String, Value>,
    needed_rows: Vec<String>,
    params: Map<String, Value>,
    extras: Map<String, Value>,
    reader: Option<String>,
    /// Band rows checked since they entered the band.
    checked: HashSet<String>,
    /// Rows whose new bodies did not fit a reply: listed again by the next read.
    stale: HashSet<String>,
    overlay: HashMap<String, Overlay>,
    line: u64,
    next_seq: u64,
    flight: Option<Flight>,
    queued: Option<ReadKind>,
    last_check_ms: Option<u64>,
}

impl PagedWindow {
    pub fn new(config: Config) -> Self {
        Self {
            config,
            registry: None,
            loaded: false,
            delivered: false,
            prefix: Vec::new(),
            at: HashMap::new(),
            complete: false,
            total: 0,
            digests: HashMap::new(),
            sticky: Vec::new(),
            sticky_why: HashMap::new(),
            sticky_digest: None,
            groups_digest: None,
            need: Map::new(),
            needed: Map::new(),
            needed_rows: Vec::new(),
            params: Map::new(),
            extras: Map::new(),
            reader: None,
            checked: HashSet::new(),
            stale: HashSet::new(),
            overlay: HashMap::new(),
            line: 0,
            next_seq: 1,
            flight: None,
            queued: None,
            last_check_ms: None,
        }
    }

    // MARK: What the list reads

    /// The rows the list draws, top to bottom.
    pub fn drawn(&self) -> Vec<String> {
        match self.config.layout {
            Layout::Prefix => self.prefix.clone(),
            Layout::StickyFirst => {
                let sticky = self.effective_sticky();
                let ids: HashSet<&str> = sticky.iter().map(|(id, _)| id.as_str()).collect();
                let mut drawn: Vec<String> = sticky.iter().map(|(id, _)| id.clone()).collect();
                drawn.extend(self.prefix.iter().filter(|id| !ids.contains(id.as_str())).cloned());
                drawn
            }
        }
    }

    /// Where a row is held, if it is (O(1): a list asks it for every row it draws).
    pub fn place_of(&self, id: &str) -> Option<RowPlace> {
        let why = self.sticky_why.get(id);
        match self.overlay.get(id) {
            Some(change) if change.on => return Some(RowPlace::Sticky(NEEDS_YOU.to_owned())),
            Some(_) => {
                if let Some(why) = why.filter(|why| *why != NEEDS_YOU) {
                    return Some(RowPlace::Sticky(why.clone()));
                }
            }
            None => {
                if let Some(why) = why {
                    return Some(RowPlace::Sticky(why.clone()));
                }
            }
        }
        if self.at.contains_key(id) {
            return Some(RowPlace::Prefix);
        }
        self.needed_rows.iter().any(|row| row == id).then_some(RowPlace::Needed)
    }

    /// The sticky rows with their reasons, in the daemon's order, with the local Needs You changes.
    pub fn sticky(&self) -> Vec<(String, String)> {
        self.effective_sticky()
    }

    /// The held prefix, in the daemon's order.
    pub fn prefix(&self) -> &[String] {
        &self.prefix
    }

    /// The daemon's digest of the body held for `id` (`None`: a placeholder or not held).
    pub fn digest(&self, id: &str) -> Option<u64> {
        self.digests.get(id).copied()
    }

    /// Which row holds the id `key` of kind `kind` (`workspaces`, `surfaces`, `tabs`, `sessions`):
    /// `None` before a reply answered it, `Some(None)` when no row does.
    pub fn needed(&self, kind: &str, key: &str) -> Option<Option<String>> {
        let answer = self.needed.get(kind)?.get(key)?;
        Some(answer.as_str().map(str::to_owned))
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    pub fn count(&self) -> usize {
        self.prefix.len()
    }

    /// The list's length at the last reply.
    pub fn total(&self) -> usize {
        self.total
    }

    /// Rows past the prefix exist.
    pub fn more(&self) -> bool {
        self.loaded && !self.complete
    }

    pub fn registry_id(&self) -> Option<&str> {
        self.registry.as_deref()
    }

    /// The reply fields the window does not read itself (`edges`, `folders`, `groups`,
    /// `sticky_total`, `needs_you_total`, `oldest`, ...), as the last reply that had each sent it.
    pub fn extras(&self) -> &Map<String, Value> {
        &self.extras
    }

    // MARK: What the list tells it

    /// The line the list's command goes over now. A new line drops the read in flight (its
    /// reply would be another line's) and asks for one check.
    pub fn set_line(&mut self, line: u64) -> Want {
        if line == self.line {
            return Want::NONE;
        }
        self.line = line;
        self.flight = None;
        self.queued = None;
        if self.loaded { Want::of(ReadKind::Check, true) } else { Want::NONE }
    }

    /// The row the reader's top is on (a drawn id). Asks for a band read when rows entered the
    /// band unchecked: at once when a placeholder is near the rows on screen.
    pub fn reading(&mut self, row: Option<&str>) -> Want {
        self.reader = row.map(str::to_owned);
        if !self.loaded {
            return Want::NONE;
        }
        let band = self.band();
        let prefix = &self.prefix;
        let at = &self.at;
        self.checked.retain(|id| at.get(id).is_some_and(|place| band.contains(place)));
        let focus = self.focus_at();
        let near = focus.saturating_sub(NEAR_ROWS)..(focus + SCREEN_ROWS + NEAR_ROWS).min(prefix.len());
        let mut want = Want::NONE;
        for place in band {
            let id = &prefix[place];
            let placeholder = !self.digests.contains_key(id);
            if placeholder && near.contains(&place) {
                return Want::of(ReadKind::Band, true);
            }
            if placeholder || !self.checked.contains(id) {
                want = Want::of(ReadKind::Band, false);
            }
        }
        want
    }

    /// The ids whose rows the window must hold (`{"workspaces": [...], "surfaces": [...],
    /// "tabs": [...], "sessions": [...]}`, at most [`MAX_NEED`] in all): an open page, a link's
    /// target. A change reads at once.
    pub fn set_need(&mut self, need: &Value) -> Result<Want, String> {
        let need = need.as_object().ok_or("need is not an object")?;
        let mut ids = 0;
        for (kind, list) in need {
            let list = list.as_array().ok_or_else(|| format!("need.{kind} is not a list"))?;
            if list.iter().any(|id| !id.is_string() && !id.is_number()) {
                return Err(format!("need.{kind} holds something that is not an id"));
            }
            ids += list.len();
        }
        if ids > MAX_NEED {
            return Err(format!("need names {ids} ids; at most {MAX_NEED}"));
        }
        if *need == self.need {
            return Ok(Want::NONE);
        }
        self.need = need.clone();
        Ok(if self.loaded { Want::of(ReadKind::Check, true) } else { Want::NONE })
    }

    /// The list's own request fields (`query`, `filter`, `group_by`, `shape`, `pending_sessions`,
    /// `match_sessions`, `open_only`, ...), sent with every read. A change starts a check; a new
    /// query or filter is a different list, so it belongs in a window of its own.
    pub fn set_params(&mut self, params: &Value) -> Result<Want, String> {
        let params = params.as_object().ok_or("params is not an object")?;
        if let Some(key) = params.keys().find(|key| RESERVED.contains(&key.as_str())) {
            return Err(format!("params may not set the window's own {key:?}"));
        }
        if *params == self.params {
            return Ok(Want::NONE);
        }
        self.params = params.clone();
        Ok(if self.loaded { Want::of(ReadKind::Check, false) } else { Want::NONE })
    }

    /// A held row entered (`on`) or left Needs You on the phone's own evidence (an agent became
    /// blocked; the blocked tab exited or closed): the row moves at once, and a check confirms it.
    /// A row the window does not hold moves nothing and reads at once.
    pub fn needs_you(&mut self, row: &str, on: bool) -> (Vec<Edit>, Want) {
        if !self.loaded {
            return (Vec::new(), Want::NONE);
        }
        let held = self.at.contains_key(row)
            || self.sticky_why.contains_key(row)
            || self.needed_rows.iter().any(|id| id == row);
        if !held {
            return (Vec::new(), Want::of(ReadKind::Check, true));
        }
        let before = self.drawn();
        self.overlay.insert(row.to_owned(), Overlay { on, since: self.next_seq });
        let (edits, _) = edits::diff(&before, &self.drawn(), false);
        (edits, Want::of(ReadKind::Check, false))
    }

    /// The list lost these rows' bodies (its spill dropped them): they are placeholders until a
    /// read brings them, at once when they are in the band.
    pub fn forget(&mut self, rows: &[String]) -> Want {
        let band = self.band();
        let mut want = Want::NONE;
        for id in rows {
            self.digests.remove(id);
            self.checked.remove(id);
            if self.at.get(id).is_some_and(|place| band.contains(place)) {
                want = Want::of(ReadKind::Band, true);
            }
        }
        want
    }

    /// Drops the window (a new list model starts on it): the rows it drew, for the list to
    /// remove, and nothing held. The line, `need` and parameters stay.
    pub fn reset(&mut self) -> Vec<String> {
        let drawn = self.drawn();
        let keep = (self.config.clone(), self.need.clone(), self.params.clone(), self.line, self.next_seq);
        *self = Self::new(keep.0);
        (self.need, self.params, self.line, self.next_seq) = (keep.1, keep.2, keep.3, keep.4);
        drawn
    }

    /// How long to wait before a check read starts: none when urgent, else what is left of
    /// [`CHECK_SPACING_MS`] since the last one.
    pub fn check_delay(&self, urgent: bool, now_ms: u64) -> u64 {
        if urgent {
            return 0;
        }
        self.last_check_ms.map_or(0, |last| (last + CHECK_SPACING_MS).saturating_sub(now_ms))
    }

    // MARK: Reads

    /// The request for a read of `kind` (a first window when nothing is held), or `None` while
    /// another read is in flight: a check asked for then is queued and comes back in that read's
    /// [`Applied::next`]. `position` is the caller's event position (see [`Applied::position`]).
    pub fn begin(&mut self, kind: ReadKind, position: u64, now_ms: u64) -> Option<Read> {
        if self.flight.is_some() {
            if kind != ReadKind::Page && kind != ReadKind::First {
                self.queued = self.queued.max(Some(kind));
            }
            return None;
        }
        let kind = if self.loaded { kind } else { ReadKind::First };
        if self.queued.is_some_and(|queued| kind >= queued && kind != ReadKind::Page) {
            self.queued = None;
        }
        let listed = self.listed(kind);
        let limit = match kind {
            ReadKind::First | ReadKind::Page => self.config.page.clamp(1, MAX_PAGE),
            _ => 0,
        };
        let mut window = Map::new();
        window.insert("limit".into(), json!(limit));
        window.insert("count".into(), json!(self.prefix.len()));
        window.insert("complete".into(), json!(self.loaded && self.complete));
        if self.loaded {
            // The list's length at the last reply: a check whose list grew or shrank is not
            // `unchanged` (the daemon's `Held::total`).
            window.insert("total".into(), json!(self.total));
        }
        if let Some(anchor) = self.prefix.last() {
            window.insert("anchor".into(), json!(anchor));
        }
        if let Some(keep) = self.keep() {
            window.insert("keep".into(), keep);
        }
        let chunks: Vec<Value> = wire::chunks_of(&self.prefix).iter().map(wire::Chunk::wire).collect();
        window.insert("prefix".into(), Value::Array(chunks));
        let rows: Vec<Value> =
            listed.iter().map(|(id, digest)| json!([id, digest.map(wire::digest_text)])).collect();
        window.insert("rows".into(), Value::Array(rows));
        if !self.need.is_empty() {
            window.insert("need".into(), Value::Object(self.need.clone()));
        }
        if let Some(digest) = &self.sticky_digest {
            window.insert("sticky_digest".into(), json!(digest));
        }
        if let Some(digest) = &self.groups_digest {
            window.insert("groups_digest".into(), json!(digest));
        }
        for (key, value) in &self.params {
            window.insert(key.clone(), value.clone());
        }
        let seq = self.next_seq;
        self.next_seq += 1;
        if matches!(kind, ReadKind::Band | ReadKind::Check | ReadKind::Refresh) {
            self.last_check_ms = Some(now_ms);
        }
        self.flight = Some(Flight {
            seq,
            line: self.line,
            kind,
            listed: listed.into_iter().map(|(id, _)| id).collect(),
            position,
        });
        Some(Read { seq, kind, window: Value::Object(window) })
    }

    /// The read `seq` failed (no reply): the next read may start.
    pub fn fail(&mut self, seq: u64) -> Want {
        if self.flight.as_ref().is_some_and(|flight| flight.seq == seq) {
            self.flight = None;
            return self.queued.take().map_or(Want::NONE, |kind| Want::of(kind, false));
        }
        Want::NONE
    }

    /// Applies the daemon's reply to read `seq` (the list command's whole reply; the window is its
    /// `window` object).
    pub fn apply(&mut self, seq: u64, reply: &str) -> Applied {
        let Some(flight) = self.flight.take_if(|flight| flight.seq == seq) else {
            return Applied::bare(Outcome::Dropped, 0, Want::NONE);
        };
        let position = flight.position;
        if flight.line != self.line {
            return Applied::bare(Outcome::Dropped, position, Want::of(ReadKind::Check, true));
        }
        let reply: Value = match serde_json::from_str(reply) {
            Ok(reply) => reply,
            Err(error) => {
                let next = self.queued.take().map_or(Want::NONE, |kind| Want::of(kind, false));
                return Applied::bare(
                    Outcome::Failed(format!("the reply is not JSON: {error}")),
                    position,
                    next,
                );
            }
        };
        let window = match reply.get("window") {
            None => return Applied::bare(Outcome::NotPaged, position, Want::NONE),
            Some(Value::Object(window)) => window,
            Some(_) => return self.reset_after(position, "the reply's window is not an object".into()),
        };
        let registry = window
            .get("registry_id")
            .or_else(|| reply.get("registry_id"))
            .and_then(Value::as_str)
            .map(str::to_owned);
        if let (Some(new), Some(old)) = (&registry, &self.registry)
            && new != old
        {
            return self.reset_after(position, format!("registry {old} became {new}"));
        }
        if window.get("unchanged").and_then(Value::as_bool) == Some(true) {
            return self.apply_unchanged(&flight);
        }
        match self.apply_window(&flight, window, registry) {
            Ok(applied) => applied,
            Err(error) => self.reset_after(position, error.0),
        }
    }

    // MARK: Internals

    fn apply_unchanged(&mut self, flight: &Flight) -> Applied {
        let before = self.drawn();
        self.overlay.retain(|_, change| change.since > flight.seq);
        self.mark_checked(&flight.listed);
        let (edits, _) = edits::diff(&before, &self.drawn(), false);
        let next = self.queued.take().map_or(Want::NONE, |kind| Want::of(kind, false));
        Applied { edits, ..Applied::bare(Outcome::Unchanged, flight.position, next) }
    }

    fn apply_window(
        &mut self,
        flight: &Flight,
        window: &Map<String, Value>,
        registry: Option<String>,
    ) -> Result<Applied, WireError> {
        let before = self.drawn();
        let prefix = match window.get("prefix") {
            Some(segments) => wire::expand(&self.prefix, &wire::parse_segments(segments)?)?,
            None => self.prefix.clone(),
        };
        if let Some(count) = window.get("count").and_then(Value::as_u64)
            && count as usize != prefix.len()
        {
            return Err(WireError(format!("count {count} but the prefix has {} rows", prefix.len())));
        }
        let mut at = HashMap::with_capacity(prefix.len());
        for (place, id) in prefix.iter().enumerate() {
            if at.insert(id.clone(), place).is_some() {
                return Err(WireError(format!("{id} is twice in the prefix")));
            }
        }
        let sticky = match window.get("sticky") {
            Some(list) => Some(pairs(list, "sticky")?),
            None => None,
        };
        let left = match window.get("left") {
            Some(list) => pairs(list, "left")?,
            None => Vec::new(),
        };
        let stale: HashSet<String> = match window.get("stale") {
            Some(list) => strings(list, "stale")?.into_iter().collect(),
            None => HashSet::new(),
        };
        let mut bodies = Vec::new();
        let mut digests = Vec::new();
        for row in window.get("rows").and_then(Value::as_array).into_iter().flatten() {
            let id = row
                .get(&self.config.id_key)
                .and_then(Value::as_str)
                .ok_or_else(|| WireError(format!("a row has no {}", self.config.id_key)))?;
            let digest = row
                .get("digest")
                .and_then(Value::as_str)
                .and_then(wire::parse_digest)
                .ok_or_else(|| WireError(format!("row {id} has no digest")))?;
            let place = Place::parse(row.get("place").and_then(Value::as_str));
            digests.push((id.to_owned(), digest));
            bodies.push(Body { id: id.to_owned(), place, json: row.to_string() });
        }

        // The reply fits: take it.
        self.prefix = prefix;
        self.at = at;
        if let Some(sticky) = sticky {
            self.sticky_why = sticky.iter().cloned().collect();
            self.sticky = sticky;
        }
        for (key, slot) in
            [("sticky_digest", &mut self.sticky_digest), ("groups_digest", &mut self.groups_digest)]
        {
            if let Some(digest) = window.get(key).and_then(Value::as_str) {
                *slot = Some(digest.to_owned());
            }
        }
        if let Some(Value::Object(needed)) = window.get("needed") {
            self.needed = needed.clone();
            let mut rows: Vec<String> = Vec::new();
            for answers in needed.values().filter_map(Value::as_object) {
                for row in answers.values().filter_map(Value::as_str) {
                    if !rows.iter().any(|held| held == row) {
                        rows.push(row.to_owned());
                    }
                }
            }
            self.needed_rows = rows;
        }
        if let Some(total) = window.get("total").and_then(Value::as_u64) {
            self.total = total as usize;
        }
        self.complete = match window.get("more").and_then(Value::as_bool) {
            Some(more) => !more,
            None => self.prefix.len() >= self.total,
        };
        if registry.is_some() {
            self.registry = registry;
        }
        for (key, value) in window {
            if !CONSUMED.contains(&key.as_str()) {
                self.extras.insert(key.clone(), value.clone());
            }
        }
        for (id, digest) in digests {
            self.digests.insert(id, digest);
        }
        self.stale = stale;
        let held: HashSet<String> = self
            .prefix
            .iter()
            .chain(self.sticky.iter().map(|(id, _)| id))
            .chain(&self.needed_rows)
            .cloned()
            .collect();
        self.digests.retain(|id, _| held.contains(id));
        self.stale.retain(|id| held.contains(id));
        self.overlay.retain(|id, change| change.since > flight.seq && held.contains(id));
        self.mark_checked(&flight.listed);
        self.loaded = true;

        let after = self.drawn();
        let as_page = flight.kind == ReadKind::Page || (flight.kind == ReadKind::First && !self.delivered);
        let (mut edits, page) = edits::diff(&before, &after, as_page);
        self.delivered = true;
        let was: HashSet<&str> = before.iter().map(String::as_str).collect();
        let now: HashSet<&str> = after.iter().map(String::as_str).collect();
        let updated: Vec<String> = bodies
            .iter()
            .filter(|body| was.contains(body.id.as_str()) && now.contains(body.id.as_str()))
            .map(|body| body.id.clone())
            .collect();
        if !updated.is_empty() {
            edits.push(Edit::Update(updated));
        }
        let mut next = self.queued.take().map_or(Want::NONE, |kind| Want::of(kind, false));
        if !self.stale.is_empty() {
            next = next.or(Want::of(ReadKind::Check, false));
        }
        Ok(Applied { outcome: Outcome::Applied, edits, page, bodies, left, position: flight.position, next })
    }

    fn reset_after(&mut self, position: u64, why: String) -> Applied {
        let delivered = self.delivered;
        let drawn = self.reset();
        self.delivered = delivered;
        let edits = if drawn.is_empty() { Vec::new() } else { vec![Edit::Remove(drawn)] };
        Applied { edits, ..Applied::bare(Outcome::Reset(why), position, Want::of(ReadKind::First, true)) }
    }

    /// The listed band rows that came back current are checked.
    fn mark_checked(&mut self, listed: &[String]) {
        let band = self.band();
        for id in listed {
            let in_band = self.at.get(id).is_some_and(|place| band.contains(place));
            if in_band && self.digests.contains_key(id) && !self.stale.contains(id) {
                self.checked.insert(id.clone());
            }
        }
    }

    /// The rows a read of `kind` lists, with the digests of the bodies held (`None`: send it).
    fn listed(&self, kind: ReadKind) -> Vec<(String, Option<u64>)> {
        let mut listed: Vec<(String, Option<u64>)> = Vec::new();
        if kind == ReadKind::First {
            return listed;
        }
        let mut seen: HashSet<&str> = HashSet::new();
        let mut order: Vec<&str> = Vec::new();
        // Sticky and needed rows always: a read that left them out would get their bodies again.
        order.extend(self.sticky.iter().map(|(id, _)| id.as_str()));
        order.extend(self.needed_rows.iter().map(String::as_str));
        let mut stale: Vec<&str> = self
            .stale
            .iter()
            .map(String::as_str)
            .filter(|id| self.at.contains_key(*id) || self.sticky_why.contains_key(*id))
            .collect();
        stale.sort_unstable();
        order.extend(stale);
        if kind != ReadKind::Page {
            let focus = self.focus_at();
            let mut rows: Vec<usize> = self
                .band()
                .filter(|place| {
                    let id = &self.prefix[*place];
                    kind != ReadKind::Band || !self.digests.contains_key(id) || !self.checked.contains(id)
                })
                .collect();
            rows.sort_by_key(|place| (place.abs_diff(focus), *place));
            order.extend(rows.into_iter().map(|place| self.prefix[place].as_str()));
        }
        for id in order {
            if seen.insert(id) {
                listed.push((id.to_owned(), self.digests.get(id).copied()));
            }
        }
        if kind == ReadKind::Refresh {
            let top: Vec<&str> = self.prefix.iter().take(REFRESH_ROWS).map(String::as_str).collect();
            for row in listed.iter_mut().filter(|(id, _)| top.contains(&id.as_str())) {
                row.1 = None;
            }
            for id in top {
                if seen.insert(id) {
                    listed.push((id.to_owned(), None));
                }
            }
        }
        listed.truncate(MAX_ROWS);
        listed
    }

    /// The reader's top row as a prefix place: a sticky row drawn above the prefix reads as the
    /// prefix's top.
    fn focus_at(&self) -> usize {
        self.reader.as_deref().and_then(|id| self.at.get(id)).copied().unwrap_or(0)
    }

    /// The band: up to [`BAND_ROWS`] prefix places around the reader.
    fn band(&self) -> Range<usize> {
        let focus = self.focus_at();
        let low = focus.saturating_sub(BAND_ROWS / 2);
        let high = (focus + BAND_ROWS / 2).min(self.prefix.len());
        low..high.max(low)
    }

    /// `keep`: the reader's top row, the lowest row drawn or read ahead (the band's lower half),
    /// and how far that is under the top.
    fn keep(&self) -> Option<Value> {
        if self.prefix.is_empty() {
            return None;
        }
        let focus = self.focus_at().min(self.prefix.len() - 1);
        let through = (focus + BAND_ROWS / 2).min(self.prefix.len()) - 1;
        Some(json!({
            "focus": self.prefix[focus],
            "through": self.prefix[through],
            "below": through - focus,
        }))
    }

    /// The daemon's sticky list with the local Needs You changes on top: a row that entered joins
    /// the Needs You rows by its place in the prefix; a row that left leaves them.
    fn effective_sticky(&self) -> Vec<(String, String)> {
        let mut list = self.sticky.clone();
        if self.overlay.is_empty() {
            return list;
        }
        let mut changes: Vec<(&String, &Overlay)> = self.overlay.iter().collect();
        changes.sort_by(|a, b| a.0.cmp(b.0));
        let place = |id: &str| self.at.get(id).copied().unwrap_or(usize::MAX);
        for (id, change) in changes {
            if change.on {
                if list.iter().any(|(row, why)| row == id && why == NEEDS_YOU) {
                    continue;
                }
                list.retain(|(row, _)| row != id);
                let mine = place(id);
                let at = list
                    .iter()
                    .position(|(row, why)| why != NEEDS_YOU || place(row) > mine)
                    .unwrap_or(list.len());
                list.insert(at, (id.clone(), NEEDS_YOU.to_owned()));
            } else {
                list.retain(|(row, why)| !(row == id && why == NEEDS_YOU));
            }
        }
        list
    }
}

/// `[[id, text], ...]`.
fn pairs(value: &Value, what: &str) -> Result<Vec<(String, String)>, WireError> {
    let list = value.as_array().ok_or_else(|| WireError(format!("{what} is not a list")))?;
    list.iter()
        .map(|pair| {
            let pair = pair.as_array().filter(|pair| pair.len() == 2);
            pair.and_then(|pair| Some((pair[0].as_str()?.to_owned(), pair[1].as_str()?.to_owned())))
                .ok_or_else(|| WireError(format!("{what} holds something that is not [id, text]")))
        })
        .collect()
}

/// `[id, ...]`.
fn strings(value: &Value, what: &str) -> Result<Vec<String>, WireError> {
    let list = value.as_array().ok_or_else(|| WireError(format!("{what} is not a list")))?;
    list.iter()
        .map(|id| id.as_str().map(str::to_owned).ok_or_else(|| WireError(format!("{what} holds a non-id"))))
        .collect()
}

#[cfg(test)]
#[path = "paged_window_tests.rs"]
mod tests;
