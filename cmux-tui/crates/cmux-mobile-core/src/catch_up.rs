//! Background delta sync: one bounded catch-up per wake, a cursor per surface
//! (`cmux-next-ios/design/background-delta-sync.md`; Leo, 2026-11-24: "the syncing can arguably
//! happen in the background too, so deltas can be sipped and maintained").
//!
//! The phone keeps, per Mac, the cursor each surface's host already answers by: the workspace
//! tree revision (`list-workspaces {known}`), the chat list's `listSeq`/`listEpoch`
//! (`_acpmux/watch`), each chat's `lastSeq` (`_acpmux/attach {afterSeq}`) and each terminal's
//! `offset` + `generation` (`attach-surface {resume_offset, resume_generation,
//! resume_max_bytes}`). A wake (foreground, a notification service extension run, a background
//! app refresh) asks [`plan`] for its requests, sends them over one resumed link, and feeds each
//! answer to [`Cursors::apply`]. A cursor moves only past what an answer held, so a wake iOS cuts
//! short is resumed by the next one, never skipped.
//!
//! Sans-I/O: [`Cursors::encode`] and [`Cursors::decode`] give the bytes the app keeps in its
//! read store, so a relaunch keeps every cursor.

use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::fmt::Write as _;

#[cfg(feature = "relay-snapshot")]
pub mod relay;
pub mod service;

/// Bytes the list catch-up is counted at: an `unchanged` answer or a few changed rows.
pub const LIST_ESTIMATE_BYTES: u64 = 4 * 1024;
/// Bytes one wake may spend (the design's per-wake budget).
pub const WAKE_BUDGET_BYTES: u64 = 64 * 1024;
/// Recently opened chats a background wake refreshes after the one a push names.
pub const RECENT_CHATS: usize = 3;
/// Chats and terminals a cursor set keeps; the ones opened longest ago leave first.
pub const MAX_CHATS: usize = 600;
pub const MAX_TERMINALS: usize = 64;

const FORMAT: &str = "cmux-cursors/1";

/// The capability a Mac lists when its `list-workspaces` answers `since` with the changed
/// entries only. A Mac without it refuses `since` on the phone lane, so it is never sent there.
pub const WORKSPACE_LIST_DELTA_CAPABILITY: &str = "workspace-list-delta-v1";

/// The list cursors of one Mac.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ListCursor {
    /// The workspace tree revision last applied (`list-workspaces {known}`).
    pub tree_revision: Option<String>,
    /// The workspace delta cursor last applied (`list-workspaces {since: {epoch, seq}}`).
    pub tree_epoch: Option<String>,
    pub tree_seq: Option<u64>,
    /// The chat list's row log position and epoch (`_acpmux/watch {afterSeq, listEpoch}`).
    pub list_seq: Option<u64>,
    pub list_epoch: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChatCursor {
    /// The last transcript event applied.
    pub last_seq: u64,
    /// When the person last opened it (any clock the app picks, larger is newer).
    pub opened_at: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalCursor {
    pub offset: u64,
    pub generation: String,
    /// Bytes of the last screen replay: a resume missing more than this is not worth it.
    pub replay_bytes: u64,
    pub opened_at: u64,
}

/// What one Mac's surfaces were last brought up to.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Cursors {
    pub list: ListCursor,
    pub chats: BTreeMap<String, ChatCursor>,
    pub terminals: BTreeMap<String, TerminalCursor>,
    /// The Mac listed [`WORKSPACE_LIST_DELTA_CAPABILITY`] on this link. Not kept across a
    /// relaunch: until the Mac says so again, the plan asks by `known`, which every Mac answers.
    pub workspace_delta: bool,
}

/// Why the app runs a catch-up.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Wake {
    /// The app came forward; `chat` or `terminal` is the surface on screen.
    Foreground { chat: Option<String>, terminal: Option<String> },
    /// A notification service extension run for a push about `chat`.
    Push { chat: Option<String> },
    /// A `BGAppRefreshTask`.
    Refresh,
}

/// One request of a wake, carrying its cursor and the bytes it may answer with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Request {
    /// `since` is set only when the Mac listed [`WORKSPACE_LIST_DELTA_CAPABILITY`]; an empty
    /// epoch at seq 0 asks for the whole tree and a first cursor.
    Workspaces {
        known: Option<String>,
        since: Option<(String, u64)>,
    },
    ChatList {
        after_seq: Option<u64>,
        list_epoch: Option<String>,
    },
    Chat {
        session: String,
        after_seq: u64,
        max_bytes: u64,
    },
    Terminal {
        surface: String,
        offset: u64,
        generation: String,
        max_bytes: u64,
    },
}

/// An answer, reduced to the cursor it carries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reply {
    /// `delta`: the `epoch`/`seq` a delta-capable Mac answered with.
    Workspaces {
        revision: String,
        delta: Option<(String, u64)>,
    },
    ChatList {
        through_seq: u64,
        list_epoch: String,
    },
    /// `through_seq`: the last event the page held (`pageThrough`).
    Chat {
        session: String,
        through_seq: u64,
    },
    /// The terminal's stamp after the answer; `replay_bytes` when it was a screen replay.
    Terminal {
        surface: String,
        offset: u64,
        generation: String,
        replay_bytes: Option<u64>,
    },
}

/// The ordered requests of one wake: lists first, then chats (the one on screen or pushed,
/// then the most recently opened in the background), then the terminal on screen (foreground
/// only: a terminal is not synced in the background). Chats share what the lists leave of
/// `budget`; the plan stops when it is spent.
pub fn plan(cursors: &Cursors, wake: &Wake, budget: u64) -> Vec<Request> {
    let mut requests = Vec::with_capacity(6);
    requests.push(Request::Workspaces {
        known: cursors.list.tree_revision.clone(),
        since: cursors.workspace_delta.then(|| {
            match (&cursors.list.tree_epoch, cursors.list.tree_seq) {
                (Some(epoch), Some(seq)) => (epoch.clone(), seq),
                _ => (String::new(), 0),
            }
        }),
    });
    requests.push(Request::ChatList {
        after_seq: cursors.list.list_seq,
        list_epoch: cursors.list.list_epoch.clone(),
    });
    let mut left = budget.saturating_sub(2 * LIST_ESTIMATE_BYTES);
    let (first, recent) = match wake {
        Wake::Foreground { chat, .. } => (chat.as_deref(), 0),
        Wake::Push { chat } => (chat.as_deref(), RECENT_CHATS),
        Wake::Refresh => (None, RECENT_CHATS),
    };
    let mut chats: Vec<(&str, u64)> =
        Vec::with_capacity(usize::from(first.is_some()).saturating_add(recent));
    if let Some(session) = first {
        let after_seq = cursors.chats.get(session).map_or(0, |cursor| cursor.last_seq);
        chats.push((session, after_seq));
    }
    if recent > 0 && left > 0 {
        let mut top: Vec<(&str, &ChatCursor)> = Vec::with_capacity(recent);
        for (id, cursor) in &cursors.chats {
            let id = id.as_str();
            if Some(id) == first {
                continue;
            }
            let pos = top.iter().position(|&(cur_id, cur)| {
                cursor.opened_at.cmp(&cur.opened_at).reverse().then_with(|| id.cmp(cur_id))
                    == Ordering::Less
            });
            match pos {
                Some(idx) => {
                    if top.len() == recent {
                        top.pop();
                    }
                    top.insert(idx, (id, cursor));
                }
                None if top.len() < recent => top.push((id, cursor)),
                None => {}
            }
        }
        for (id, cursor) in top {
            chats.push((id, cursor.last_seq));
        }
    }
    let count = chats.len() as u64;
    for (index, (session, after_seq)) in chats.into_iter().enumerate() {
        if left == 0 {
            break;
        }
        // The first chat may take half of what is left; the rest share the remainder evenly.
        let remaining = count.saturating_sub(u64::try_from(index).unwrap_or(u64::MAX)).max(1);
        let share = if index == 0 && count > 1 {
            left / 2
        } else {
            left.checked_div(remaining).unwrap_or(0)
        };
        let share = share.max(1).min(left);
        left = left.saturating_sub(share);
        requests.push(Request::Chat { session: session.to_string(), after_seq, max_bytes: share });
    }
    if let Wake::Foreground { terminal: Some(surface), .. } = wake
        && let Some(cursor) = cursors.terminals.get(surface)
    {
        // The cheaper of the exact missed bytes and one screen replay.
        requests.push(Request::Terminal {
            surface: surface.clone(),
            offset: cursor.offset,
            generation: cursor.generation.clone(),
            max_bytes: cursor.replay_bytes,
        });
    }
    requests
}

impl Cursors {
    /// Records the capabilities the Mac listed on this link (its `identify` reply).
    pub fn set_capabilities<'a>(&mut self, capabilities: impl IntoIterator<Item = &'a str>) {
        self.workspace_delta =
            capabilities.into_iter().any(|name| name == WORKSPACE_LIST_DELTA_CAPABILITY);
    }

    /// Moves a cursor past what `reply` held, never back: an older or repeated answer is a no-op.
    pub fn apply(&mut self, reply: Reply, now: u64) {
        match reply {
            Reply::Workspaces { revision, delta } => {
                self.list.tree_revision = Some(revision);
                if let Some((epoch, seq)) = delta {
                    let same_epoch = self.list.tree_epoch.as_deref() == Some(epoch.as_str());
                    if !same_epoch || self.list.tree_seq.is_none_or(|known| seq > known) {
                        self.list.tree_seq = Some(seq);
                    }
                    self.list.tree_epoch = Some(epoch);
                }
            }
            Reply::ChatList { through_seq, list_epoch } => {
                let same_epoch = self.list.list_epoch.as_deref() == Some(list_epoch.as_str());
                if !same_epoch || self.list.list_seq.is_none_or(|seq| through_seq > seq) {
                    self.list.list_seq = Some(through_seq);
                }
                self.list.list_epoch = Some(list_epoch);
            }
            Reply::Chat { session, through_seq } => {
                let cursor =
                    self.chats.entry(session).or_insert(ChatCursor { last_seq: 0, opened_at: now });
                cursor.last_seq = cursor.last_seq.max(through_seq);
                self.trim();
            }
            Reply::Terminal { surface, offset, generation, replay_bytes } => {
                let cursor = self.terminals.entry(surface).or_insert(TerminalCursor {
                    offset,
                    generation: generation.clone(),
                    replay_bytes: replay_bytes.unwrap_or(0),
                    opened_at: now,
                });
                if cursor.generation != generation || offset >= cursor.offset {
                    cursor.offset = offset;
                    cursor.generation = generation;
                }
                if let Some(replay) = replay_bytes {
                    cursor.replay_bytes = replay;
                }
                self.trim();
            }
        }
    }

    /// The person opened a chat or a terminal: it ranks first among the recent ones.
    pub fn opened_chat(&mut self, session: &str, now: u64) {
        if let Some(cursor) = self.chats.get_mut(session) {
            cursor.opened_at = now;
        } else {
            self.chats.insert(session.to_string(), ChatCursor { last_seq: 0, opened_at: now });
        }
        self.trim();
    }

    fn trim(&mut self) {
        while self.chats.len() > MAX_CHATS {
            let Some(oldest) =
                self.chats.iter().min_by_key(|(_, c)| c.opened_at).map(|(k, _)| k.clone())
            else {
                break;
            };
            self.chats.remove(&oldest);
        }
        while self.terminals.len() > MAX_TERMINALS {
            let Some(oldest) =
                self.terminals.iter().min_by_key(|(_, c)| c.opened_at).map(|(k, _)| k.clone())
            else {
                break;
            };
            self.terminals.remove(&oldest);
        }
    }

    /// The bytes the app keeps: one line per cursor, fields separated by tabs.
    pub fn encode(&self) -> Vec<u8> {
        let cap = FORMAT
            .len()
            .saturating_add(64)
            .saturating_add(self.chats.len().saturating_mul(48))
            .saturating_add(self.terminals.len().saturating_mul(64));
        let mut out = String::with_capacity(cap);
        out.push_str(FORMAT);
        out.push('\n');
        out.push_str("list\t");
        match self.list.tree_revision.as_deref() {
            Some(rev) => push_escaped(&mut out, rev),
            None => out.push('-'),
        }
        out.push('\t');
        match self.list.list_seq {
            Some(seq) => {
                let _ = write!(&mut out, "{seq}");
            }
            None => out.push('-'),
        }
        out.push('\t');
        match self.list.list_epoch.as_deref() {
            Some(epoch) => push_escaped(&mut out, epoch),
            None => out.push('-'),
        }
        out.push('\n');
        if let (Some(epoch), Some(seq)) = (&self.list.tree_epoch, self.list.tree_seq) {
            out.push_str("tree\t");
            push_escaped(&mut out, epoch);
            let _ = writeln!(&mut out, "\t{seq}");
        }
        for (id, cursor) in &self.chats {
            out.push_str("chat\t");
            push_escaped(&mut out, id);
            let _ = writeln!(&mut out, "\t{}\t{}", cursor.last_seq, cursor.opened_at);
        }
        for (id, cursor) in &self.terminals {
            out.push_str("term\t");
            push_escaped(&mut out, id);
            let _ = write!(&mut out, "\t{}\t", cursor.offset);
            push_escaped(&mut out, &cursor.generation);
            let _ = writeln!(&mut out, "\t{}\t{}", cursor.replay_bytes, cursor.opened_at);
        }
        out.into_bytes()
    }

    /// Reads what [`Cursors::encode`] wrote. Anything else reads as no cursors: the next wake
    /// asks from the start, the answer every surface gives today.
    pub fn decode(bytes: &[u8]) -> Self {
        Self::try_decode(bytes).unwrap_or_default()
    }

    fn try_decode(bytes: &[u8]) -> Option<Self> {
        let text = std::str::from_utf8(bytes).ok()?;
        let mut lines = text.lines();
        if lines.next()? != FORMAT {
            return None;
        }
        let mut cursors = Self::default();
        let opt = |field: &str| (field != "-").then(|| unescape(field)).flatten();
        for line in lines {
            let mut fields = line.split('\t');
            match fields.next()? {
                "list" => {
                    let (Some(revision), Some(seq), Some(epoch), None) =
                        (fields.next(), fields.next(), fields.next(), fields.next())
                    else {
                        return None;
                    };
                    cursors.list.tree_revision = opt(revision);
                    cursors.list.list_seq = if seq == "-" { None } else { Some(seq.parse().ok()?) };
                    cursors.list.list_epoch = opt(epoch);
                }
                "tree" => {
                    let (Some(epoch), Some(seq), None) =
                        (fields.next(), fields.next(), fields.next())
                    else {
                        return None;
                    };
                    cursors.list.tree_epoch = Some(unescape(epoch)?);
                    cursors.list.tree_seq = Some(seq.parse().ok()?);
                }
                "chat" => {
                    let (Some(id), Some(seq), Some(opened), None) =
                        (fields.next(), fields.next(), fields.next(), fields.next())
                    else {
                        return None;
                    };
                    cursors.chats.insert(
                        unescape(id)?,
                        ChatCursor { last_seq: seq.parse().ok()?, opened_at: opened.parse().ok()? },
                    );
                }
                "term" => {
                    let (
                        Some(id),
                        Some(offset),
                        Some(generation),
                        Some(replay),
                        Some(opened),
                        None,
                    ) = (
                        fields.next(),
                        fields.next(),
                        fields.next(),
                        fields.next(),
                        fields.next(),
                        fields.next(),
                    )
                    else {
                        return None;
                    };
                    cursors.terminals.insert(
                        unescape(id)?,
                        TerminalCursor {
                            offset: offset.parse().ok()?,
                            generation: unescape(generation)?,
                            replay_bytes: replay.parse().ok()?,
                            opened_at: opened.parse().ok()?,
                        },
                    );
                }
                _ => return None,
            }
        }
        Some(cursors)
    }
}

/// Appends `value` with `%`, tab, newline and a lone `-` percent-escaped, so any id fits one field.
fn push_escaped(out: &mut String, value: &str) {
    if value == "-" {
        out.push_str("%2D");
        return;
    }
    if !value.bytes().any(|b| matches!(b, b'%' | b'\t' | b'\n' | b'\r')) {
        out.push_str(value);
        return;
    }
    for ch in value.chars() {
        match ch {
            '%' => out.push_str("%25"),
            '\t' => out.push_str("%09"),
            '\n' => out.push_str("%0A"),
            '\r' => out.push_str("%0D"),
            _ => out.push(ch),
        }
    }
}

fn unescape(value: &str) -> Option<String> {
    let raw = value.as_bytes();
    let Some(first_pct) = raw.iter().position(|&b| b == b'%') else {
        return Some(value.to_owned());
    };
    let mut out = Vec::with_capacity(raw.len());
    if let Some(prefix) = raw.get(..first_pct) {
        out.extend_from_slice(prefix);
    }
    let mut bytes = raw.get(first_pct..)?.iter().copied();
    while let Some(byte) = bytes.next() {
        if byte == b'%' {
            let high = char::from(bytes.next()?).to_digit(16)?;
            let low = char::from(bytes.next()?).to_digit(16)?;
            out.push(u8::try_from(high.checked_mul(16)?.checked_add(low)?).ok()?);
        } else {
            out.push(byte);
        }
    }
    String::from_utf8(out).ok()
}

#[cfg(test)]
#[path = "catch_up_tests.rs"]
mod tests;
