//! Revisioned keyed row windows and their minimal edits.
//!
//! One contract by which Rust tells a view what changed in a list it shows: the macOS app's lists
//! (sidebar rows, a pane's tab strip, badges) read rows that Rust computed, and a remote window's
//! client (acpmux's chat window, the daemon's history windows) reads the same shape over its socket
//! (handoff/rewrites/R-SWIFT-MIRRORS/DESIGN.md section 4.2). A view never holds a copy of the state
//! the rows come from, and never diffs two lists itself.
//!
//! - [`Rows`]: a list of keyed rows in view order; each key once (the constructor refuses a key
//!   twice).
//! - [`Window`] (the producer side): give it the whole current list each time it may have changed
//!   (level-triggered: a missed or coalesced change can never leave a receiver behind); it answers
//!   nothing when the list is the one it sent last, else one [`Diff`] from the list it sent last.
//! - [`Diff`]: the first message, or the one after [`Window::invalidate`], is a [`Diff::Reset`]
//!   with every row; every later one is a [`Diff::Edit`] from revision `base` to `revision`.
//! - [`Edit`]: the rows that left (by their base index), the rows that changed places (base index
//!   to new index), the new rows (by their new index) and the kept rows whose value changed.
//!   Minimal: no edit with fewer removed, inserted, moved or changed rows gives the same list. The
//!   moves are the kept rows outside one longest increasing subsequence of their new indices, so a
//!   row that moved is named and the others keep their places (a view moves one row view, never all
//!   of them).
//! - [`Applied`] (the receiver side): the reference apply. A receiver applies an edit only to the
//!   revision it starts from, and refuses a gap or an edit that does not fit its rows (the receiver
//!   asks its producer for a reset); a refused edit leaves its rows as they were.
//!
//! Indices: removed rows and move sources are base indices; inserted rows and move targets are new
//! indices, as in a batch update (NSCollectionView, UICollectionView). Changed rows are new indices
//! and apply after the structure: unlike a batch update's reloads, which name base indices, so a
//! view that hands an edit to a collection view reconfigures the changed rows after the batch. To
//! apply: put the moved and inserted rows at their new indices, fill every other new index with the
//! base rows that neither left nor moved, in base order, then replace the changed values. A move's
//! base and new index can be equal: the row still changes places against the rows around it
//! (`[a, b, c]` to `[c, b, a]` moves `a` and `b`, and `b` stays at index 1). A view that animates
//! knows each moved row's old and new place from the edit itself. An edit with no removed, moved or
//! inserted row only replaces values: O(changed rows).
//!
//! Revisions compare by equality only (a receiver applies an edit whose `base` equals the revision
//! it holds), never by order: they count up by one per message with wrapping arithmetic.

use std::collections::{HashMap, HashSet};
use std::fmt;

/// Test support: per-frame work counters and the flat-in-N contract of a list view.
#[cfg(any(test, feature = "frame-work"))]
pub mod frame_work;
use std::hash::Hash;

/// A list of keyed rows in view order, each key once.
#[derive(Clone, Debug)]
pub struct Rows<K, R> {
    keys: Vec<K>,
    rows: Vec<R>,
    /// Each key's index in `keys`: kept with them, so a diff finds a key in O(1).
    index: HashMap<K, usize>,
}

/// [`Rows::new`] got the same key twice.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DuplicateKey<K>(pub K);

impl<K: fmt::Debug> fmt::Display for DuplicateKey<K> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "the key {:?} is in the rows twice", self.0)
    }
}

impl<K: fmt::Debug> std::error::Error for DuplicateKey<K> {}

impl<K: Eq + Hash + Clone, R> Rows<K, R> {
    /// The rows in view order, or the first key that comes twice.
    pub fn new(rows: impl IntoIterator<Item = (K, R)>) -> Result<Self, DuplicateKey<K>> {
        let rows = rows.into_iter();
        let (expected, _) = rows.size_hint();
        let mut keys = Vec::with_capacity(expected);
        let mut values = Vec::with_capacity(expected);
        let mut index = HashMap::with_capacity(expected);
        for (key, row) in rows {
            let at = keys.len();
            if index.insert(key.clone(), at).is_some() {
                return Err(DuplicateKey(key));
            }
            keys.push(key);
            values.push(row);
        }
        Ok(Self { keys, rows: values, index })
    }

    /// No rows.
    pub fn empty() -> Self {
        Self { keys: Vec::new(), rows: Vec::new(), index: HashMap::new() }
    }

    /// The index of `key`, if the rows have it.
    pub fn position(&self, key: &K) -> Option<usize> {
        self.index.get(key).copied()
    }

    /// The row of `key`, if the rows have it.
    pub fn get(&self, key: &K) -> Option<&R> {
        self.position(key).and_then(|at| self.rows.get(at))
    }
}

impl<K, R> Rows<K, R> {
    /// The number of rows.
    pub fn len(&self) -> usize {
        self.keys.len()
    }

    /// Whether there are no rows.
    pub fn is_empty(&self) -> bool {
        self.keys.is_empty()
    }

    /// The keys in view order.
    pub fn keys(&self) -> &[K] {
        &self.keys
    }

    /// The rows in view order (the row of `keys()[i]` is `rows()[i]`).
    pub fn rows(&self) -> &[R] {
        &self.rows
    }

    /// The keys and rows in view order.
    pub fn iter(&self) -> impl Iterator<Item = (&K, &R)> {
        self.keys.iter().zip(&self.rows)
    }
}

/// Two lists are equal when they hold the same keys with the same rows in the same order.
impl<K: PartialEq, R: PartialEq> PartialEq for Rows<K, R> {
    fn eq(&self, other: &Self) -> bool {
        self.keys == other.keys && self.rows == other.rows
    }
}

impl<K: Eq, R: Eq> Eq for Rows<K, R> {}

/// What changed in a window since the message before it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Diff<K, R> {
    /// Every row, in order: a receiver drops what it holds, whatever its revision.
    Reset { revision: u64, rows: Rows<K, R> },
    /// The change from revision `base` (which a receiver must hold) to `revision`.
    Edit { base: u64, revision: u64, edit: Edit<K, R> },
}

impl<K, R> Diff<K, R> {
    /// The revision a receiver holds after it applied this diff.
    pub fn revision(&self) -> u64 {
        match self {
            Self::Reset { revision, .. } | Self::Edit { revision, .. } => *revision,
        }
    }
}

/// A kept row that changed places: from its index in the base list to its index in the new list.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Move {
    pub from: usize,
    pub to: usize,
}

/// A row and its index in the new list.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Placed<K, R> {
    pub at: usize,
    pub key: K,
    pub row: R,
}

/// The change from a base list to a new list (see the crate documentation for the index rules).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Edit<K, R> {
    /// The base indices of the rows the new list does not have, ascending.
    pub removed: Vec<usize>,
    /// The kept rows that change places, ascending by their new index. Every other kept row keeps
    /// its order relative to the other unlisted kept rows.
    pub moved: Vec<Move>,
    /// The rows the base list did not have, ascending by their new index.
    pub inserted: Vec<Placed<K, R>>,
    /// The kept rows (moved or not) whose value changed, ascending by their new index.
    pub changed: Vec<Placed<K, R>>,
    /// The number of rows in the new list.
    pub count: usize,
}

impl<K, R> Edit<K, R> {
    /// Whether a row leaves, comes or changes places (else only values change).
    pub fn is_structural(&self) -> bool {
        !self.removed.is_empty() || !self.moved.is_empty() || !self.inserted.is_empty()
    }

    /// Whether the new list equals the base list.
    pub fn is_empty(&self) -> bool {
        !self.is_structural() && self.changed.is_empty()
    }
}

/// The producer side of one window: the list it sent last and the revision of that message.
#[derive(Clone, Debug)]
pub struct Window<K, R> {
    revision: u64,
    /// None before the first message and after [`Window::invalidate`]: the next message is a reset.
    sent: Option<Rows<K, R>>,
}

impl<K: Eq + Hash + Clone, R: Clone + PartialEq> Default for Window<K, R> {
    fn default() -> Self {
        Self::new()
    }
}

impl<K: Eq + Hash + Clone, R: Clone + PartialEq> Window<K, R> {
    /// A window whose first message has revision 1.
    pub fn new() -> Self {
        Self::starting_after(0)
    }

    /// A window whose first message has revision `revision + 1`: a window that replaces another one
    /// for the same receiver (a new spec) goes on from the old one's revision.
    pub fn starting_after(revision: u64) -> Self {
        Self { revision, sent: None }
    }

    /// The revision of the last message (0, or the `starting_after` revision, before the first
    /// one).
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The list the last message brought a receiver to; None before the first message and after
    /// [`Window::invalidate`].
    pub fn sent(&self) -> Option<&Rows<K, R>> {
        self.sent.as_ref()
    }

    /// The next message is a reset: the receiver asked for every row (it saw a gap or refused an
    /// edit), or the window shows something else now.
    pub fn invalidate(&mut self) {
        self.sent = None;
    }

    /// The message that brings a receiver from the last list to `rows`: None when `rows` is that
    /// list, a reset for the first message and after [`Window::invalidate`], else the minimal edit.
    pub fn next(&mut self, rows: Rows<K, R>) -> Option<Diff<K, R>> {
        let revision = self.revision.wrapping_add(1);
        let diff = match &self.sent {
            None => Diff::Reset { revision, rows: rows.clone() },
            Some(sent) => {
                let edit = edit_between(sent, &rows);
                if edit.is_empty() {
                    return None;
                }
                Diff::Edit { base: self.revision, revision, edit }
            }
        };
        self.revision = revision;
        self.sent = Some(rows);
        Some(diff)
    }
}

/// The minimal edit from `base` to `new`: O(n) for stable key order or prefix/suffix-matched
/// edits, otherwise O(m log m) over only the differing middle slice `m <= n`, hashing each middle
/// base key at most once. The kept rows keep their places along one longest increasing run of
/// their new indices, and only the others move.
fn edit_between<K: Eq + Hash + Clone, R: Clone + PartialEq>(
    base: &Rows<K, R>,
    new: &Rows<K, R>,
) -> Edit<K, R> {
    let base_len = base.len();
    let new_len = new.len();

    // Common prefix of identical keys needs no hash lookup or LIS work.
    let prefix = base.keys.iter().zip(&new.keys).take_while(|(a, b)| a == b).count();

    // Stable key order needs no position lookup or increasing-subsequence search.
    if prefix == base_len && prefix == new_len {
        let mut changed = Vec::new();
        for (at, (before, (key, row))) in base.rows.iter().zip(new.iter()).enumerate() {
            if before != row {
                changed.push(Placed { at, key: key.clone(), row: row.clone() });
            }
        }
        return Edit {
            removed: Vec::new(),
            moved: Vec::new(),
            inserted: Vec::new(),
            changed,
            count: new_len,
        };
    }

    // Common suffix of identical keys (disjoint from `prefix`): because keys are unique, every
    // prefix row precedes every middle row and every suffix row follows every middle row, so any
    // LIS over all kept rows necessarily contains the entire prefix and suffix.
    let max_suffix = base_len.min(new_len).saturating_sub(prefix);
    let suffix = base
        .keys
        .iter()
        .rev()
        .zip(new.keys.iter().rev())
        .take(max_suffix)
        .take_while(|(a, b)| a == b)
        .count();

    let base_end = base_len.saturating_sub(suffix);
    let new_end = new_len.saturating_sub(suffix);
    let base_mid_len = base_end.saturating_sub(prefix);
    let new_mid_len = new_end.saturating_sub(prefix);

    let mut removed = Vec::new();
    let mut moved = Vec::new();
    let mut inserted = Vec::new();
    let mut changed = Vec::new();

    // Prefix value changes (ascending new indices 0..prefix).
    for (at, ((before, key), row)) in base
        .rows
        .iter()
        .take(prefix)
        .zip(new.keys.iter().take(prefix))
        .zip(new.rows.iter().take(prefix))
        .enumerate()
    {
        if before != row {
            changed.push(Placed { at, key: key.clone(), row: row.clone() });
        }
    }

    if base_mid_len == 0 {
        // Pure insertion into `prefix..new_end`: zero hash lookups and zero LIS work.
        inserted.reserve(new_mid_len);
        for (offset, (key, row)) in new
            .keys
            .get(prefix..new_end)
            .unwrap_or_default()
            .iter()
            .zip(new.rows.get(prefix..new_end).unwrap_or_default())
            .enumerate()
        {
            inserted.push(Placed {
                at: prefix.saturating_add(offset),
                key: key.clone(),
                row: row.clone(),
            });
        }
    } else if new_mid_len == 0 {
        // Pure removal of `prefix..base_end`: zero hash lookups and zero LIS work.
        removed.extend(prefix..base_end);
    } else {
        // Map each kept new-middle index to its base index while scanning `base_mid` once,
        // eliminating the second HashMap lookup pass over `new`.
        let mut base_for_new = vec![usize::MAX; new_mid_len];
        let mut kept: Vec<Move> = Vec::with_capacity(base_mid_len.min(new_mid_len));
        let mut last_to: Option<usize> = None;
        let mut strictly_increasing = true;
        for (offset, key) in base.keys.get(prefix..base_end).unwrap_or_default().iter().enumerate()
        {
            let from = prefix.saturating_add(offset);
            match new.position(key) {
                Some(to) => {
                    if let Some(slot) = to.checked_sub(prefix).and_then(|i| base_for_new.get_mut(i))
                    {
                        *slot = from;
                    }
                    if let Some(prev) = last_to
                        && to <= prev
                    {
                        strictly_increasing = false;
                    }
                    last_to = Some(to);
                    kept.push(Move { from, to });
                }
                None => removed.push(from),
            }
        }
        if !strictly_increasing {
            moved = moved_outside_lis(&kept);
        }
        for (offset, ((key, row), &from)) in new
            .keys
            .get(prefix..new_end)
            .unwrap_or_default()
            .iter()
            .zip(new.rows.get(prefix..new_end).unwrap_or_default())
            .zip(&base_for_new)
            .enumerate()
        {
            let at = prefix.saturating_add(offset);
            if from == usize::MAX {
                inserted.push(Placed { at, key: key.clone(), row: row.clone() });
            } else if base.rows.get(from).is_some_and(|before| before != row) {
                changed.push(Placed { at, key: key.clone(), row: row.clone() });
            }
        }
    }

    // Suffix value changes (ascending new indices new_end..new_len).
    for (offset, ((before, key), row)) in base
        .rows
        .get(base_end..base_len)
        .unwrap_or_default()
        .iter()
        .zip(new.keys.get(new_end..new_len).unwrap_or_default())
        .zip(new.rows.get(new_end..new_len).unwrap_or_default())
        .enumerate()
    {
        if before != row {
            changed.push(Placed {
                at: new_end.saturating_add(offset),
                key: key.clone(),
                row: row.clone(),
            });
        }
    }

    Edit { removed, moved, inserted, changed, count: new_len }
}

/// Kept rows outside one longest strictly increasing subsequence of their `to` indices (patience
/// sorting with back links, O(n log n), O(n) for nearly-sorted runs). Ties between equally long
/// subsequences go to the one that ends at the smallest last value found first, so the same input
/// always marks the same rows. Returned ascending by `to`.
fn moved_outside_lis(kept: &[Move]) -> Vec<Move> {
    let n = kept.len();
    // tails[l]: the index (into `kept`) of the smallest last `to` of an increasing subsequence of
    // length l + 1 found so far; their `to` values increase strictly with l.
    let mut tails: Vec<usize> = Vec::with_capacity(n);
    // before[i]: the index before `i` in the subsequence ending at `i`, or `usize::MAX` for none.
    let mut before: Vec<usize> = Vec::with_capacity(n);
    for (i, step) in kept.iter().enumerate() {
        let value = step.to;
        let length = if let Some(&last_tail) = tails.last()
            && kept.get(last_tail).is_some_and(|last| last.to < value)
        {
            tails.len()
        } else {
            tails.partition_point(|&tail| kept.get(tail).is_some_and(|last| last.to < value))
        };
        before.push(
            length
                .checked_sub(1)
                .and_then(|shorter| tails.get(shorter).copied())
                .unwrap_or(usize::MAX),
        );
        match tails.get_mut(length) {
            Some(tail) => *tail = i,
            None => tails.push(i),
        }
    }
    let mut member = vec![false; n];
    let mut at = tails.last().copied().unwrap_or(usize::MAX);
    while at != usize::MAX {
        if let Some(mark) = member.get_mut(at) {
            *mark = true;
        }
        at = before.get(at).copied().unwrap_or(usize::MAX);
    }
    let moved_len = n.saturating_sub(tails.len());
    let mut moved = Vec::with_capacity(moved_len);
    for (&step, &keeps_place) in kept.iter().zip(&member) {
        if !keeps_place {
            moved.push(step);
        }
    }
    moved.sort_unstable_by_key(|step| step.to);
    moved
}

/// The receiver side of one window: the rows it shows and the revision they are at.
#[derive(Clone, Debug)]
pub struct Applied<K, R> {
    /// None until the first reset.
    revision: Option<u64>,
    rows: Rows<K, R>,
}

/// Why a receiver refused a diff. Either way it keeps its rows and asks its producer for a reset.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ApplyError {
    /// The edit starts from `base`, but the receiver holds `held` (None: no reset came yet).
    Gap { held: Option<u64>, base: u64 },
    /// The edit does not fit the rows the receiver holds.
    Malformed(Malformed),
}

/// How an edit does not fit the receiver's rows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Malformed {
    /// A base index is past the base rows, or a new index past the new count.
    IndexOutOfRange,
    /// A base row is removed or moved twice.
    BaseRowTwice,
    /// A new index gets two rows.
    NewIndexTwice,
    /// The base rows that stay and the inserted rows are fewer than the new count.
    TooFewRows,
    /// The base rows that stay and the inserted rows are more than the new count.
    TooManyRows,
    /// A changed row's key is not the key at its new index.
    KeyMismatch,
    /// The new list has a key twice.
    DuplicateKey,
    /// An edit that only changes values gives another count.
    CountMismatch,
}

impl fmt::Display for ApplyError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Gap { held: Some(held), base } => {
                write!(f, "the edit starts from revision {base}, but the receiver holds {held}")
            }
            Self::Gap { held: None, base } => {
                write!(
                    f,
                    "the edit starts from revision {base}, but the receiver holds no rows yet"
                )
            }
            Self::Malformed(why) => write!(f, "the edit does not fit the receiver's rows: {why:?}"),
        }
    }
}

impl std::error::Error for ApplyError {}

impl<K: Eq + Hash + Clone, R: Clone> Default for Applied<K, R> {
    fn default() -> Self {
        Self::new()
    }
}

impl<K: Eq + Hash + Clone, R: Clone> Applied<K, R> {
    /// A receiver that holds no rows yet: it takes only a reset.
    pub fn new() -> Self {
        Self { revision: None, rows: Rows::empty() }
    }

    /// The revision of the last diff applied; None before the first reset.
    pub fn revision(&self) -> Option<u64> {
        self.revision
    }

    /// The rows the receiver shows.
    pub fn rows(&self) -> &Rows<K, R> {
        &self.rows
    }

    /// Applies `diff`; a refused diff changes nothing.
    pub fn apply(&mut self, diff: Diff<K, R>) -> Result<(), ApplyError> {
        match diff {
            Diff::Reset { revision, rows } => {
                self.rows = rows;
                self.revision = Some(revision);
                Ok(())
            }
            Diff::Edit { base, revision, edit } => {
                if self.revision != Some(base) {
                    return Err(ApplyError::Gap { held: self.revision, base });
                }
                if edit.is_structural() {
                    apply_structural(&mut self.rows, edit).map_err(ApplyError::Malformed)?;
                } else {
                    replace_values(&mut self.rows, edit).map_err(ApplyError::Malformed)?;
                }
                self.revision = Some(revision);
                Ok(())
            }
        }
    }
}

/// An edit that only changes values, applied in place in O(changed rows); checked whole before the
/// first write, so a refused edit changes nothing.
fn replace_values<K: PartialEq, R>(
    rows: &mut Rows<K, R>,
    edit: Edit<K, R>,
) -> Result<(), Malformed> {
    if edit.count != rows.keys.len() {
        return Err(Malformed::CountMismatch);
    }
    for change in &edit.changed {
        match rows.keys.get(change.at) {
            None => return Err(Malformed::IndexOutOfRange),
            Some(key) if *key != change.key => return Err(Malformed::KeyMismatch),
            Some(_) => {}
        }
    }
    for change in edit.changed {
        if let Some(row) = rows.rows.get_mut(change.at) {
            *row = change.row;
        }
    }
    Ok(())
}

const STATE_STAY: u8 = 0;
const STATE_REMOVED: u8 = 1;
const STATE_MOVED: u8 = 2;

#[derive(Clone, Copy)]
enum SlotSource {
    Empty,
    Moved(usize),
    Inserted(usize),
}

/// Applies a structural edit to `base`, validating the entire edit read-only before mutating
/// anything so a refused edit leaves `base` untouched while accepted edits move existing rows
/// without cloning them.
fn apply_structural<K: Eq + Hash + Clone, R>(
    base: &mut Rows<K, R>,
    edit: Edit<K, R>,
) -> Result<(), Malformed> {
    let base_len = base.keys.len();
    // Fast path: pure append (no removals, no moves, every insertion at or past `base_len`).
    // Runs in O(inserted + changed) without touching existing rows or rebuilding `base.index`.
    if edit.removed.is_empty()
        && edit.moved.is_empty()
        && edit.inserted.iter().all(|p| p.at >= base_len)
    {
        return apply_append(base, edit);
    }

    let Edit { removed, moved, inserted, changed, count } = edit;
    let mut state = vec![STATE_STAY; base_len];
    for &from in &removed {
        let slot = state.get_mut(from).ok_or(Malformed::IndexOutOfRange)?;
        if *slot != STATE_STAY {
            return Err(Malformed::BaseRowTwice);
        }
        *slot = STATE_REMOVED;
    }
    // The new list holds the base rows that stay and the inserted ones: a `count` that differs is
    // refused here, before anything is allocated for it (a huge count would abort the process).
    match base_len.checked_sub(removed.len()).and_then(|kept| kept.checked_add(inserted.len())) {
        Some(expected) if count == expected => {}
        Some(expected) if count > expected => return Err(Malformed::TooFewRows),
        _ => return Err(Malformed::TooManyRows),
    }

    let mut slots = vec![SlotSource::Empty; count];
    for &Move { from, to } in &moved {
        let st = state.get_mut(from).ok_or(Malformed::IndexOutOfRange)?;
        if *st != STATE_STAY {
            return Err(Malformed::BaseRowTwice);
        }
        *st = STATE_MOVED;
        let slot = slots.get_mut(to).ok_or(Malformed::IndexOutOfRange)?;
        if !matches!(*slot, SlotSource::Empty) {
            return Err(Malformed::NewIndexTwice);
        }
        *slot = SlotSource::Moved(from);
    }
    for (ins_idx, placed) in inserted.iter().enumerate() {
        let slot = slots.get_mut(placed.at).ok_or(Malformed::IndexOutOfRange)?;
        if !matches!(*slot, SlotSource::Empty) {
            return Err(Malformed::NewIndexTwice);
        }
        *slot = SlotSource::Inserted(ins_idx);
    }

    // Fill free slots with staying base indices in base order (still read-only).
    let mut staying = state.iter().enumerate().filter(|&(_, &st)| st == STATE_STAY).map(|(i, _)| i);
    for slot in &mut slots {
        if matches!(*slot, SlotSource::Empty) {
            let from = staying.next().ok_or(Malformed::TooFewRows)?;
            *slot = SlotSource::Moved(from);
        }
    }
    if staying.next().is_some() {
        return Err(Malformed::TooManyRows);
    }

    // Validate `changed` before touching `base` (exact key check against the planned layout).
    for change in &changed {
        let src = *slots.get(change.at).ok_or(Malformed::IndexOutOfRange)?;
        let expected_key = match src {
            SlotSource::Moved(from) => base.keys.get(from),
            SlotSource::Inserted(ins_idx) => inserted.get(ins_idx).map(|p| &p.key),
            SlotSource::Empty => None,
        };
        match expected_key {
            None => return Err(Malformed::IndexOutOfRange),
            Some(held) if *held != change.key => return Err(Malformed::KeyMismatch),
            Some(_) => {}
        }
    }

    // Validate no duplicate keys in the resulting list: all surviving base keys are already
    // unique, so only inserted keys can collide (with a non-removed base key or with each other).
    if !inserted.is_empty() {
        let mut seen_inserted: HashSet<&K> = HashSet::with_capacity(inserted.len());
        for placed in &inserted {
            if let Some(&orig) = base.index.get(&placed.key)
                && state.get(orig).copied() != Some(STATE_REMOVED)
            {
                return Err(Malformed::DuplicateKey);
            }
            if !seen_inserted.insert(&placed.key) {
                return Err(Malformed::DuplicateKey);
            }
        }
    }

    // Phase 2: infallible commit — move every surviving row out of `base` with zero `R::clone()`.
    let mut old_keys: Vec<Option<K>> =
        std::mem::take(&mut base.keys).into_iter().map(Some).collect();
    let mut old_rows: Vec<Option<R>> =
        std::mem::take(&mut base.rows).into_iter().map(Some).collect();
    let mut ins_slots: Vec<Option<(K, R)>> =
        inserted.into_iter().map(|p| Some((p.key, p.row))).collect();

    base.index.clear();
    if base.index.capacity() < count {
        base.index.reserve(count.saturating_sub(base.index.len()));
    }
    let mut new_keys = Vec::with_capacity(count);
    let mut new_rows = Vec::with_capacity(count);
    for (at, src) in slots.into_iter().enumerate() {
        let taken = match src {
            SlotSource::Moved(from) => old_keys
                .get_mut(from)
                .and_then(Option::take)
                .zip(old_rows.get_mut(from).and_then(Option::take)),
            SlotSource::Inserted(ins_idx) => ins_slots.get_mut(ins_idx).and_then(Option::take),
            SlotSource::Empty => None,
        };
        if let Some((key, row)) = taken {
            base.index.insert(key.clone(), at);
            new_keys.push(key);
            new_rows.push(row);
        }
    }
    for Placed { at, row, .. } in changed {
        if let Some(slot) = new_rows.get_mut(at) {
            *slot = row;
        }
    }
    base.keys = new_keys;
    base.rows = new_rows;
    Ok(())
}

/// O(inserted + changed) in-place append fast path for edits with no removals or moves and all
/// insertions at `base.len()..count`. Validates completely before mutating `base`.
fn apply_append<K: Eq + Hash + Clone, R>(
    base: &mut Rows<K, R>,
    edit: Edit<K, R>,
) -> Result<(), Malformed> {
    let Edit { inserted, changed, count, .. } = edit;
    let base_len = base.keys.len();
    let tail_len = inserted.len();
    match base_len.checked_add(tail_len) {
        Some(expected) if count == expected => {}
        Some(expected) if count > expected => return Err(Malformed::TooFewRows),
        _ => return Err(Malformed::TooManyRows),
    }
    let mut tail_order: Vec<Option<usize>> = vec![None; tail_len];
    for (ins_idx, placed) in inserted.iter().enumerate() {
        let rel = placed.at.checked_sub(base_len).ok_or(Malformed::IndexOutOfRange)?;
        let slot = tail_order.get_mut(rel).ok_or(Malformed::IndexOutOfRange)?;
        if slot.is_some() {
            return Err(Malformed::NewIndexTwice);
        }
        *slot = Some(ins_idx);
    }
    for change in &changed {
        let expected_key = if change.at < base_len {
            base.keys.get(change.at)
        } else {
            change
                .at
                .checked_sub(base_len)
                .and_then(|rel| tail_order.get(rel).copied().flatten())
                .and_then(|ins_idx| inserted.get(ins_idx))
                .map(|p| &p.key)
        };
        match expected_key {
            None => return Err(Malformed::IndexOutOfRange),
            Some(held) if *held != change.key => return Err(Malformed::KeyMismatch),
            Some(_) => {}
        }
    }
    let mut seen_inserted: HashSet<&K> = HashSet::with_capacity(tail_len);
    for placed in &inserted {
        if base.index.contains_key(&placed.key) || !seen_inserted.insert(&placed.key) {
            return Err(Malformed::DuplicateKey);
        }
    }

    // All checks passed: append in place with zero clones of existing rows.
    let mut ins_slots: Vec<Option<(K, R)>> =
        inserted.into_iter().map(|p| Some((p.key, p.row))).collect();
    base.keys.reserve(tail_len);
    base.rows.reserve(tail_len);
    base.index.reserve(tail_len);
    for (rel, ins_idx) in tail_order.into_iter().enumerate() {
        if let Some((key, row)) = ins_idx.and_then(|i| ins_slots.get_mut(i).and_then(Option::take))
        {
            let at = base_len.saturating_add(rel);
            base.index.insert(key.clone(), at);
            base.keys.push(key);
            base.rows.push(row);
        }
    }
    for Placed { at, row, .. } in changed {
        if let Some(slot) = base.rows.get_mut(at) {
            *slot = row;
        }
    }
    Ok(())
}

#[cfg(test)]
mod view_rows_tests;
