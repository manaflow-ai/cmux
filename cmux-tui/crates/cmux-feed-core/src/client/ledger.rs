//! The feed as the person sees it (Swift `FeedLedger` and
//! `FeedOrderedIndex`): each item with the pending intents applied, the
//! panel list's order (open requests by priority then newest, then
//! everything else newest first), every item newest first, and the badge
//! counts. The mirror tells it which ids changed; it recomputes those only.
//! Nothing here sorts or compares the whole feed per change: the orders are
//! ordered sets keyed by unique keys (the id breaks ties).

use std::cmp::Reverse;
use std::collections::{BTreeSet, HashMap, HashSet};

use super::intent::Intent;
use super::item::FeedItem;

/// The panel list's order: open requests first, by priority then newest;
/// then everything else, newest first; ids break ties.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct ListKey {
    section: u8,
    rank: Reverse<i8>,
    time: Reverse<i64>,
    id: String,
}

impl ListKey {
    fn of(item: &FeedItem) -> Self {
        let (section, rank, time) = Self::order_fields(item);
        Self { section, rank, time, id: item.id.clone() }
    }

    fn order_fields(item: &FeedItem) -> (u8, Reverse<i8>, Reverse<i64>) {
        let request = item.is_open_request();
        (
            u8::from(!request),
            Reverse(if request { item.priority.rank() } else { 0 }),
            Reverse(item.created_at),
        )
    }

    fn matches_item(&self, item: &FeedItem) -> bool {
        let (section, rank, time) = Self::order_fields(item);
        self.section == section && self.rank == rank && self.time == time && self.id == item.id
    }
}

/// Newest first; ids break ties.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct TimeKey {
    time: Reverse<i64>,
    id: String,
}

impl TimeKey {
    fn of(item: &FeedItem) -> Self {
        Self { time: Reverse(item.created_at), id: item.id.clone() }
    }
}

/// The badge (feed.md 3.7): open requests plus unread notices, over active
/// items; `unread` counts every unread visible item (Mark All Read).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    pub open_requests: usize,
    pub unread_notices: usize,
    pub unread: usize,
}

impl Counts {
    pub fn badge(&self) -> usize {
        self.open_requests.saturating_add(self.unread_notices)
    }
}

#[derive(Default)]
pub(crate) struct Ledger {
    /// Mirror + pending intents, by id.
    pub(crate) visible: HashMap<String, FeedItem>,
    /// The panel list: active items (not archived, not snoozed).
    list: BTreeSet<ListKey>,
    list_key: HashMap<String, ListKey>,
    /// Every visible item, newest first.
    timeline: BTreeSet<TimeKey>,
    pub(crate) counts: Counts,
    /// Items hidden by a snooze, until when: they come back when `now`
    /// passes it.
    snoozed: HashMap<String, i64>,
    /// The same snoozes in wake order, so a commit reads only the ones due.
    wakes: BTreeSet<(i64, String)>,
}

impl Ledger {
    /// O(1) check for whether any snoozed item is due by `now`.
    pub(crate) fn has_woken(&self, now: i64) -> bool {
        self.wakes.first().is_some_and(|(until, _)| *until <= now)
    }

    /// Snoozed items whose time has come by `now`.
    // perf-hot: 1us feed-mirror-commit (every mirror commit, frame tick included)
    pub(crate) fn woken(&self, now: i64) -> Vec<String> {
        self.wakes.iter().take_while(|(until, _)| *until <= now).map(|(_, id)| id.clone()).collect()
    }

    fn snooze(&mut self, id: &str, until: i64) {
        if let Some(old) = self.snoozed.insert(id.to_owned(), until) {
            self.wakes.remove(&(old, id.to_owned()));
        }
        self.wakes.insert((until, id.to_owned()));
    }

    fn unsnooze(&mut self, id: &str) {
        if let Some(old) = self.snoozed.remove(id) {
            self.wakes.remove(&(old, id.to_owned()));
        }
    }

    /// How many items the panel list holds.
    pub(crate) fn list_len(&self) -> usize {
        self.list.len()
    }

    /// The panel list's ids, in order.
    pub(crate) fn list_ids(&self) -> impl Iterator<Item = &str> {
        self.list.iter().map(|key| key.id.as_str())
    }

    /// Every visible id, newest first.
    pub(crate) fn timeline_ids(&self) -> impl Iterator<Item = &str> {
        self.timeline.iter().map(|key| key.id.as_str())
    }

    /// Recomputes `ids` from the mirror and the intents; returns the ids
    /// whose visible value or list membership changed, plus every `forced`
    /// id (an intent on it started or settled, so its pending mark moved).
    pub(crate) fn update<'a>(
        &mut self,
        ids: impl IntoIterator<Item = &'a str>,
        source: &Source<'_>,
        now: i64,
        forced: &HashSet<String>,
    ) -> Vec<String> {
        let Source { confirmed, pending, user, device } = *source;
        let mut changed = Vec::new();
        let mut seen = HashSet::new();
        for id in ids {
            if !seen.insert(id) {
                continue;
            }
            let was_active = self.list_key.contains_key(id);
            // Borrow `confirmed.get(id)` directly when no pending intent touches `id`, so
            // unchanged items compare by reference with zero `FeedItem` clones.
            let touched_by_pending =
                !pending.is_empty() && pending.iter().any(|intent| intent.touches(id));
            let new = if touched_by_pending {
                overlay(id, confirmed, pending, user, device)
            } else {
                let candidate = confirmed.get(id);
                let is_active = candidate.is_some_and(|item| item.is_active(now));
                if self.visible.get(id) == candidate && was_active == is_active {
                    if forced.contains(id) {
                        changed.push(id.to_owned());
                    }
                    continue;
                }
                candidate.cloned()
            };
            let is_active = new.as_ref().is_some_and(|item| item.is_active(now));
            let old = self.visible.get(id);
            if touched_by_pending && old == new.as_ref() && was_active == is_active {
                if forced.contains(id) {
                    changed.push(id.to_owned());
                }
                continue;
            }
            let old_meta = old.map(|item| {
                (item.is_unread(), item.is_request(), item.is_open_request(), item.created_at)
            });
            if let Some((unread, is_request, open_request, _)) = old_meta {
                self.count_flags(unread, is_request, open_request, was_active, -1);
            }
            match new {
                Some(new) => {
                    self.count_flags(
                        new.is_unread(),
                        new.is_request(),
                        new.is_open_request(),
                        is_active,
                        1,
                    );
                    let same_time = old_meta
                        .is_some_and(|(_, _, _, old_created_at)| old_created_at == new.created_at);
                    if !same_time {
                        if let Some((_, _, _, old_created_at)) = old_meta {
                            self.timeline.remove(&TimeKey {
                                time: Reverse(old_created_at),
                                id: id.to_owned(),
                            });
                        }
                        self.timeline.insert(TimeKey::of(&new));
                    }
                    let keep_list_key = was_active
                        && is_active
                        && self.list_key.get(id).is_some_and(|key| key.matches_item(&new));
                    if !keep_list_key {
                        if let Some(key) = self.list_key.remove(id) {
                            self.list.remove(&key);
                        }
                        if is_active {
                            let key = ListKey::of(&new);
                            self.list.insert(key.clone());
                            self.list_key.insert(id.to_owned(), key);
                        }
                    }
                    match new.snoozed_until {
                        Some(until) if !new.is_archived() && until > now => {
                            if self.snoozed.get(id).copied() != Some(until) {
                                self.snooze(id, until);
                            }
                        }
                        _ => {
                            if self.snoozed.contains_key(id) {
                                self.unsnooze(id);
                            }
                        }
                    }
                    self.visible.insert(id.to_owned(), new);
                }
                None => {
                    if let Some((_, _, _, old_created_at)) = old_meta {
                        self.timeline
                            .remove(&TimeKey { time: Reverse(old_created_at), id: id.to_owned() });
                    }
                    if let Some(key) = self.list_key.remove(id) {
                        self.list.remove(&key);
                    }
                    if self.snoozed.contains_key(id) {
                        self.unsnooze(id);
                    }
                    self.visible.remove(id);
                }
            }
            changed.push(id.to_owned());
        }
        changed
    }

    fn count_flags(
        &mut self,
        unread: bool,
        is_request: bool,
        open_request: bool,
        active: bool,
        sign: isize,
    ) {
        let add = |value: &mut usize| *value = value.saturating_add_signed(sign);
        if unread {
            add(&mut self.counts.unread);
        }
        if !active {
            return;
        }
        if open_request {
            add(&mut self.counts.open_requests);
        }
        if !is_request && unread {
            add(&mut self.counts.unread_notices);
        }
    }
}

/// One item with the pending intents applied, in send order.
/// What the visible items are made of: the owners' items and the intents
/// on top, as `user` on `device`.
#[derive(Clone, Copy)]
pub(crate) struct Source<'a> {
    pub(crate) confirmed: &'a HashMap<String, FeedItem>,
    pub(crate) pending: &'a [Intent],
    pub(crate) user: &'a str,
    pub(crate) device: &'a str,
}

pub(crate) fn overlay(
    id: &str,
    confirmed: &HashMap<String, FeedItem>,
    pending: &[Intent],
    user: &str,
    device: &str,
) -> Option<FeedItem> {
    let mut item = confirmed.get(id)?.clone();
    for intent in pending {
        intent.apply(&mut item, user, device);
    }
    Some(item)
}
