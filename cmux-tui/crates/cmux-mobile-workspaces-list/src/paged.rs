//! The list in pages from one snapshot, with deltas after it (design:
//! `cmux-next-ios/docs/workspaces-snapshot-pages.md`).
//!
//! - **The Mac** ([`Snapshot`], [`delta_ops`]): it cuts snapshot S, the display
//!   sequence's entry ids plus each entry, at change seq N0. It sends the
//!   first page at once and the rest as pages. Each later change goes out as a
//!   [`Delta`] of anchor ops ("X now after Y"), never as indexes.
//! - **The phone** ([`PagedList`]): it holds S's ids, the entries and rows of
//!   the pages that have landed, and every delta since S in seq order. What
//!   it draws ([`PagedList::visible`]) is the longest prefix of the current
//!   order (S with every held delta applied) whose entries it has. So:
//!   - a delta for a row in a page not here yet waits and lands with its page;
//!   - a partial list is always an exact prefix of the Mac's list, with every
//!     header above its members;
//!   - no row moves when the list goes whole: the prefix only grows.
//!
//! The phone applies the Mac's ops exactly as given; it never orders the list.

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::display::DisplayEntry;

/// A workspace row's value as the list protocol negotiated it (today the
/// tree's workspace row; a slimmer row when the daemon channel offers one).
/// The pages and deltas carry it as given and never read it: order is the
/// sequence's alone.
pub type Row = serde_json::Value;

/// One anchor op.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Op {
    /// `entry` now goes right after `after` (`None`: first). It is new, moved
    /// or changed; it replaces the entry of the same id wherever that was.
    Put { entry: DisplayEntry, after: Option<String> },
    /// A workspace row's value changed in place.
    Row { id: String, row: Row },
    /// The entry is gone.
    Remove { id: String },
}

/// The changes since the last delta.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Delta {
    pub seq: u64,
    pub ops: Vec<Op>,
}

/// The ops that turn `old` into `new`: removes, then a [`Op::Put`] for each
/// entry that is new, changed or out of place. The entries that keep their
/// relative order (a longest increasing run of their old places) are left
/// alone, so one moved row is one op, however far it moves.
pub fn delta_ops(old: &[DisplayEntry], new: &[DisplayEntry]) -> Vec<Op> {
    let old_at: HashMap<String, usize> =
        old.iter().enumerate().map(|(i, entry)| (entry.id(), i)).collect();
    let new_ids: Vec<String> = new.iter().map(DisplayEntry::id).collect();
    let new_set: HashSet<&str> = new_ids.iter().map(String::as_str).collect();
    let mut ops: Vec<Op> = old
        .iter()
        .map(DisplayEntry::id)
        .filter(|id| !new_set.contains(id.as_str()))
        .map(|id| Op::Remove { id })
        .collect();
    // Unchanged entries present in both, by their place in `new`.
    let kept: Vec<(usize, usize)> = new
        .iter()
        .enumerate()
        .filter_map(|(i, entry)| {
            let at = *old_at.get(&new_ids[i])?;
            (old[at] == *entry).then_some((i, at))
        })
        .collect();
    let stable: HashSet<usize> = longest_increasing(&kept).into_iter().collect();
    for (i, entry) in new.iter().enumerate() {
        if stable.contains(&i) {
            continue;
        }
        let after = i.checked_sub(1).map(|p| new_ids[p].clone());
        ops.push(Op::Put { entry: entry.clone(), after });
    }
    ops
}

/// The `new` indexes of a longest run of `pairs` (new index, old index)
/// whose old indexes increase.
fn longest_increasing(pairs: &[(usize, usize)]) -> Vec<usize> {
    // Patience sort: tails[k] = the pair index ending the best run of length k+1.
    let mut tails: Vec<usize> = Vec::new();
    let mut previous: Vec<Option<usize>> = vec![None; pairs.len()];
    for (p, &(_, old)) in pairs.iter().enumerate() {
        let k = tails.partition_point(|&t| pairs[t].1 < old);
        previous[p] = k.checked_sub(1).map(|k| tails[k]);
        if k == tails.len() {
            tails.push(p);
        } else {
            tails[k] = p;
        }
    }
    let mut out = Vec::with_capacity(tails.len());
    let mut at = tails.last().copied();
    while let Some(p) = at {
        out.push(pairs[p].0);
        at = previous[p];
    }
    out.reverse();
    out
}

/// Applies `ops` to an order of ids, exactly as the Mac placed them. An entry
/// put after an id this order lacks goes nowhere (it is past what the order
/// holds). Returns the ids put.
pub fn apply_order(order: &mut Vec<String>, ops: &[Op]) -> Vec<String> {
    let mut put = Vec::new();
    for op in ops {
        match op {
            Op::Remove { id } => order.retain(|x| x != id),
            Op::Row { .. } => {}
            Op::Put { entry, after } => {
                let id = entry.id();
                order.retain(|x| *x != id);
                let at = match after {
                    None => Some(0),
                    Some(anchor) => order.iter().position(|x| x == anchor).map(|i| i + 1),
                };
                if let Some(at) = at {
                    order.insert(at, id.clone());
                }
                put.push(id);
            }
        }
    }
    put
}

/// The Mac's side: snapshot S and the sequence it last sent changes for.
#[derive(Debug, Clone)]
pub struct Snapshot {
    pub id: String,
    pub seq: u64,
    entries: Vec<DisplayEntry>,
    rows: HashMap<String, Row>,
}

/// A page of S: entries `from..` and the rows of its workspaces.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Page {
    pub snapshot: String,
    pub from: usize,
    pub entries: Vec<DisplayEntry>,
    pub rows: HashMap<String, Row>,
}

/// The open reply: S's ids in order, and its first page.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Opened {
    pub snapshot: String,
    pub seq: u64,
    pub ids: Vec<String>,
    pub first: Page,
}

impl Snapshot {
    pub fn new(
        id: impl Into<String>,
        seq: u64,
        entries: Vec<DisplayEntry>,
        rows: HashMap<String, Row>,
    ) -> Snapshot {
        Snapshot { id: id.into(), seq, entries, rows }
    }

    /// S's pages, each at most `budget` bytes of entries and rows (at least one entry).
    pub fn pages(&self, budget: usize) -> Vec<Page> {
        self.pages_from(budget, budget)
    }

    /// S's pages: the first at most `first` bytes (the screen the phone
    /// shows first), the rest at most `budget` bytes each.
    pub fn pages_from(&self, first: usize, budget: usize) -> Vec<Page> {
        let mut pages = Vec::new();
        let mut from = 0;
        while from < self.entries.len() {
            let budget = if pages.is_empty() { first } else { budget };
            let mut page =
                Page { snapshot: self.id.clone(), from, entries: Vec::new(), rows: HashMap::new() };
            let mut bytes = 0;
            while let Some(entry) = self.entries.get(from + page.entries.len()) {
                let id = entry.id();
                let row = self.rows.get(&id);
                let cost = serde_json::to_vec(entry).map_or(0, |b| b.len())
                    + row.and_then(|r| serde_json::to_vec(r).ok()).map_or(0, |b| b.len());
                if !page.entries.is_empty() && bytes + cost > budget {
                    break;
                }
                bytes += cost;
                page.entries.push(entry.clone());
                if let Some(row) = row {
                    page.rows.insert(id, row.clone());
                }
            }
            from += page.entries.len();
            pages.push(page);
        }
        pages
    }

    /// The open reply, its first page at most `budget` bytes.
    pub fn opened(&self, budget: usize) -> Opened {
        let first = self.pages(budget).into_iter().next();
        self.opened_with(first)
    }

    /// The open reply with `first`, S's first page as [`Self::pages_from`] cut it.
    pub fn opened_with(&self, first: Option<Page>) -> Opened {
        let first = first.unwrap_or(Page {
            snapshot: self.id.clone(),
            from: 0,
            entries: Vec::new(),
            rows: HashMap::new(),
        });
        Opened {
            snapshot: self.id.clone(),
            seq: self.seq,
            ids: self.entries.iter().map(DisplayEntry::id).collect(),
            first,
        }
    }

    /// The entries the Mac last sent (S's, then each delta's).
    pub fn entries(&self) -> &[DisplayEntry] {
        &self.entries
    }

    /// The rows the Mac last sent.
    pub fn rows(&self) -> &HashMap<String, Row> {
        &self.rows
    }

    /// The delta from the last sent state to `entries` and `rows` now, as `seq`.
    pub fn advance(
        &mut self,
        seq: u64,
        entries: Vec<DisplayEntry>,
        rows: HashMap<String, Row>,
    ) -> Delta {
        let mut ops = delta_ops(&self.entries, &entries);
        let put: HashSet<String> = ops
            .iter()
            .filter_map(|op| match op {
                Op::Put { entry, .. } => Some(entry.id()),
                _ => None,
            })
            .collect();
        for (id, row) in &rows {
            if self.rows.get(id) != Some(row) || put.contains(id) {
                ops.push(Op::Row { id: id.clone(), row: row.clone() });
            }
        }
        self.entries = entries;
        self.rows = rows;
        Delta { seq, ops }
    }
}

/// What one delta did to the drawn rows, for the list to animate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Shown {
    /// A new entry, drawn at its place.
    Inserted(String),
    /// An entry gone from the Mac's list.
    Removed(String),
    /// An entry from a page not here yet, now drawn at its place: the delta
    /// carried its entry and row, so it draws now.
    MovedIn(String),
    /// A drawn entry moved into a page not here yet: it slides out, and
    /// comes back at its place when that page lands.
    MovedOut(String),
    /// A drawn entry moved within what is drawn.
    Moved(String),
    /// An entry already here, drawn now because the gap above it left (like
    /// a page landing: it appears below what was drawn, nothing above moves).
    Revealed(String),
}

/// Why the phone must open again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Resync {
    /// A page or delta of another snapshot.
    OtherSnapshot,
    /// A delta skipped a seq: one went missing.
    Gap { expected: u64, got: u64 },
}

/// The phone's side: S, the pages it has, every delta since S.
#[derive(Debug, Clone)]
pub struct PagedList {
    snapshot: String,
    base: u64,
    ids: Vec<String>,
    /// Entries by id, with the seq they are current as of.
    entries: HashMap<String, (u64, DisplayEntry)>,
    rows: HashMap<String, (u64, Row)>,
    deltas: Vec<Delta>,
    /// The order now: `ids` with every delta applied.
    order: Vec<String>,
}

impl PagedList {
    pub fn open(opened: Opened) -> PagedList {
        let mut list = PagedList {
            snapshot: opened.snapshot.clone(),
            base: opened.seq,
            ids: opened.ids.clone(),
            entries: HashMap::new(),
            rows: HashMap::new(),
            deltas: Vec::new(),
            order: opened.ids,
        };
        // `open` takes the snapshot's own first page: never another snapshot's.
        let _ = list.add_page(opened.first);
        list
    }

    pub fn snapshot(&self) -> &str {
        &self.snapshot
    }

    /// The last seq applied: the resume point.
    pub fn seq(&self) -> u64 {
        self.deltas.last().map_or(self.base, |d| d.seq)
    }

    pub fn add_page(&mut self, page: Page) -> Result<(), Resync> {
        if page.snapshot != self.snapshot {
            return Err(Resync::OtherSnapshot);
        }
        for entry in page.entries {
            // A page is S's: a delta's newer value of the entry wins.
            self.entries.entry(entry.id()).or_insert((self.base, entry));
        }
        for (id, row) in page.rows {
            self.rows.entry(id).or_insert((self.base, row));
        }
        Ok(())
    }

    /// Applies the Mac's next delta, exactly as given, and says what it did
    /// to the drawn rows so the list animates each one (a row that leaves for
    /// a page not here yet moves out, it does not vanish). A delta wholly in
    /// pages not here yet changes nothing drawn: it waits for its page.
    pub fn add_delta(&mut self, delta: Delta) -> Result<Vec<Shown>, Resync> {
        let expected = self.seq() + 1;
        if delta.seq != expected {
            return Err(Resync::Gap { expected, got: delta.seq });
        }
        let before: Vec<String> = self.visible().into_iter().map(DisplayEntry::id).collect();
        let held_before: HashSet<String> = self.order.iter().cloned().collect();
        for op in &delta.ops {
            match op {
                Op::Put { entry, .. } => {
                    self.entries.insert(entry.id(), (delta.seq, entry.clone()));
                }
                Op::Row { id, row } => {
                    self.rows.insert(id.clone(), (delta.seq, row.clone()));
                }
                Op::Remove { id } => {
                    self.entries.insert(id.clone(), (delta.seq, removed()));
                    self.rows.remove(id);
                }
            }
        }
        let put: HashSet<String> = apply_order(&mut self.order, &delta.ops).into_iter().collect();
        self.deltas.push(delta);
        let after: Vec<String> = self.visible().into_iter().map(DisplayEntry::id).collect();
        let now: HashSet<&String> = after.iter().collect();
        let was: HashSet<&String> = before.iter().collect();
        let held_now: HashSet<&String> = self.order.iter().collect();
        let mut shown = Vec::new();
        for id in &before {
            if !now.contains(id) {
                shown.push(if held_now.contains(id) {
                    Shown::MovedOut(id.clone())
                } else {
                    Shown::Removed(id.clone())
                });
            }
        }
        for id in &after {
            if !was.contains(id) {
                shown.push(if !held_before.contains(id) {
                    Shown::Inserted(id.clone())
                } else if put.contains(id) {
                    Shown::MovedIn(id.clone())
                } else {
                    Shown::Revealed(id.clone())
                });
            } else if put.contains(id) {
                shown.push(Shown::Moved(id.clone()));
            }
        }
        Ok(shown)
    }

    fn entry(&self, id: &str) -> Option<&DisplayEntry> {
        self.entries.get(id).map(|(_, entry)| entry).filter(|entry| **entry != removed())
    }

    /// The order as of the last delta, every id (loaded or not).
    pub fn order(&self) -> &[String] {
        &self.order
    }

    /// What the list draws: the longest prefix of the order whose entries are
    /// here. Exact: it is the Mac's list's prefix as of [`Self::seq`].
    pub fn visible(&self) -> Vec<&DisplayEntry> {
        self.order.iter().map_while(|id| self.entry(id)).collect()
    }

    /// Every entry of the order is here.
    pub fn is_whole(&self) -> bool {
        self.order.iter().all(|id| self.entry(id).is_some())
    }

    pub fn row(&self, id: &str) -> Option<&Row> {
        self.rows.get(id).map(|(_, row)| row)
    }

    /// The index of the first entry not here yet: the page to ask for next.
    pub fn first_missing(&self) -> Option<usize> {
        let missing = self.order.iter().position(|id| self.entry(id).is_none())?;
        // Its place in S's ids, which is how pages are cut.
        let id = &self.order[missing];
        self.ids.iter().position(|x| x == id)
    }
}

/// A removed entry's tombstone: never drawn, and stops a page's older copy.
fn removed() -> DisplayEntry {
    DisplayEntry::Workspace { mac: String::new(), workspace: String::new(), depth: 0, hidden: true }
}
