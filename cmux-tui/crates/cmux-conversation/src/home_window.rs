//! A window of the Home list, built row by row only for the rows it shows.
//!
//! [`home_inbox`](crate::home_inbox) builds every row (its name, preview,
//! unread count, a Chief's state) and then sorts them, so a phone that asks
//! for its first screen of 30 rows paid for all of them. A row's place in the
//! list depends only on its pin, its activity time and its id
//! ([`SortKey`]); and whether it is listed at all, on its participants. So
//! [`HomeOrder`] orders the conversation heads by those alone, once, and a
//! window ([`HomeWindow`]) builds only its own rows: open costs the window,
//! not the list. The order can be kept and reused until the store changes
//! (the owner's cache, `conversation_store.rs` `home_order`).
//!
//! Equivalence: for any data, `HomeOrder::rows` of a window equals the same
//! cut of [`home_inbox`](crate::home_inbox) (`tests` below, random data).

use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

use crate::home::{
    SortKey, build_row, build_row_with_channel, channels_mask, is_deleted_chiefs_direct_flag,
};
use crate::{HomeInboxInput, HomeRow, Summary};

/// One conversation's head as the order reads it: the summary (its last
/// message may be left out) and its activity time (the last message's time,
/// a deleted one too, else `updated_at`).
#[derive(Debug, Clone, Copy)]
pub struct HomeHead<'a> {
    pub summary: &'a Summary,
    pub activity_at: &'a str,
}

impl<'a> HomeHead<'a> {
    /// The head of a whole summary (with its last message).
    pub fn of(summary: &'a Summary) -> Self {
        Self { summary, activity_at: crate::home::activity_of(summary) }
    }
}

/// What part of the list a read asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HomeWindow {
    /// `limit` rows from `offset`.
    Range { offset: usize, limit: usize },
    /// The rows of these conversations, each with its index in the list.
    Ids(Vec<String>),
}

/// Which conversations a window's list holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum HomeScope {
    /// Every listed conversation (the Mac's own Home).
    #[default]
    All,
    /// Only conversations between `user_local` (human) and plain `agent_`
    /// ids (kind agent): the rule a paired phone's link policy narrows to
    /// (`cmux-mobile-host` `chief_policy::in_scope`), so positions, `total`
    /// and `order` are the phone's own list.
    OwnerAndAgents,
}

impl HomeScope {
    /// Whether `summary` is in this scope.
    pub fn holds(self, summary: &Summary) -> bool {
        match self {
            Self::All => true,
            Self::OwnerAndAgents => owner_and_agents(summary),
        }
    }
}

/// True for a conversation between `user_local` (human) and plain `agent_`
/// ids only: exactly `chief_policy::in_scope`.
pub fn owner_and_agents(summary: &Summary) -> bool {
    let mut has_owner = false;
    for participant in &summary.participants {
        if participant.id == "user_local" && participant.kind == crate::ParticipantKind::Human {
            has_owner = true;
        } else if !(participant.kind == crate::ParticipantKind::Agent
            && plain_agent_id(&participant.id))
        {
            return false;
        }
    }
    has_owner
}

/// `agent_` then 1-64 ASCII letters, digits, `_` or `-`.
fn plain_agent_id(id: &str) -> bool {
    id.strip_prefix("agent_").is_some_and(|rest| {
        !rest.is_empty()
            && rest.len() <= 64
            && rest.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
    })
}

/// The list order of one caller's Home rows, without the rows.
#[derive(Debug, Clone, Default)]
pub struct HomeOrder {
    ids: Vec<String>,
    /// Built lazily on first `HomeWindow::Ids` lookup so `HomeOrder::new`,
    /// `digest()`, and `Range` reads pay zero HashMap construction or id clones.
    index: OnceLock<HashMap<String, usize>>,
    channels: HashSet<String>,
}

impl HomeOrder {
    /// The order of `heads` for `input.me`: exactly the order (and the rows)
    /// [`home_inbox`](crate::home_inbox) gives. Reads only ids, participants,
    /// titles, times and the caller's pins.
    pub fn new(heads: &[HomeHead<'_>], input: &HomeInboxInput<'_>) -> Self {
        Self::scoped(heads, input, HomeScope::All)
    }

    /// The order of the rows in `scope`: the same order with the rows out
    /// of scope left out. Channels are found over every head, as the whole
    /// list's rows are.
    pub fn scoped(heads: &[HomeHead<'_>], input: &HomeInboxInput<'_>, scope: HomeScope) -> Self {
        let is_channel = channels_mask(heads.iter().map(|h| h.summary), heads.len(), input.me);
        let has_states = !input.states.is_empty();
        let mut channels = HashSet::new();
        let mut keyed: Vec<(SortKey<'_>, usize)> = Vec::with_capacity(heads.len());
        for (orig_idx, head) in heads.iter().enumerate() {
            let ch = is_channel.get(orig_idx).copied().unwrap_or(false);
            if ch {
                channels.insert(head.summary.id.clone());
            }
            if !scope.holds(head.summary) || is_deleted_chiefs_direct_flag(head.summary, input, ch)
            {
                continue;
            }
            let state = if has_states {
                input.states.get(&head.summary.id).copied().unwrap_or_default()
            } else {
                Default::default()
            };
            keyed.push((
                SortKey::new(
                    state.pinned,
                    state.pin_position.filter(|_| state.pinned),
                    head.activity_at,
                    &head.summary.id,
                ),
                orig_idx,
            ));
        }
        keyed.sort_unstable_by(|a, b| a.0.cmp_list(&b.0).then_with(|| a.1.cmp(&b.1)));
        let ids: Vec<String> = keyed.iter().map(|(key, _)| key.id.to_owned()).collect();
        Self { ids, index: OnceLock::new(), channels }
    }

    /// Rows in the whole list.
    pub fn total(&self) -> usize {
        self.ids.len()
    }

    /// The list's ids in order.
    pub fn ids(&self) -> &[String] {
        &self.ids
    }

    fn index(&self) -> &HashMap<String, usize> {
        self.index.get_or_init(|| {
            let mut map = HashMap::with_capacity(self.ids.len());
            for (at, id) in self.ids.iter().enumerate() {
                map.insert(id.clone(), at);
            }
            map
        })
    }

    /// The window's rows as (index in the list, id), in list order. An id
    /// not in the list is left out.
    pub fn select(&self, window: &HomeWindow) -> Vec<(usize, &str)> {
        match window {
            HomeWindow::Range { offset, limit } => self
                .ids
                .iter()
                .enumerate()
                .skip(*offset)
                .take(*limit)
                .map(|(at, id)| (at, id.as_str()))
                .collect(),
            HomeWindow::Ids(asked) => {
                let index = self.index();
                let mut found: Vec<(usize, &str)> = asked
                    .iter()
                    .filter_map(|id| {
                        let at = *index.get(id)?;
                        Some((at, self.ids.get(at)?.as_str()))
                    })
                    .collect();
                found.sort_unstable();
                found.dedup();
                found
            }
        }
    }

    /// The Home row of one listed conversation (`summary` whole, with its
    /// last message).
    pub fn row(&self, summary: &Summary, input: &HomeInboxInput<'_>) -> HomeRow {
        build_row(summary, input, &self.channels)
    }

    /// The list's order as one digest: FNV-1a 64 over each row id and a
    /// newline, lowercase hex (the phone policy's `order`).
    pub fn digest(&self) -> String {
        order_digest(self.ids.iter().map(String::as_str))
    }
}

/// Formats `value` as lowercase hexadecimal without going through `core::fmt`.
#[inline]
fn format_hex_u64(mut value: u64) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    if value == 0 {
        return "0".to_owned();
    }
    let mut buf = [0u8; 16];
    let mut pos = 16usize;
    while value != 0 {
        pos = pos.saturating_sub(1);
        let nibble = (value & 0xf) as usize;
        if let Some(dst) = buf.get_mut(pos)
            && let Some(&ch) = HEX.get(nibble)
        {
            *dst = ch;
        }
        value >>= 4;
    }
    let slice = buf.get(pos..).unwrap_or_default();
    String::from_utf8_lossy(slice).into_owned()
}

/// FNV-1a 64 over each id and a newline, lowercase hex.
pub fn order_digest<'a>(ids: impl IntoIterator<Item = &'a str>) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for id in ids {
        for &byte in id.as_bytes() {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
        hash ^= u64::from(b'\n');
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format_hex_u64(hash)
}

/// A window of `summaries`' Home rows, each with its index in the list, and
/// the list's length: the rows built are the window's only.
pub fn home_inbox_window(
    summaries: &[Summary],
    input: &HomeInboxInput<'_>,
    window: &HomeWindow,
) -> (Vec<(usize, HomeRow)>, usize) {
    let is_channel = channels_mask(summaries.iter(), summaries.len(), input.me);
    let has_states = !input.states.is_empty();
    let mut keyed: Vec<(SortKey<'_>, usize)> = Vec::with_capacity(summaries.len());
    for (orig_idx, summary) in summaries.iter().enumerate() {
        let ch = is_channel.get(orig_idx).copied().unwrap_or(false);
        if is_deleted_chiefs_direct_flag(summary, input, ch) {
            continue;
        }
        let state = if has_states {
            input.states.get(&summary.id).copied().unwrap_or_default()
        } else {
            Default::default()
        };
        keyed.push((
            SortKey::new(
                state.pinned,
                state.pin_position.filter(|_| state.pinned),
                crate::home::activity_of(summary),
                &summary.id,
            ),
            orig_idx,
        ));
    }
    let total = keyed.len();
    let cmp_entry = |a: &(SortKey<'_>, usize), b: &(SortKey<'_>, usize)| {
        a.0.cmp_list(&b.0).then_with(|| a.1.cmp(&b.1))
    };

    match window {
        HomeWindow::Range { offset, limit } => {
            if *limit == 0 || *offset >= total {
                return (Vec::new(), total);
            }
            let end = offset.saturating_add(*limit).min(total);
            if end < total {
                keyed.select_nth_unstable_by(end, cmp_entry);
            }
            let top = keyed.get_mut(..end).unwrap_or_default();
            top.sort_unstable_by(cmp_entry);
            let mut rows = Vec::with_capacity(end.saturating_sub(*offset));
            for (at, &(_, orig_idx)) in top.iter().enumerate().skip(*offset) {
                if let Some(summary) = summaries.get(orig_idx) {
                    let ch = is_channel.get(orig_idx).copied().unwrap_or(false);
                    rows.push((at, build_row_with_channel(summary, input, ch)));
                }
            }
            (rows, total)
        }
        HomeWindow::Ids(asked) => {
            if asked.is_empty() || total == 0 {
                return (Vec::new(), total);
            }
            let wanted: HashSet<&str> = asked.iter().map(String::as_str).collect();
            keyed.sort_unstable_by(cmp_entry);
            let mut rows = Vec::with_capacity(wanted.len().min(total));
            for (at, (_, orig_idx)) in keyed.into_iter().enumerate() {
                if let Some(summary) = summaries.get(orig_idx)
                    && wanted.contains(summary.id.as_str())
                {
                    let ch = is_channel.get(orig_idx).copied().unwrap_or(false);
                    rows.push((at, build_row_with_channel(summary, input, ch)));
                }
            }
            (rows, total)
        }
    }
}

#[cfg(test)]
#[path = "home_window_tests.rs"]
mod tests;
