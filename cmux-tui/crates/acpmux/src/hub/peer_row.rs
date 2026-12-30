//! Part of `Hub`; see `hub/mod.rs`. A peer's session row as this daemon keeps it
//! (`RemoteSession::summary`): its JSON text, compact, and the few fields read hot (its id, name,
//! status, times, asks and tags pair), never a JSON tree. A tree of one row is several times its
//! text (a map per object, 640 bytes a leaf): the god fixture's mirrored rows held 166 MB of the
//! daemon's 229 MB heap peak as trees (2026-11-13). A list copies the text into its reply
//! ([`PeerRow::listed`]); a reader that needs the whole row parses it then ([`PeerRow::value`]).
//!
//! The members a list writes itself (`stale`, `peerState`) or leaves out or cuts without tools
//! (`tools`, `toolsMutable`, `timeBreakdown`, `title`), and `tags` (read on demand), are kept apart from the rest,
//! so a list writes the row with no parse and no member twice.

use super::*;
use cmux_tui_util::sort::SliceSortErased as _;
use serde_json::value::RawValue;
use std::sync::LazyLock;

#[path = "peer_row_intern.rs"]
mod intern;

/// A member kept apart from the row's other text.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Apart {
    ComposerStatus,
    PeerState,
    Stale,
    Tags,
    /// `timeBreakdown`, which a census row leaves out (`views::CENSUS_LEAVES_OUT`).
    TimeBreakdown,
    Title,
    Tools,
    ToolsMutable,
}

impl Apart {
    fn of(key: &str) -> Option<Self> {
        Some(match key {
            "stale" => Self::Stale,
            "peerState" => Self::PeerState,
            "tags" => Self::Tags,
            "title" => Self::Title,
            "tools" => Self::Tools,
            "toolsMutable" => Self::ToolsMutable,
            "composerStatus" => Self::ComposerStatus,
            super::views::CENSUS_LEAVES_OUT => Self::TimeBreakdown,
            _ => return None,
        })
    }

    fn key(self) -> &'static str {
        match self {
            Self::Stale => "stale",
            Self::PeerState => "peerState",
            Self::Tags => "tags",
            Self::Title => "title",
            Self::Tools => "tools",
            Self::ToolsMutable => "toolsMutable",
            Self::ComposerStatus => "composerStatus",
            Self::TimeBreakdown => super::views::CENSUS_LEAVES_OUT,
        }
    }
}

/// What the hot paths read of a row: paging (`page_first.rs`, `list_guard.rs`), lookups
/// (`peers.rs`, `locate.rs`, `key_route.rs`), the indexes (`remote_rows.rs`) and staleness
/// (`peer_cache.rs`).
#[derive(Clone, Debug, Default)]
struct Hot {
    session_id: Option<Box<str>>,
    name: Option<Box<str>>,
    handle: Option<Box<str>>,
    alias: Option<Box<str>>,
    /// Its `formerNames`; None (no allocation) for a row never renamed.
    former_names: Option<Box<[Box<str>]>>,
    status: Option<Arc<str>>,
    peer: Option<Arc<str>>,
    agent_session_id: Option<Box<str>>,
    family: Option<Arc<str>>,
    harness: Option<Arc<str>>,
    created_at: Option<u64>,
    updated_at: u64,
    pending: u64,
    last_seen: Option<u64>,
    stale: bool,
    roster_placement: bool,
    /// Its `(mux.parent, mux.handle)` tags.
    pair: Option<(Box<str>, Box<str>)>,
    /// Neither a side chat nor started by another chat's agent
    /// (`session_order::top_level_summary`): what `topLevelOnly` keeps, read with no parse.
    top_level: bool,
    /// Its `usageStats` as JSON text, when it carries any: what `_acpmux/usage` sends of the row
    /// (`usage_answer.rs`), read with no parse of the rest.
    usage_stats: Option<Box<str>>,
}

impl Hot {
    fn of(summary: &Value, scratch: &mut Vec<u8>) -> Self {
        let text = |key: &str| summary.get(key).and_then(Value::as_str).map(Box::from);
        let number = |key: &str| summary.get(key).and_then(Value::as_u64);
        Self {
            session_id: text("sessionId"),
            name: text("name"),
            handle: text("handle"),
            alias: summary
                .get("tags")
                .and_then(|tags| tags.get("session.alias"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|alias| !alias.is_empty())
                .map(Box::from),
            former_names: summary
                .get("formerNames")
                .and_then(Value::as_array)
                .map(|names| -> Box<[Box<str>]> {
                    names.iter().filter_map(Value::as_str).map(Box::from).collect()
                })
                .filter(|names| !names.is_empty()),
            status: summary.get("status").and_then(Value::as_str).map(intern::status),
            peer: summary.get("peer").and_then(Value::as_str).map(intern::short),
            agent_session_id: text("agentSessionId"),
            family: summary.get("family").and_then(Value::as_str).map(intern::harness),
            harness: summary.get("harness").and_then(Value::as_str).map(intern::harness),
            created_at: number("createdAt"),
            updated_at: number("updatedAt").unwrap_or_default(),
            pending: number("pendingPermissions").unwrap_or_default(),
            last_seen: number("lastSeen"),
            stale: summary.get("stale") == Some(&Value::Bool(true)),
            roster_placement: summary["workspaceId"].is_string() || summary["tab_link"].is_string(),
            pair: pair_of(summary),
            top_level: crate::session_order::top_level_summary(summary),
            usage_stats: summary
                .get("usageStats")
                .filter(|stats| !stats.is_null())
                .map(|stats| Box::from(json_into(scratch, stats))),
        }
    }
}

// test-hook-allow: immutable empty apart slice sentinel, never a test hook
static EMPTY_APART: LazyLock<Arc<[(Apart, Arc<str>)]>> = LazyLock::new(|| Arc::from([]));
// test-hook-allow: immutable default Hot sentinel, never a test hook
static EMPTY_HOT: LazyLock<Arc<Hot>> = LazyLock::new(|| Arc::new(Hot::default()));

/// A row's `(mux.parent, mux.handle)` tags, as its summary lists them.
fn pair_of(summary: &Value) -> Option<(Box<str>, Box<str>)> {
    let tags = summary.get("tags")?;
    let tag = |key: &str| {
        tags.get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(Box::from)
    };
    Some((tag("mux.parent")?, tag("mux.handle")?))
}

#[derive(Clone, Debug)]
pub struct PeerRow {
    /// `{...}`: every member but those kept apart, in the tree's order. A row that is not an
    /// object is its whole text.
    /// Shared: a clone (a hub event that announces the row, `RemoteRef`) copies no text.
    base: Arc<str>,
    /// The members kept apart, each its value's text (shared so `keeping_tools` and
    /// `keeping_time_breakdown` copy no payload bytes).
    apart: Arc<[(Apart, Arc<str>)]>,
    /// The title a list without tools shows (`views::without_summary_tools`), when it is cut.
    short_title: Option<Arc<str>>,
    /// The `composerStatus` a list without tools shows (`composer_status::census`): None when it
    /// shows none.
    census_status: Option<Arc<str>>,
    /// Hot metadata fields, shared via `Arc` so `PeerRow::clone` (broadcast ring events,
    /// `RemoteSession::clone`, `stale_announced`) copies zero strings and keeps `PeerRow` small.
    hot: Arc<Hot>,
    /// A stale mark not yet written into the text (`PeerRow::stale_announced`): `Some(last_seen)`
    /// reads as `peer_cache::mark_stale` would write the row. Only a hub event holds one, so an
    /// outage announces each row as the row it already has, with no copy of its text.
    mark: Option<Option<u64>>,
}

impl Default for PeerRow {
    fn default() -> Self {
        Self {
            base: intern::empty_str(),
            apart: Arc::clone(&EMPTY_APART),
            short_title: None,
            census_status: None,
            hot: Arc::clone(&EMPTY_HOT),
            mark: None,
        }
    }
}

/// Two rows are the same when their text is: what changed detection compares.
impl PartialEq for PeerRow {
    fn eq(&self, other: &Self) -> bool {
        self.mark == other.mark
            && (Arc::ptr_eq(&self.base, &other.base) || self.base == other.base)
            && (Arc::ptr_eq(&self.apart, &other.apart)
                || (self.apart.len() == other.apart.len()
                    && self
                        .apart
                        .iter()
                        .zip(other.apart.iter())
                        .all(|((w1, v1), (w2, v2))| w1 == w2 && (Arc::ptr_eq(v1, v2) || v1 == v2))))
    }
}

impl From<Value> for PeerRow {
    fn from(summary: Value) -> Self {
        Self::new(&summary)
    }
}

/// A whole `composerStatus` as a census row carries it (`composer_status::census`); None when a
/// census row carries none.
fn census_text(value: &Value, scratch: &mut Vec<u8>) -> Option<Arc<str>> {
    use crate::protocol::composer_status::{ComposerStatus, census};
    let status = <ComposerStatus as serde::Deserialize>::deserialize(value).ok()?;
    census(status).map(|status| intern::short(json_into(scratch, &status)))
}

/// Serializes `value` as compact JSON into `scratch`, returning the UTF-8 slice.
fn json_into<'a>(scratch: &'a mut Vec<u8>, value: &impl serde::Serialize) -> &'a str {
    scratch.clear();
    let _ = serde_json::to_writer(&mut *scratch, value);
    std::str::from_utf8(scratch).unwrap_or_default()
}

/// Appends `s` as a JSON string directly to `out`, avoiding temporary allocations for clean ASCII.
fn push_json_str(out: &mut String, s: &str) {
    if !s.bytes().any(|b| b < 0x20 || b == b'"' || b == b'\\') {
        out.push('"');
        out.push_str(s);
        out.push('"');
        return;
    }
    if let Ok(encoded) = serde_json::to_string(s) {
        out.push_str(&encoded);
    }
}

fn pack_apart(which: Apart, value: &Value, scratch: &mut Vec<u8>) -> Arc<str> {
    match (which, value) {
        (Apart::Stale | Apart::ToolsMutable, Value::Bool(b)) => intern::json_bool(*b),
        (Apart::PeerState, Value::String(state)) => intern::peer_state_json(state)
            .unwrap_or_else(|| intern::short(json_into(scratch, value))),
        (Apart::Tools, Value::Array(items)) if items.is_empty() => intern::json_empty_arr(),
        (Apart::Tools, _) => intern::tools(json_into(scratch, value)),
        (Apart::ComposerStatus | Apart::Stale | Apart::ToolsMutable | Apart::PeerState, _) => {
            intern::short(json_into(scratch, value))
        }
        (Apart::Tags, Value::Object(map)) if map.is_empty() => intern::json_empty_obj(),
        _ => Arc::from(json_into(scratch, value)),
    }
}

fn serialize_base(map: &serde_json::Map<String, Value>, cap: usize) -> Arc<str> {
    let mut base: Vec<u8> = Vec::with_capacity(cap);
    base.push(b'{');
    for (key, value) in map {
        if Apart::of(key).is_some() {
            continue;
        }
        if base.len() > 1 {
            base.push(b',');
        }
        let _ = serde_json::to_writer(&mut base, key);
        base.push(b':');
        let _ = serde_json::to_writer(&mut base, value);
    }
    base.push(b'}');
    String::from_utf8(base).unwrap_or_default().into()
}

impl PeerRow {
    /// `summary`, packed.
    pub fn new(summary: &Value) -> Self {
        super::remote_table::under_writer::built();
        let mut scratch: Vec<u8> = Vec::with_capacity(256);
        let hot = Arc::new(Hot::of(summary, &mut scratch));
        let Some(map) = summary.as_object() else {
            return Self {
                base: Arc::from(json_into(&mut scratch, summary)),
                hot,
                ..Self::default()
            };
        };
        // One buffer for the whole base, sized near its final text: a member is written into
        // it, never through a String of its own (a round of 2000 rows each allocated about two
        // per member, and the daemon's two malloc arenas made every shard wait on them).
        let mut base: Vec<u8> = Vec::with_capacity(512);
        base.push(b'{');
        let mut apart = Vec::new();
        let mut short_title = None;
        let mut census_status = None;
        for (key, value) in map {
            if let Some(which) = Apart::of(key) {
                if let (Apart::Title, Value::String(title)) = (which, value) {
                    let short = super::views::summary_title(title);
                    if short != *title {
                        short_title = Some(Arc::from(json_into(&mut scratch, &short)));
                    }
                }
                if which == Apart::ComposerStatus {
                    census_status = census_text(value, &mut scratch);
                }
                apart.push((which, pack_apart(which, value, &mut scratch)));
                continue;
            }
            if base.len() > 1 {
                base.push(b',');
            }
            let _ = serde_json::to_writer(&mut base, key);
            base.push(b':');
            let _ = serde_json::to_writer(&mut base, value);
        }
        base.push(b'}');
        let base = String::from_utf8(base).unwrap_or_default();
        let apart = if apart.is_empty() { Arc::clone(&EMPTY_APART) } else { apart.into() };
        Self { base: base.into(), apart, short_title, census_status, hot, mark: None }
    }

    /// The row as JSON text: every member, `stale` as `stale` says (else as kept), `peerState`
    /// as `peer_state` says (else as kept), without tools (`tools`, `toolsMutable`, a long title
    /// cut) unless `tools`, and without `timeBreakdown` unless `tools && include_time_breakdown`.
    fn text_with_options(
        &self,
        stale: Option<bool>,
        peer_state: Option<&str>,
        tools: bool,
        include_time_breakdown: bool,
    ) -> String {
        if let Some(last_seen) = self.mark {
            let mut marked = Self { mark: None, ..self.clone() };
            marked.mark_stale(last_seen);
            return marked.text_with_options(stale, peer_state, tools, include_time_breakdown);
        }
        let Some(open) = self.base.strip_suffix('}') else {
            return self.base.to_string();
        };
        let mut extra =
            if stale.is_some() { 14 } else { 0 } + peer_state.map_or(0, |state| 15 + state.len());
        for (which, value) in self.apart.iter() {
            let emitted: &str = match which {
                Apart::Stale if stale.is_some() => continue,
                Apart::PeerState if peer_state.is_some() => continue,
                Apart::Tools | Apart::ToolsMutable if !tools => continue,
                Apart::TimeBreakdown if !tools || !include_time_breakdown => continue,
                Apart::Title if !tools => self.short_title.as_deref().unwrap_or(value),
                Apart::ComposerStatus if !tools => match self.census_status.as_deref() {
                    Some(census) => census,
                    None => continue,
                },
                _ => value,
            };
            extra += which.key().len() + emitted.len() + 4;
        }
        let mut out = String::with_capacity(open.len() + extra + 1);
        out.push_str(open);
        let member = |out: &mut String, key: &str, value: &str| {
            if out.len() > 1 {
                out.push(',');
            }
            out.push('"');
            out.push_str(key);
            out.push_str("\":");
            out.push_str(value);
        };
        if let Some(stale) = stale {
            member(&mut out, "stale", if stale { "true" } else { "false" });
        }
        for (which, value) in self.apart.iter() {
            let value: &str = match which {
                Apart::Stale if stale.is_some() => continue,
                Apart::PeerState if peer_state.is_some() => continue,
                Apart::Tools | Apart::ToolsMutable if !tools => continue,
                Apart::TimeBreakdown if !tools || !include_time_breakdown => continue,
                Apart::Title if !tools => self.short_title.as_deref().unwrap_or(value),
                Apart::ComposerStatus if !tools => match self.census_status.as_deref() {
                    Some(census) => census,
                    None => continue,
                },
                _ => value,
            };
            member(&mut out, which.key(), value);
        }
        if let Some(state) = peer_state {
            if out.len() > 1 {
                out.push(',');
            }
            out.push_str("\"peerState\":");
            push_json_str(&mut out, state);
        }
        out.push('}');
        out
    }

    /// The row as a session list lists it (`peers::listed_remote_row`): `stale` always set,
    /// `peerState` its link's state when known, with tools only when `tools`. No parse.
    pub fn listed(&self, peer_state: Option<&str>, tools: bool) -> String {
        self.text_with_options(Some(self.hot.stale), peer_state, tools, tools)
    }

    /// The whole row as JSON text.
    pub fn text(&self) -> String {
        self.text_with_options(None, None, true, true)
    }

    /// The row a `session_changed` carries: whole with `tools`, else as
    /// `views::without_summary_tools` cuts it (no tools, a long title cut). No parse.
    pub fn changed_text(&self, tools: bool) -> String {
        self.text_with_options(None, None, tools, tools)
    }

    /// [`Self::changed_text`], optionally leaving out `timeBreakdown` even when `tools` is true
    /// (a client that asked for `omitTimeBreakdown`), avoiding copying or parsing up to 512 spans.
    pub fn changed_text_with_options(&self, tools: bool, include_time_breakdown: bool) -> String {
        self.text_with_options(None, None, tools, include_time_breakdown)
    }

    /// The whole row, parsed: for a reader that needs more than the hot fields.
    pub fn value(&self) -> Value {
        serde_json::from_str(&self.text()).unwrap_or(Value::Null)
    }

    /// Its `tags`, parsed.
    pub fn tags(&self) -> Option<Value> {
        let (_, text) = self.apart.iter().find(|(which, _)| *which == Apart::Tags)?;
        serde_json::from_str(text).ok()
    }

    /// Whether it carries tools (`tools` or `toolsMutable`).
    pub(super) fn has_tools(&self) -> bool {
        self.apart.iter().any(|(which, _)| matches!(which, Apart::Tools | Apart::ToolsMutable))
    }

    /// Census notices omit tools. Keeps `previous`'s captured `tools`/`toolsMutable` when this row
    /// omits `tools`, sharing their packed text with no JSON parse or serialize.
    pub(super) fn keeping_tools(mut self, previous: Option<&Self>) -> Self {
        if self.mark.is_none()
            && self.base.ends_with('}')
            && !self.apart.iter().any(|(which, _)| *which == Apart::Tools)
            && let Some(previous) = previous.filter(|p| p.has_tools())
        {
            let mut apart: Vec<(Apart, Arc<str>)> = self
                .apart
                .iter()
                .filter(|(which, _)| {
                    !previous.apart.iter().any(|(pw, _)| {
                        matches!(pw, Apart::Tools | Apart::ToolsMutable) && pw == which
                    })
                })
                .cloned()
                .collect();
            apart.extend(
                previous
                    .apart
                    .iter()
                    .filter(|(which, _)| matches!(which, Apart::Tools | Apart::ToolsMutable))
                    .cloned(),
            );
            apart.sort_by_key_erased(|(which, _)| *which);
            self.apart = apart.into();
        }
        self
    }

    /// This row with `previous`'s `timeBreakdown` when it carries none: a change row carries the
    /// chart once a turn (`time_breakdown::State::row_snapshot`) and a census row never, so the
    /// copy kept here would lose the chart it had at the next row. No parse, no text copy.
    pub(super) fn keeping_time_breakdown(mut self, previous: Option<&Self>) -> Self {
        let chart = |row: &Self| {
            row.apart.iter().find(|(which, _)| *which == Apart::TimeBreakdown).cloned()
        };
        if self.mark.is_none()
            && self.base.ends_with('}')
            && chart(&self).is_none()
            && let Some(kept) = previous.and_then(chart)
        {
            let mut apart: Vec<(Apart, Arc<str>)> =
                self.apart.iter().cloned().chain([kept]).collect();
            apart.sort_by_key_erased(|(which, _)| *which);
            self.apart = apart.into();
        }
        self
    }

    /// Assembles only `base` plus the small apart members (`stale`, `tags`, `title`) read by
    /// `peer_cache::mark_stale` and `views::decide`, skipping multi-kilobyte `tools`,
    /// `timeBreakdown`, `composerStatus`, and `peerState`.
    fn stale_input_text(&self) -> Option<String> {
        let open = self.base.strip_suffix('}')?;
        let extra: usize = self
            .apart
            .iter()
            .filter(|(w, _)| matches!(w, Apart::Stale | Apart::Tags | Apart::Title))
            .map(|(w, v)| w.key().len() + v.len() + 4)
            .sum();
        let mut out = String::with_capacity(open.len() + extra + 1);
        out.push_str(open);
        for (which, value) in self.apart.iter() {
            if !matches!(which, Apart::Stale | Apart::Tags | Apart::Title) {
                continue;
            }
            if out.len() > 1 {
                out.push(',');
            }
            out.push('"');
            out.push_str(which.key());
            out.push_str("\":");
            out.push_str(value);
        }
        out.push('}');
        Some(out)
    }

    /// Marks it last-known (`peer_cache::mark_stale`): whether it changed.
    ///
    /// Parses and re-serializes only `base` (+ `stale`/`tags`/`title`), keeping `tools`,
    /// `timeBreakdown`, `composerStatus`, `peerState`, `tags`, and `title` shared without parsing
    /// or copying them.
    pub(super) fn mark_stale(&mut self, last_seen: Option<u64>) -> bool {
        if self.closed() {
            return false;
        }
        let Some(input) = self.stale_input_text() else {
            let mut summary = self.value();
            let changed = super::peer_cache::mark_stale(&mut summary, last_seen);
            if changed {
                *self = Self::new(&summary);
            }
            return changed;
        };
        let Ok(mut summary) = serde_json::from_str::<Value>(&input) else {
            let mut summary = self.value();
            let changed = super::peer_cache::mark_stale(&mut summary, last_seen);
            if changed {
                *self = Self::new(&summary);
            }
            return changed;
        };
        let changed = super::peer_cache::mark_stale(&mut summary, last_seen);
        if !changed {
            return false;
        }
        let Some(map) = summary.as_object() else {
            *self = Self::new(&summary);
            return true;
        };
        self.base = serialize_base(map, self.base.len() + 128);
        let stale_true = intern::json_bool(true);
        let mut apart: Vec<(Apart, Arc<str>)> = Vec::with_capacity(self.apart.len() + 1);
        let mut inserted_stale = false;
        for (which, value) in self.apart.iter() {
            if *which == Apart::Stale {
                apart.push((Apart::Stale, Arc::clone(&stale_true)));
                inserted_stale = true;
            } else {
                if !inserted_stale && *which > Apart::Stale {
                    apart.push((Apart::Stale, Arc::clone(&stale_true)));
                    inserted_stale = true;
                }
                apart.push((*which, Arc::clone(value)));
            }
        }
        if !inserted_stale {
            apart.push((Apart::Stale, stale_true));
        }
        self.apart = apart.into();
        let mut hot = (*self.hot).clone();
        hot.status = Some(intern::status("unreachable"));
        hot.stale = true;
        hot.last_seen = map.get("lastSeen").and_then(Value::as_u64);
        self.hot = Arc::new(hot);
        self.mark = None;
        true
    }

    /// The row `before` marked stale with `last_seen` (`marked`, which `mark_stale` made of
    /// `before`), as a hub event announces it: `before`'s text, shared, the mark kept apart until
    /// a connection writes the row, and `marked`'s hot fields. A peer's outage announces every row
    /// of it, and the 8,192-event ring holds each announcement until every connection read it.
    pub(super) fn stale_announced(before: &Self, marked: &Self, last_seen: Option<u64>) -> Self {
        Self { hot: Arc::clone(&marked.hot), mark: Some(last_seen), ..before.clone() }
    }

    pub fn session_id(&self) -> Option<&str> {
        self.hot.session_id.as_deref()
    }

    /// Its `usageStats` as JSON text, when it carries any.
    pub fn usage_stats_text(&self) -> Option<&str> {
        self.hot.usage_stats.as_deref()
    }

    pub fn name(&self) -> Option<&str> {
        self.hot.name.as_deref()
    }

    pub fn handle(&self) -> Option<&str> {
        self.hot.handle.as_deref()
    }

    pub fn alias(&self) -> Option<&str> {
        self.hot.alias.as_deref()
    }

    pub(super) fn former_names(&self) -> &[Box<str>] {
        self.hot.former_names.as_deref().unwrap_or_default()
    }

    /// Whether `name` is one of its former names (`formerNames`, `hub/former_names.rs`).
    pub fn has_former_name(&self, name: &str) -> bool {
        self.hot.former_names.as_deref().is_some_and(|names| names.iter().any(|n| &**n == name))
    }

    pub fn status(&self) -> Option<&str> {
        self.hot.status.as_deref()
    }

    pub fn closed(&self) -> bool {
        self.status() == Some("closed")
    }

    pub fn peer(&self) -> Option<&str> {
        self.hot.peer.as_deref()
    }

    pub(super) fn has_roster_placement(&self) -> bool {
        self.hot.roster_placement
    }

    pub fn agent_session_id(&self) -> Option<&str> {
        self.hot.agent_session_id.as_deref()
    }

    /// Its `family`, else its `harness`.
    pub fn family(&self) -> Option<&str> {
        self.hot.family.as_deref().or(self.harness())
    }

    pub fn harness(&self) -> Option<&str> {
        self.hot.harness.as_deref()
    }

    pub fn created_at(&self) -> Option<u64> {
        self.hot.created_at
    }

    pub fn updated_ms(&self) -> u64 {
        self.hot.updated_at
    }

    pub fn pending_permissions(&self) -> u64 {
        self.hot.pending
    }

    pub fn last_seen(&self) -> Option<u64> {
        self.hot.last_seen
    }

    pub fn stale(&self) -> bool {
        self.hot.stale
    }

    /// Whether a chat list shows it on its own (`_acpmux/sessions {topLevelOnly}`).
    pub fn top_level(&self) -> bool {
        self.hot.top_level
    }

    /// Its `(mux.parent, mux.handle)` tags.
    /// Whether its pair tag (`pair`) is the same as `other`'s, with no copy.
    pub fn same_pair(&self, other: &PeerRow) -> bool {
        self.hot.pair == other.hot.pair
    }

    pub fn pair(&self) -> Option<(String, String)> {
        self.hot.pair.as_ref().map(|(parent, handle)| (parent.to_string(), handle.to_string()))
    }

    #[cfg(test)]
    pub(super) fn shares_hot(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.hot, &other.hot)
    }

    #[cfg(test)]
    fn apart_ref(&self, target: Apart) -> Option<&Arc<str>> {
        self.apart.iter().find(|(w, _)| *w == target).map(|(_, v)| v)
    }

    #[cfg(test)]
    pub(super) fn shares_tools(&self, other: &Self) -> bool {
        matches!(
            (self.apart_ref(Apart::Tools), other.apart_ref(Apart::Tools)),
            (Some(a), Some(b)) if Arc::ptr_eq(a, b)
        )
    }

    #[cfg(test)]
    pub(super) fn shares_time_breakdown(&self, other: &Self) -> bool {
        matches!(
            (self.apart_ref(Apart::TimeBreakdown), other.apart_ref(Apart::TimeBreakdown)),
            (Some(a), Some(b)) if Arc::ptr_eq(a, b)
        )
    }

    #[cfg(test)]
    pub(super) fn shares_peer_name(&self, other: &Self) -> bool {
        matches!((&self.hot.peer, &other.hot.peer), (Some(a), Some(b)) if Arc::ptr_eq(a, b))
    }

    #[cfg(test)]
    pub(super) fn shares_status(&self, other: &Self) -> bool {
        matches!((&self.hot.status, &other.hot.status), (Some(a), Some(b)) if Arc::ptr_eq(a, b))
    }
}

/// Written as the row's JSON (a peer cache's sessions, `peer_cache_disk.rs`), with no parse.
impl serde::Serialize for PeerRow {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let raw = RawValue::from_string(self.text()).map_err(serde::ser::Error::custom)?;
        raw.serialize(serializer)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "peer_row_tests.rs"]
mod tests;
