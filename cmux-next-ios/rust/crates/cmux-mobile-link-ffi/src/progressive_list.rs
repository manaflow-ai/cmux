//! A long Workspaces list that is live from its first page (the "progressive" read).
//!
//! The phone reads a Mac's list as the pages of one snapshot `S` (`list-workspaces-snapshot-v1`),
//! and the Mac's tree events keep arriving while the pages are read. Until now the events waited
//! for the last page: the rows on screen were the snapshot's, not live, for as long as the read
//! took (90 s for 1,488 workspaces on a bad cellular link). Here the rows the phone holds are live
//! from the first page on, and each later page is brought up to date as it arrives.
//!
//! This module is the rule, with no row values in it: it knows which workspaces the phone *holds*
//! (a page or an event gave it the whole row), which it must never show (closed since `S`), and
//! which events it keeps for a row that has not come yet. Swift keeps the rows and the events (by
//! `token`) and does what the verdicts say.
//!
//! # The rule
//!
//! For an event about workspace `w`:
//!
//! | `w` is | event | verdict |
//! | --- | --- | --- |
//! | held | any | `Apply` (a close also forgets `w` and tombstones it) |
//! | not held | `Whole`, in range: it carries the whole row (added, moved, renamed, changed) and the row's place is among the rows the phone shows | `Apply`: the row comes into the list; `w` is held from here, and events kept for it are freed |
//! | not held | `Whole`, out of range: its place is past the rows the phone shows | `Defer` as the row's *base*: it replaces the page's row when the pages reach it; events kept before it are freed |
//! | not held | `Nested` (a tab, pane or screen changed; a title) | `Defer`: replayed, in order, over the row when it comes |
//! | not held | `Closed` | `Drop`, and `w` is tombstoned: its page row is never taken |
//!
//! "In range" is Swift's to say (it knows the Mac's order and how far the pages reach). A row
//! kept as a base whose place comes into range later (the pages reached it, the Mac's order
//! changed, or the row is new and no page will ever bring it) is asked for with
//! [`ProgressiveList::promote`]; [`ProgressiveList::bases`] lists the candidates.
//!
//! For a page's rows, in the page's order: a row the phone holds already is skipped (what it
//! holds is newer), a tombstoned row is skipped, and any other row is taken: replaced by its kept
//! base when there is one, with the kept `Nested` events replayed over it in order.
//!
//! So at every step the rows the phone holds are rows of the Mac's list as it is now, each with
//! its current value: none closed, none twice, none stale. And once the last page is in, the
//! phone holds every row of `S` that still exists and every row added since.
//!
//! # Bounds
//!
//! At most [`ProgressiveList::with_limits`]' `total` kept events in all and `per_row` for one
//! workspace. A workspace past either is *tainted*: its kept events are freed, later ones are
//! dropped, and its page row is not taken (it would be stale). It reaches the list with the
//! whole list's own catch-up after the last page, as every row did before this module.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, PoisonError};

/// Kept events for all rows at most, by default.
pub const PROGRESSIVE_KEPT_TOTAL: u32 = 8192;
/// Kept events for one row at most, by default.
pub const PROGRESSIVE_KEPT_PER_ROW: u32 = 256;

/// What an event is, to the rule.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ProgressiveEvent {
    /// A workspace event that carries the whole row: `workspace-added`, `-moved`, `-renamed`,
    /// `-changed`. `in_range`: the row's place is among the rows the phone shows.
    Whole { in_range: bool },
    /// `workspace-closed`.
    Closed,
    /// A change inside the row (a screen, pane or tab event, a title), or a workspace event
    /// with no row.
    Nested,
}

/// What Swift does with the event.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ProgressiveAction {
    /// Apply it to the rows held, now.
    Apply,
    /// Keep it under its token: a later page's row will ask for it.
    Defer,
    /// Forget it.
    Drop,
}

/// The verdict on one event.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProgressiveVerdict {
    pub action: ProgressiveAction,
    /// Tokens kept before that nothing will ask for any more: free them.
    pub freed: Vec<u64>,
}

/// One row of a page.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProgressivePageRow {
    pub workspace: u64,
    /// False: skip the row (held already, closed since the snapshot, or tainted).
    pub take: bool,
    /// The kept event whose row replaces the page's (the newest out-of-range `Whole`).
    pub base: Option<u64>,
    /// The kept events to replay over the row, oldest first.
    pub replay: Vec<u64>,
}

/// Counts, for logs and tests.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Record)]
pub struct ProgressiveStats {
    pub held: u32,
    pub closed: u32,
    pub kept: u32,
    pub tainted: u32,
    pub applied: u64,
    pub deferred: u64,
    pub dropped: u64,
}

#[derive(Default)]
struct Kept {
    base: Option<u64>,
    replay: Vec<u64>,
}

impl Kept {
    fn len(&self) -> usize {
        self.replay.len() + usize::from(self.base.is_some())
    }

    fn drain(mut self) -> Vec<u64> {
        let mut freed = std::mem::take(&mut self.replay);
        freed.extend(self.base.take());
        freed
    }
}

struct Rule {
    total: usize,
    per_row: usize,
    held: HashSet<u64>,
    closed: HashSet<u64>,
    kept: HashMap<u64, Kept>,
    kept_count: usize,
    tainted: HashSet<u64>,
    applied: u64,
    deferred: u64,
    dropped: u64,
}

impl Rule {
    fn new(total: usize, per_row: usize) -> Self {
        Self {
            total: total.max(1),
            per_row: per_row.max(1),
            held: HashSet::new(),
            closed: HashSet::new(),
            kept: HashMap::new(),
            kept_count: 0,
            tainted: HashSet::new(),
            applied: 0,
            deferred: 0,
            dropped: 0,
        }
    }

    fn free(&mut self, workspace: u64) -> Vec<u64> {
        let freed = self.kept.remove(&workspace).map(Kept::drain).unwrap_or_default();
        self.kept_count = self.kept_count.saturating_sub(freed.len());
        freed
    }

    fn verdict(&mut self, action: ProgressiveAction, freed: Vec<u64>) -> ProgressiveVerdict {
        match action {
            ProgressiveAction::Apply => self.applied += 1,
            ProgressiveAction::Defer => self.deferred += 1,
            ProgressiveAction::Drop => self.dropped += 1,
        }
        ProgressiveVerdict { action, freed }
    }

    fn event(&mut self, workspace: u64, event: ProgressiveEvent, token: u64) -> ProgressiveVerdict {
        if self.held.contains(&workspace) {
            if event == ProgressiveEvent::Closed {
                self.held.remove(&workspace);
                self.closed.insert(workspace);
            }
            return self.verdict(ProgressiveAction::Apply, Vec::new());
        }
        match event {
            ProgressiveEvent::Closed => {
                self.closed.insert(workspace);
                self.tainted.remove(&workspace);
                let freed = self.free(workspace);
                self.verdict(ProgressiveAction::Drop, freed)
            }
            ProgressiveEvent::Whole { in_range } => {
                // A replayed event for a row that closed since must not bring it back: a close
                // is the last word on an id (the Mac never gives a closed workspace's id again).
                if self.closed.contains(&workspace) {
                    return self.verdict(ProgressiveAction::Drop, Vec::new());
                }
                // The whole row: nothing kept before it matters, and a tainted row is whole again.
                self.tainted.remove(&workspace);
                let freed = self.free(workspace);
                if in_range {
                    self.held.insert(workspace);
                    return self.verdict(ProgressiveAction::Apply, freed);
                }
                if self.kept_count >= self.total {
                    self.tainted.insert(workspace);
                    return self.verdict(ProgressiveAction::Drop, freed);
                }
                self.kept.insert(workspace, Kept { base: Some(token), replay: Vec::new() });
                self.kept_count += 1;
                self.verdict(ProgressiveAction::Defer, freed)
            }
            ProgressiveEvent::Nested => {
                if self.closed.contains(&workspace) || self.tainted.contains(&workspace) {
                    return self.verdict(ProgressiveAction::Drop, Vec::new());
                }
                let of_row = self.kept.get(&workspace).map_or(0, Kept::len);
                if self.kept_count >= self.total || of_row >= self.per_row {
                    let freed = self.free(workspace);
                    self.tainted.insert(workspace);
                    return self.verdict(ProgressiveAction::Drop, freed);
                }
                self.kept.entry(workspace).or_default().replay.push(token);
                self.kept_count += 1;
                self.verdict(ProgressiveAction::Defer, Vec::new())
            }
        }
    }

    fn page(&mut self, workspaces: &[u64]) -> Vec<ProgressivePageRow> {
        workspaces
            .iter()
            .map(|&workspace| {
                let skip = self.held.contains(&workspace)
                    || self.closed.contains(&workspace)
                    || self.tainted.contains(&workspace);
                if skip {
                    return ProgressivePageRow { workspace, take: false, base: None, replay: Vec::new() };
                }
                let kept = self.kept.remove(&workspace).unwrap_or_default();
                self.kept_count = self.kept_count.saturating_sub(kept.len());
                self.held.insert(workspace);
                ProgressivePageRow { workspace, take: true, base: kept.base, replay: kept.replay }
            })
            .collect()
    }

    fn bases(&self) -> Vec<u64> {
        let mut ids =
            self.kept.iter().filter(|(_, kept)| kept.base.is_some()).map(|(id, _)| *id).collect::<Vec<_>>();
        ids.sort_unstable();
        ids
    }

    fn promote(&mut self, workspaces: &[u64]) -> Vec<ProgressivePageRow> {
        workspaces
            .iter()
            .map(|&workspace| {
                let ready = !self.held.contains(&workspace)
                    && !self.closed.contains(&workspace)
                    && !self.tainted.contains(&workspace)
                    && self.kept.get(&workspace).is_some_and(|kept| kept.base.is_some());
                if !ready {
                    return ProgressivePageRow { workspace, take: false, base: None, replay: Vec::new() };
                }
                let kept = self.kept.remove(&workspace).unwrap_or_default();
                self.kept_count = self.kept_count.saturating_sub(kept.len());
                self.held.insert(workspace);
                ProgressivePageRow { workspace, take: true, base: kept.base, replay: kept.replay }
            })
            .collect()
    }

    fn stats(&self) -> ProgressiveStats {
        let count = |n: usize| u32::try_from(n).unwrap_or(u32::MAX);
        ProgressiveStats {
            held: count(self.held.len()),
            closed: count(self.closed.len()),
            kept: count(self.kept_count),
            tainted: count(self.tainted.len()),
            applied: self.applied,
            deferred: self.deferred,
            dropped: self.dropped,
        }
    }
}

/// The rule for one read of one Mac's list. Calls come from the projection's actor; the lock only
/// makes the object shareable.
#[derive(uniffi::Object)]
pub struct ProgressiveList {
    rule: Mutex<Rule>,
}

impl ProgressiveList {
    fn with<T>(&self, body: impl FnOnce(&mut Rule) -> T) -> T {
        body(&mut self.rule.lock().unwrap_or_else(PoisonError::into_inner))
    }
}

#[uniffi::export]
impl ProgressiveList {
    /// A read that holds nothing yet, with the default bounds.
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Self::with_limits(PROGRESSIVE_KEPT_TOTAL, PROGRESSIVE_KEPT_PER_ROW)
    }

    /// A read that keeps at most `total` events in all and `per_row` for one workspace.
    #[uniffi::constructor]
    pub fn with_limits(total: u32, per_row: u32) -> Arc<Self> {
        Arc::new(Self { rule: Mutex::new(Rule::new(total as usize, per_row as usize)) })
    }

    /// The verdict on an event about `workspace`, kept under `token` when it is deferred.
    pub fn event(&self, workspace: u64, event: ProgressiveEvent, token: u64) -> ProgressiveVerdict {
        self.with(|rule| rule.event(workspace, event, token))
    }

    /// What to do with each row of a page (its workspaces' ids, in the page's order).
    pub fn page(&self, workspaces: Vec<u64>) -> Vec<ProgressivePageRow> {
        self.with(|rule| rule.page(&workspaces))
    }

    /// The workspaces kept as a base (an out-of-range whole row), ascending: the candidates for
    /// [`promote`](Self::promote).
    pub fn bases(&self) -> Vec<u64> {
        self.with(|rule| rule.bases())
    }

    /// Brings rows kept as a base into the list (their place came into range): for each, its base
    /// and the events to replay over it, as [`page`](Self::page) answers; `take` false for one
    /// with no base, or held, closed or tainted.
    pub fn promote(&self, workspaces: Vec<u64>) -> Vec<ProgressivePageRow> {
        self.with(|rule| rule.promote(&workspaces))
    }

    /// Whether the phone holds `workspace`'s row.
    pub fn holds(&self, workspace: u64) -> bool {
        self.with(|rule| rule.held.contains(&workspace))
    }

    /// The workspaces whose page row was not taken because the phone kept too many events for
    /// them: the whole list's catch-up brings them.
    pub fn tainted(&self) -> Vec<u64> {
        self.with(|rule| {
            let mut ids = rule.tainted.iter().copied().collect::<Vec<_>>();
            ids.sort_unstable();
            ids
        })
    }

    pub fn stats(&self) -> ProgressiveStats {
        self.with(|rule| rule.stats())
    }
}

#[cfg(test)]
#[path = "progressive_list_tests.rs"]
mod tests;
