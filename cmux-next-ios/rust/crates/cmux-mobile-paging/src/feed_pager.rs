//! The Feed's merge of its sources (paging design r3, 6.5 and 6.6): per linked Mac, its ledger
//! window, its acpmux chat pages and its needs-you set, each paged newest first, merged into one
//! list newest first by `(key, id)`.
//!
//! - **Watermarks.** A source's watermark is the oldest key its pages reached. The cutoff is the
//!   highest watermark of the sources that count and have more: a card older than it waits, since a
//!   source that has not paged that far may still hold a newer one. A shown card is never
//!   withdrawn.
//! - **Hysteresis.** A source that owes a page for 3 s stops counting, so one slow Mac does not
//!   hold the Feed. It counts again only after two pages in a row each answered within 1 s, or when
//!   its backfill finished, so a source near 3 s cannot flap in and out.
//! - **Late rows.** A card that belongs between shown cards (a late source's backfill, an old key
//!   arriving live) is inserted only off screen: above the visible top (anchored, and counted by
//!   the "N new" pill), or below the visible bottom. One whose place is on screen waits until the
//!   reader scrolls it off. Nothing is inserted inside the visible range, except a slide-in at the
//!   top while the reader is at the top.
//! - **Clamping.** A card's key is at most the phone's clock at receipt plus 60 s, so a Mac with a
//!   clock ahead cannot pin a card above every other.

use std::cmp::Reverse;
use std::collections::{BTreeSet, HashMap};

use crate::edits::Edit;

/// A source that owes a page this long stops counting toward the cutoff.
pub const LEAVE_AFTER_MS: u64 = 3_000;
/// A page answered within this counts toward rejoining.
pub const FAST_MS: u64 = 1_000;
/// Pages in a row answered fast that bring a source back.
pub const REJOIN_FAST_PAGES: u32 = 2;
/// The most pages a late source reads back toward the shown bottom.
pub const BACKFILL_PAGES: u32 = 5;
/// How far ahead of the phone's clock a key may be.
pub const CLOCK_SLACK_MS: i64 = 60_000;
/// How many merged rows a filter (Finished, Errors) reads on through for a short filtered list.
pub const FILTERED_REACH: usize = 2_000;

/// One card of a source: its id and its key (milliseconds; newer is larger).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Card {
    pub id: String,
    pub key: i64,
}

impl Card {
    pub fn new(id: impl Into<String>, key: i64) -> Self {
        Self { id: id.into(), key }
    }
}

/// Why a source should be read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Why {
    /// It has not answered its first page.
    First,
    /// It is late: it reads back toward the shown bottom.
    Backfill,
    /// The reader nears the end and this source holds the cutoff.
    More,
}

/// A page to ask a source for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ask {
    pub source: String,
    pub why: Why,
}

/// The shown list's edits from one call, and the pill after it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Merge {
    pub edits: Vec<Edit>,
    /// Cards inserted above the reader while away from the top, since the reader was last at the
    /// top.
    pub pill: u32,
}

#[derive(Debug, Clone)]
struct Source {
    id: String,
    watermark: Option<i64>,
    more: bool,
    counts: bool,
    /// Since when it owes a page (added, or asked and not answered).
    owes_since: Option<u64>,
    /// A page was asked and not answered.
    asked: bool,
    fast: u32,
    backfill: u32,
}

/// Where the reader is: the top and bottom rows on screen, by their place in the order.
#[derive(Debug, Clone, PartialEq, Eq)]
struct View {
    top: (i64, String),
    bottom: (i64, String),
    at_top: bool,
}

type Rank = (Reverse<i64>, Reverse<String>);

fn rank(key: i64, id: &str) -> Rank {
    (Reverse(key), Reverse(id.to_owned()))
}

/// The Feed's merged list over its sources.
#[derive(Debug, Clone, Default)]
pub struct FeedPager {
    sources: Vec<Source>,
    /// The shown cards, newest first.
    shown: Vec<(i64, String)>,
    shown_key: HashMap<String, i64>,
    /// Cards not shown yet, newest first: below the cutoff, or held off a place on screen.
    pending: BTreeSet<Rank>,
    pending_key: HashMap<String, i64>,
    view: Option<View>,
    pill: u32,
    /// Shown cards whose key moved since the last edits: their removal leads the next ones.
    moved: Vec<String>,
}

impl FeedPager {
    pub fn new() -> Self {
        Self::default()
    }

    /// A source joins (a Mac linked): it counts, and owes its first page from `now_ms`.
    pub fn add_source(&mut self, id: &str, now_ms: u64) {
        if self.sources.iter().any(|source| source.id == id) {
            return;
        }
        self.sources.push(Source {
            id: id.to_owned(),
            watermark: None,
            more: true,
            counts: true,
            owes_since: Some(now_ms),
            asked: false,
            fast: 0,
            backfill: 0,
        });
    }

    /// A source leaves (a Mac unlinked): it stops holding the cutoff. Its cards stay until the
    /// caller removes them.
    pub fn remove_source(&mut self, id: &str) -> Merge {
        self.sources.retain(|source| source.id != id);
        self.settle()
    }

    /// A page was asked of `source` at `now_ms`.
    pub fn asked(&mut self, source: &str, now_ms: u64) {
        if let Some(source) = self.source_mut(source) {
            source.asked = true;
            if source.owes_since.is_none() {
                source.owes_since = Some(now_ms);
            }
        }
    }

    /// `source` answered a page: `cards` newest first (any order is taken), `more` when older
    /// pages exist (an empty page ends the source).
    pub fn page(&mut self, source: &str, cards: &[Card], more: bool, now_ms: u64) -> Merge {
        let more = more && !cards.is_empty();
        let bottom = self.shown.last().map(|(key, _)| *key);
        let Some(state) = self.source_mut(source) else { return Merge::default() };
        let waited = state.owes_since.take().map(|since| now_ms.saturating_sub(since));
        state.asked = false;
        if waited.is_some_and(|waited| waited <= FAST_MS) {
            state.fast += 1;
        } else {
            state.fast = 0;
        }
        // The watermark is of clamped keys, as the cards are placed.
        if let Some(oldest) = cards.iter().map(|card| card.key.min(ceiling(now_ms))).min() {
            state.watermark = Some(state.watermark.map_or(oldest, |mark| mark.min(oldest)));
        }
        state.more = more;
        if !state.counts {
            state.backfill += 1;
            let reached = match (state.watermark, bottom) {
                (Some(mark), Some(bottom)) => mark <= bottom,
                _ => true,
            };
            if state.fast >= REJOIN_FAST_PAGES || !more || reached || state.backfill >= BACKFILL_PAGES {
                state.counts = true;
                state.backfill = 0;
            }
        }
        self.take(cards, now_ms);
        self.settle()
    }

    /// Cards that arrived live from `source` (new ones at the newest end, or a card's new key).
    pub fn arrive(&mut self, cards: &[Card], now_ms: u64) -> Merge {
        self.take(cards, now_ms);
        self.settle()
    }

    /// Cards that left (cleared, their tab closed, their source gone).
    pub fn remove(&mut self, ids: &[String]) -> Merge {
        let mut removed = Vec::new();
        for id in ids {
            if let Some(key) = self.shown_key.remove(id) {
                let at = self.slot(key, id);
                self.shown.remove(at);
                removed.push(id.clone());
            }
            if let Some(key) = self.pending_key.remove(id) {
                self.pending.remove(&rank(key, id));
            }
        }
        let mut merge = self.settle();
        if !removed.is_empty() {
            merge.edits.insert(0, Edit::Remove(removed));
        }
        merge
    }

    /// The reader moved: the top and bottom rows on screen (`None`: nothing on screen yet), and
    /// whether it is at the top. Cards held off a place now off screen go in; back at the top the
    /// pill clears.
    pub fn viewport(&mut self, top: Option<&str>, bottom: Option<&str>, at_top: bool) -> Merge {
        let place = |id: Option<&str>| id.and_then(|id| Some((*self.shown_key.get(id)?, id.to_owned())));
        self.view = match (place(top), place(bottom)) {
            (Some(top), Some(bottom)) => Some(View { top, bottom, at_top }),
            (Some(top), None) => Some(View { bottom: top.clone(), top, at_top }),
            _ => None,
        };
        if at_top {
            self.pill = 0;
        }
        self.settle()
    }

    /// Sources that owe nothing now and should be read, `near_end` when the reader nears the
    /// end of the shown list (or it is shorter than a screen).
    pub fn wants(&self, near_end: bool) -> Vec<Ask> {
        let bottom = self.shown.last().map(|(key, _)| *key);
        let cutoff = self.cutoff();
        let mut asks = Vec::new();
        for source in self.sources.iter().filter(|source| !source.asked && source.more) {
            let why = match source.watermark {
                None => Some(Why::First),
                Some(mark) if !source.counts => {
                    let short = bottom.is_none_or(|bottom| mark > bottom);
                    (short && source.backfill < BACKFILL_PAGES).then_some(Why::Backfill)
                }
                Some(mark) => {
                    let holds = cutoff.is_none_or(|cutoff| mark >= cutoff);
                    (near_end && holds).then_some(Why::More)
                }
            };
            if let Some(why) = why {
                asks.push(Ask { source: source.id.clone(), why });
            }
        }
        asks
    }

    /// Time passed: a source that owes a page past [`LEAVE_AFTER_MS`] stops counting, and the
    /// cards it held back go in.
    pub fn tick(&mut self, now_ms: u64) -> Merge {
        for source in &mut self.sources {
            let late = source.owes_since.is_some_and(|since| now_ms.saturating_sub(since) > LEAVE_AFTER_MS);
            if late && source.counts {
                source.counts = false;
                source.fast = 0;
                source.backfill = 0;
            }
        }
        self.settle()
    }

    /// The shown cards' ids, newest first.
    pub fn shown(&self) -> Vec<String> {
        self.shown.iter().map(|(_, id)| id.clone()).collect()
    }

    pub fn pill(&self) -> u32 {
        self.pill
    }

    /// The reader asked for the newest cards (tapped the pill).
    pub fn clear_pill(&mut self) {
        self.pill = 0;
    }

    /// Cards waiting: below the cutoff, or held off a place on screen.
    pub fn waiting(&self) -> usize {
        self.pending.len()
    }

    /// The key below which cards wait (`None`: none wait for the cutoff).
    pub fn cutoff(&self) -> Option<i64> {
        self.sources
            .iter()
            .filter(|source| source.counts && source.more)
            .map(|source| source.watermark.unwrap_or(i64::MAX))
            .max()
    }

    /// Whether `source` counts toward the cutoff now.
    pub fn counts(&self, source: &str) -> Option<bool> {
        self.sources.iter().find(|state| state.id == source).map(|state| state.counts)
    }

    /// A filter shows `filtered` rows, fewer than `screen` rows: read on while a source has more and
    /// the merge holds fewer than [`FILTERED_REACH`] rows.
    pub fn reach_more(&self, filtered: usize, screen: usize) -> bool {
        filtered < screen
            && self.shown.len() + self.pending.len() < FILTERED_REACH
            && self.sources.iter().any(|source| source.more)
    }

    fn source_mut(&mut self, id: &str) -> Option<&mut Source> {
        self.sources.iter_mut().find(|source| source.id == id)
    }

    /// Takes cards in (keys clamped): a new card waits in `pending`; a shown card whose key moved
    /// leaves its place and waits for its new one.
    fn take(&mut self, cards: &[Card], now_ms: u64) {
        let ceiling = ceiling(now_ms);
        for card in cards {
            let key = card.key.min(ceiling);
            if let Some(old) = self.shown_key.get(&card.id).copied() {
                if old == key {
                    continue;
                }
                let at = self.slot(old, &card.id);
                self.shown.remove(at);
                self.shown_key.remove(&card.id);
                self.moved.push(card.id.clone());
            }
            if let Some(old) = self.pending_key.insert(card.id.clone(), key) {
                self.pending.remove(&rank(old, &card.id));
            }
            self.pending.insert(rank(key, &card.id));
        }
    }

    /// Where a card of `(key, id)` goes in the shown list (or is, when shown).
    fn slot(&self, key: i64, id: &str) -> usize {
        self.shown.partition_point(|(shown, other)| (*shown, other.as_str()) > (key, id))
    }

    /// The view's top and bottom places in the shown list.
    fn view_places(&self) -> Option<(usize, usize, bool)> {
        let view = self.view.as_ref()?;
        let top = self.slot(view.top.0, &view.top.1);
        let bottom = self.slot(view.bottom.0, &view.bottom.1);
        let shown = |(key, id): &(i64, String)| self.shown_key.get(id) == Some(key);
        // A bottom row that left: the last row above its place.
        let bottom = if shown(&view.bottom) { bottom } else { bottom.saturating_sub(1) };
        Some((top, bottom.max(top), view.at_top))
    }

    /// Puts every waiting card above the cutoff whose place is off screen into the shown list.
    fn settle(&mut self) -> Merge {
        let mut edits: Vec<Edit> = Vec::new();
        if !self.moved.is_empty() {
            edits.push(Edit::Remove(std::mem::take(&mut self.moved)));
        }
        let cutoff = self.cutoff();
        let ready: Vec<Rank> = self
            .pending
            .iter()
            .take_while(|(Reverse(key), _)| cutoff.is_none_or(|cutoff| *key > cutoff))
            .cloned()
            .collect();
        for entry in ready {
            let (Reverse(key), Reverse(id)) = &entry;
            let at = self.slot(*key, id);
            let (fits, above) = match self.view_places() {
                None => (true, false),
                Some((top, bottom, at_top)) => {
                    if at_top && at == 0 {
                        // A slide-in at the top: the reader stays at the top, so the card is the
                        // top row on screen now, and the next card for a place under it waits.
                        if let Some(view) = &mut self.view {
                            view.top = (*key, id.clone());
                        }
                        (true, false)
                    } else if at <= top {
                        (true, true)
                    } else {
                        (at > bottom, false)
                    }
                }
            };
            if !fits {
                continue;
            }
            if above {
                self.pill += 1;
            }
            self.pending.remove(&entry);
            self.pending_key.remove(id);
            let after = at.checked_sub(1).map(|before| self.shown[before].1.clone());
            match edits.last_mut() {
                Some(Edit::Insert { ids, .. }) if ids.last() == after.as_ref() => ids.push(id.clone()),
                _ => edits.push(Edit::Insert { ids: vec![id.clone()], after }),
            }
            self.shown.insert(at, (*key, id.clone()));
            self.shown_key.insert(id.clone(), *key);
        }
        Merge { edits, pill: self.pill }
    }
}

/// The newest key a card received at `now_ms` may have.
fn ceiling(now_ms: u64) -> i64 {
    i64::try_from(now_ms).unwrap_or(i64::MAX).saturating_add(CLOCK_SLACK_MS)
}

#[cfg(test)]
#[path = "feed_pager_tests.rs"]
mod tests;
