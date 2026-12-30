//! The structure lane: one plan to the next as the batch a `UICollectionView`
//! applies in `performBatchUpdates`, worked out off the main thread.
//!
//! UIKit's rules, which [`structure`] keeps and [`replay`] checks:
//! - section and item deletes and the sources of moves name old index paths;
//!   inserts and the destinations of moves name new ones;
//! - an item of a deleted section goes with it and an item of an inserted
//!   section comes with it (no item op names them), so an item that leaves a
//!   deleted section, or arrives in an inserted one, is a delete plus an
//!   insert, never a move;
//! - every other item is stable: it keeps its section (by key) and its order
//!   relative to the other stable items of that section.
//!
//! The moves are the fewest that reach the new order: per section, the items
//! outside the longest run that is already in order (longest increasing
//! subsequence), so a row that moved is the only row that slides. Sections
//! move the same way. Cost: O(n log n) in the rows, off the main thread; the
//! main thread gets only the ops.

use std::collections::HashMap;

use crate::plan::{FxHashMap, Plan, PlanSection, RowKey, SectionKey};

/// A row's place: section index, item index.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct IndexPath {
    pub section: u32,
    pub item: u32,
}

impl IndexPath {
    pub fn new(section: usize, item: usize) -> Self {
        IndexPath { section: to_u32(section), item: to_u32(item) }
    }
}

#[inline]
fn to_u32(value: usize) -> u32 {
    u32::try_from(value).unwrap_or(u32::MAX)
}

/// One animated batch: what `performBatchUpdates` applies. Empty when the
/// plans have the same sections and rows in the same order.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StructureChange {
    /// Old section indexes, ascending.
    pub deleted_sections: Vec<u32>,
    /// New section indexes, ascending.
    pub inserted_sections: Vec<u32>,
    /// (old, new) section indexes.
    pub moved_sections: Vec<(u32, u32)>,
    /// Old index paths, ascending.
    pub deleted_items: Vec<IndexPath>,
    /// New index paths, ascending.
    pub inserted_items: Vec<IndexPath>,
    /// (old, new) index paths.
    pub moved_items: Vec<(IndexPath, IndexPath)>,
}

impl StructureChange {
    pub fn is_empty(&self) -> bool {
        self.deleted_sections.is_empty()
            && self.inserted_sections.is_empty()
            && self.moved_sections.is_empty()
            && self.deleted_items.is_empty()
            && self.inserted_items.is_empty()
            && self.moved_items.is_empty()
    }

    /// How many rows and sections the batch touches.
    pub fn len(&self) -> usize {
        self.deleted_sections.len()
            + self.inserted_sections.len()
            + self.moved_sections.len()
            + self.deleted_items.len()
            + self.inserted_items.len()
            + self.moved_items.len()
    }
}

const NO_PREV: u32 = u32::MAX;

/// The indexes of `seq` in the longest strictly increasing subsequence
/// (patience sorting: O(n) when already or nearly sorted, O(n log n) worst case).
pub(crate) fn longest_increasing(seq: &[u32]) -> Vec<usize> {
    let n = seq.len();
    if n == 0 {
        return Vec::new();
    }
    if n == 1 {
        return vec![0];
    }
    // Fast O(n) scan when already strictly increasing (the dominant steady-state case).
    let mut prev_val = match seq.first() {
        Some(&v) => v,
        None => return Vec::new(),
    };
    let mut strictly_inc = true;
    for &v in seq.get(1..).unwrap_or_default() {
        if v <= prev_val {
            strictly_inc = false;
            break;
        }
        prev_val = v;
    }
    if strictly_inc {
        return (0..n).collect();
    }

    // Store tail values contiguously so binary search never chases indices into `seq`.
    let mut tail_vals: Vec<u32> = Vec::with_capacity(n.min(64));
    let mut tail_idxs: Vec<u32> = Vec::with_capacity(n.min(64));
    let mut previous: Vec<u32> = vec![NO_PREV; n];
    for (i, &value) in seq.iter().enumerate() {
        let i_u32 = to_u32(i);
        let at = if tail_vals.last().is_none_or(|&last| last < value) {
            tail_vals.len()
        } else {
            tail_vals.partition_point(|&tail| tail < value)
        };
        if at > 0
            && let Some(&prev) = tail_idxs.get(at - 1)
            && let Some(slot) = previous.get_mut(i)
        {
            *slot = prev;
        }
        if let (Some(v_slot), Some(i_slot)) = (tail_vals.get_mut(at), tail_idxs.get_mut(at)) {
            *v_slot = value;
            *i_slot = i_u32;
        } else {
            tail_vals.push(value);
            tail_idxs.push(i_u32);
        }
    }
    let mut out = Vec::with_capacity(tail_idxs.len());
    let mut at = tail_idxs.last().copied().unwrap_or(NO_PREV);
    while at != NO_PREV {
        let idx = at as usize;
        out.push(idx);
        at = previous.get(idx).copied().unwrap_or(NO_PREV);
    }
    out.reverse();
    out
}

/// Computes moves for rows staying within one section without allocating a `HashSet`
/// or intermediate `order` vector when already strictly increasing.
fn push_staying_moves(
    rows: &[(IndexPath, IndexPath)],
    moved_items: &mut Vec<(IndexPath, IndexPath)>,
) {
    let n = rows.len();
    if n <= 1 {
        return;
    }
    // Fast O(n) check: if `to.item` is already strictly ascending, every row is stable.
    let mut prev_item = match rows.first() {
        Some(&(_, to)) => to.item,
        None => return,
    };
    let mut strictly_inc = true;
    for &(_, to) in rows.get(1..).unwrap_or_default() {
        if to.item <= prev_item {
            strictly_inc = false;
            break;
        }
        prev_item = to.item;
    }
    if strictly_inc {
        return;
    }

    let mut tail_vals: Vec<u32> = Vec::with_capacity(n.min(64));
    let mut tail_idxs: Vec<u32> = Vec::with_capacity(n.min(64));
    let mut previous: Vec<u32> = vec![NO_PREV; n];
    for (i, &(_, to)) in rows.iter().enumerate() {
        let value = to.item;
        let i_u32 = to_u32(i);
        let at = if tail_vals.last().is_none_or(|&last| last < value) {
            tail_vals.len()
        } else {
            tail_vals.partition_point(|&tail| tail < value)
        };
        if at > 0
            && let Some(&prev) = tail_idxs.get(at - 1)
            && let Some(slot) = previous.get_mut(i)
        {
            *slot = prev;
        }
        if let (Some(v_slot), Some(i_slot)) = (tail_vals.get_mut(at), tail_idxs.get_mut(at)) {
            *v_slot = value;
            *i_slot = i_u32;
        } else {
            tail_vals.push(value);
            tail_idxs.push(i_u32);
        }
    }
    let mut stable = Vec::with_capacity(tail_idxs.len());
    let mut at = tail_idxs.last().copied().unwrap_or(NO_PREV);
    while at != NO_PREV {
        let idx = at as usize;
        stable.push(idx);
        at = previous.get(idx).copied().unwrap_or(NO_PREV);
    }
    stable.reverse();

    // `stable` is strictly ascending; walk it with a cursor instead of a `HashSet`.
    let mut cursor = 0usize;
    for (i, &(from, to)) in rows.iter().enumerate() {
        if stable.get(cursor) == Some(&i) {
            cursor += 1;
        } else {
            moved_items.push((from, to));
        }
    }
}

/// True when `sections` has no duplicate `SectionKey` (tiny stack check for <= 8 sections).
fn sections_unique(sections: &[PlanSection]) -> bool {
    if sections.len() <= 8 {
        for (i, a) in sections.iter().enumerate() {
            for b in sections.get(i + 1..).unwrap_or_default() {
                if a.key == b.key {
                    return false;
                }
            }
        }
        true
    } else {
        let mut seen = FxHashMap::with_capacity_and_hasher(sections.len(), Default::default());
        sections.iter().all(|s| seen.insert(s.key, ()).is_none())
    }
}

/// Fast zero-allocation check for identical section keys and row keys in order.
fn plans_same_keys(old: &Plan, new: &Plan) -> bool {
    if old.sections.len() != new.sections.len() || !sections_unique(&old.sections) {
        return false;
    }
    for (os, ns) in old.sections.iter().zip(&new.sections) {
        if os.key != ns.key || os.rows.len() != ns.rows.len() {
            return false;
        }
        for (or, nr) in os.rows.iter().zip(&ns.rows) {
            if or.key != nr.key {
                return false;
            }
        }
    }
    true
}

/// 8-byte packed slot in the dense or sparse row table:
/// - low 30 bits of `sec_and_flags`: `new_section` (`ABSENT_SECTION` = `0x3fff_ffff` when absent).
/// - bit 30: `SEEN_OLD` (already visited in `old`).
/// - bit 31: `SEEN_NEW` (already visited in `new` insert pass).
#[derive(Clone, Copy)]
struct RowSlot {
    sec_and_flags: u32,
    new_item: u32,
}

const SECTION_MASK: u32 = 0x3fff_ffff;
const ABSENT_SECTION: u32 = SECTION_MASK;
const SEEN_OLD: u32 = 1 << 30;
const SEEN_NEW: u32 = 1 << 31;

impl Default for RowSlot {
    #[inline]
    fn default() -> Self {
        Self { sec_and_flags: ABSENT_SECTION, new_item: 0 }
    }
}

impl RowSlot {
    #[inline]
    fn section(self) -> u32 {
        self.sec_and_flags & SECTION_MASK
    }

    #[inline]
    fn set_new_if_absent(&mut self, section: u32, item: u32) {
        if self.section() == ABSENT_SECTION {
            self.sec_and_flags = (self.sec_and_flags & !SECTION_MASK) | (section & SECTION_MASK);
            self.new_item = item;
        }
    }
}

fn find_section_last(sections: &[PlanSection], key: SectionKey) -> Option<usize> {
    sections.iter().rposition(|s| s.key == key)
}

/// The batch from `old` to `new`.
pub fn structure(old: &Plan, new: &Plan) -> StructureChange {
    let mut change = StructureChange::default();
    if plans_same_keys(old, new) {
        return change;
    }

    // Section index maps: linear rposition for the typical 1-3 sections (zero HashMap allocs),
    // FxHashMap fallback for large section counts.
    let (old_to_new, new_existed): (Vec<Option<usize>>, Vec<bool>) =
        if old.sections.len() <= 16 && new.sections.len() <= 16 {
            let old_to_new =
                old.sections.iter().map(|s| find_section_last(&new.sections, s.key)).collect();
            let new_existed = new
                .sections
                .iter()
                .map(|s| find_section_last(&old.sections, s.key).is_some())
                .collect();
            (old_to_new, new_existed)
        } else {
            let mut old_map: FxHashMap<SectionKey, usize> =
                FxHashMap::with_capacity_and_hasher(old.sections.len(), Default::default());
            for (i, s) in old.sections.iter().enumerate() {
                old_map.insert(s.key, i);
            }
            let mut new_map: FxHashMap<SectionKey, usize> =
                FxHashMap::with_capacity_and_hasher(new.sections.len(), Default::default());
            for (i, s) in new.sections.iter().enumerate() {
                new_map.insert(s.key, i);
            }
            let old_to_new = old.sections.iter().map(|s| new_map.get(&s.key).copied()).collect();
            let new_existed = new.sections.iter().map(|s| old_map.contains_key(&s.key)).collect();
            (old_to_new, new_existed)
        };

    // Sections: deleted, inserted, and the common ones out of order moved.
    let mut common: Vec<(usize, usize)> = Vec::with_capacity(old.sections.len());
    for (old_index, &mapped) in old_to_new.iter().enumerate() {
        match mapped {
            Some(new_index) => common.push((old_index, new_index)),
            None => change.deleted_sections.push(to_u32(old_index)),
        }
    }
    for (new_index, &existed) in new_existed.iter().enumerate() {
        if !existed {
            change.inserted_sections.push(to_u32(new_index));
        }
    }
    if common.len() > 1 {
        let order: Vec<u32> = common.iter().map(|&(_, n)| to_u32(n)).collect();
        let stable = longest_increasing(&order);
        let mut cursor = 0usize;
        for (i, &(o, n)) in common.iter().enumerate() {
            if stable.get(cursor) == Some(&i) {
                cursor += 1;
            } else {
                change.moved_sections.push((to_u32(o), to_u32(n)));
            }
        }
    }

    // Measure row counts and max RowKey to choose dense array table vs FxHashMap.
    let mut old_total = 0usize;
    let mut new_total = 0usize;
    let mut max_key = 0u64;
    for s in &old.sections {
        old_total += s.rows.len();
        for r in &s.rows {
            if r.key.0 > max_key {
                max_key = r.key.0;
            }
        }
    }
    for s in &new.sections {
        new_total += s.rows.len();
        for r in &s.rows {
            if r.key.0 > max_key {
                max_key = r.key.0;
            }
        }
    }
    if old_total == 0 && new_total == 0 {
        return change;
    }

    let dense_cap = (old_total.saturating_add(new_total).saturating_mul(4)).clamp(256, 65_536);
    let mut staying: Vec<Vec<(IndexPath, IndexPath)>> = new
        .sections
        .iter()
        .enumerate()
        .map(|(s, sec)| {
            if new_existed.get(s).copied().unwrap_or(false) {
                Vec::with_capacity(sec.rows.len())
            } else {
                Vec::new()
            }
        })
        .collect();

    if max_key < dense_cap as u64 {
        let mut table = vec![RowSlot::default(); (max_key as usize) + 1];
        for (s, section) in new.sections.iter().enumerate() {
            let s_u32 = to_u32(s);
            for (i, row) in section.rows.iter().enumerate() {
                if let Some(slot) = table.get_mut(row.key.0 as usize) {
                    slot.set_new_if_absent(s_u32, to_u32(i));
                }
            }
        }
        for (s, section) in old.sections.iter().enumerate() {
            let survives = old_to_new.get(s).copied().flatten().is_some();
            let s_u32 = to_u32(s);
            for (i, row) in section.rows.iter().enumerate() {
                let Some(slot) = table.get_mut(row.key.0 as usize) else { continue };
                if (slot.sec_and_flags & SEEN_OLD) != 0 {
                    continue;
                }
                slot.sec_and_flags |= SEEN_OLD;
                let from = IndexPath { section: s_u32, item: to_u32(i) };
                let to_section = slot.section();
                if to_section == ABSENT_SECTION {
                    if survives {
                        change.deleted_items.push(from);
                    }
                    continue;
                }
                let to = IndexPath { section: to_section, item: slot.new_item };
                let to_sec = to.section as usize;
                let to_existed = new_existed.get(to_sec).copied().unwrap_or(false);
                match (survives, to_existed) {
                    (true, true) => {
                        if new.sections.get(to_sec).is_some_and(|n| n.key == section.key) {
                            if let Some(bucket) = staying.get_mut(to_sec) {
                                bucket.push((from, to));
                            }
                        } else {
                            change.moved_items.push((from, to));
                        }
                    }
                    (true, false) => change.deleted_items.push(from),
                    (false, true) => change.inserted_items.push(to),
                    (false, false) => {}
                }
            }
        }
        for (s, section) in new.sections.iter().enumerate() {
            if !new_existed.get(s).copied().unwrap_or(false) {
                continue;
            }
            let s_u32 = to_u32(s);
            for (i, row) in section.rows.iter().enumerate() {
                let Some(slot) = table.get_mut(row.key.0 as usize) else { continue };
                if (slot.sec_and_flags & SEEN_NEW) != 0 {
                    continue;
                }
                slot.sec_and_flags |= SEEN_NEW;
                if (slot.sec_and_flags & SEEN_OLD) == 0 {
                    change.inserted_items.push(IndexPath { section: s_u32, item: to_u32(i) });
                }
            }
        }
    } else {
        let mut table: FxHashMap<RowKey, RowSlot> =
            FxHashMap::with_capacity_and_hasher(old_total.max(new_total), Default::default());
        for (s, section) in new.sections.iter().enumerate() {
            let s_u32 = to_u32(s);
            for (i, row) in section.rows.iter().enumerate() {
                table.entry(row.key).or_insert(RowSlot {
                    sec_and_flags: s_u32 & SECTION_MASK,
                    new_item: to_u32(i),
                });
            }
        }
        for (s, section) in old.sections.iter().enumerate() {
            let survives = old_to_new.get(s).copied().flatten().is_some();
            let s_u32 = to_u32(s);
            for (i, row) in section.rows.iter().enumerate() {
                let slot = table.entry(row.key).or_default();
                if (slot.sec_and_flags & SEEN_OLD) != 0 {
                    continue;
                }
                slot.sec_and_flags |= SEEN_OLD;
                let from = IndexPath { section: s_u32, item: to_u32(i) };
                let to_section = slot.section();
                if to_section == ABSENT_SECTION {
                    if survives {
                        change.deleted_items.push(from);
                    }
                    continue;
                }
                let to = IndexPath { section: to_section, item: slot.new_item };
                let to_sec = to.section as usize;
                let to_existed = new_existed.get(to_sec).copied().unwrap_or(false);
                match (survives, to_existed) {
                    (true, true) => {
                        if new.sections.get(to_sec).is_some_and(|n| n.key == section.key) {
                            if let Some(bucket) = staying.get_mut(to_sec) {
                                bucket.push((from, to));
                            }
                        } else {
                            change.moved_items.push((from, to));
                        }
                    }
                    (true, false) => change.deleted_items.push(from),
                    (false, true) => change.inserted_items.push(to),
                    (false, false) => {}
                }
            }
        }
        for (s, section) in new.sections.iter().enumerate() {
            if !new_existed.get(s).copied().unwrap_or(false) {
                continue;
            }
            let s_u32 = to_u32(s);
            for (i, row) in section.rows.iter().enumerate() {
                let Some(slot) = table.get_mut(&row.key) else { continue };
                if (slot.sec_and_flags & SEEN_NEW) != 0 {
                    continue;
                }
                slot.sec_and_flags |= SEEN_NEW;
                if (slot.sec_and_flags & SEEN_OLD) == 0 {
                    change.inserted_items.push(IndexPath { section: s_u32, item: to_u32(i) });
                }
            }
        }
    }

    for rows in &staying {
        push_staying_moves(rows, &mut change.moved_items);
    }
    if !change.deleted_items.is_sorted() {
        change.deleted_items.sort_unstable();
    }
    if !change.inserted_items.is_sorted() {
        change.inserted_items.sort_unstable();
    }
    if !change.moved_items.is_sorted() {
        change.moved_items.sort_unstable();
    }
    change.inserted_items.dedup();
    change
}

/// What UIKit would show after `change` on `old`, by its rules: the rows of
/// each new section, as keys, or why the batch is not one UIKit takes (an
/// index out of range, a row named twice, counts that do not add up, stable
/// rows out of order). The tests check every batch with it.
pub fn replay(
    old: &Plan,
    change: &StructureChange,
    new: &Plan,
) -> Result<Vec<Vec<RowKey>>, String> {
    let old_count = old.sections.len();
    let new_count = new.sections.len();
    let mut old_section_used = vec![false; old_count];
    let mut new_section_used = vec![false; new_count];
    let mark = |used: &mut Vec<bool>, index: u32, what: &str| -> Result<(), String> {
        let slot =
            used.get_mut(index as usize).ok_or(format!("{what} section {index} out of range"))?;
        if *slot {
            return Err(format!("{what} section {index} named twice"));
        }
        *slot = true;
        Ok(())
    };
    for &s in &change.deleted_sections {
        mark(&mut old_section_used, s, "deleted")?;
    }
    for &(o, n) in &change.moved_sections {
        mark(&mut old_section_used, o, "moved from")?;
        mark(&mut new_section_used, n, "moved to")?;
    }
    for &s in &change.inserted_sections {
        mark(&mut new_section_used, s, "inserted")?;
    }
    // Stable sections: old ones not deleted or moved, in order, fill the new slots not inserted or moved to.
    let stable_old: Vec<usize> =
        (0..old_count).filter(|&s| old_section_used.get(s) == Some(&false)).collect();
    let free_new: Vec<usize> =
        (0..new_count).filter(|&s| new_section_used.get(s) == Some(&false)).collect();
    if stable_old.len() != free_new.len() {
        return Err(format!(
            "section counts: {} stable old, {} free new",
            stable_old.len(),
            free_new.len()
        ));
    }
    // new section index -> old section index (None: inserted).
    let mut origin: Vec<Option<usize>> = vec![None; new_count];
    let moved = change.moved_sections.iter().map(|&(o, n)| (o as usize, n as usize));
    for (o, n) in stable_old.iter().copied().zip(free_new.iter().copied()).chain(moved) {
        if let Some(slot) = origin.get_mut(n) {
            *slot = Some(o);
        }
    }
    let deleted_section = |s: u32| change.deleted_sections.contains(&s);

    // Items.
    let mut old_used: HashMap<IndexPath, ()> = HashMap::new();
    let mut new_used: HashMap<IndexPath, ()> = HashMap::new();
    let old_at = |p: IndexPath| -> Result<RowKey, String> {
        old.sections
            .get(p.section as usize)
            .and_then(|s| s.rows.get(p.item as usize))
            .map(|r| r.key)
            .ok_or_else(|| format!("old path {p:?} out of range"))
    };
    let new_at = |p: IndexPath| -> Result<RowKey, String> {
        new.sections
            .get(p.section as usize)
            .and_then(|s| s.rows.get(p.item as usize))
            .map(|r| r.key)
            .ok_or_else(|| format!("new path {p:?} out of range"))
    };
    for &p in &change.deleted_items {
        old_at(p)?;
        if deleted_section(p.section) {
            return Err(format!("deleted item {p:?} in deleted section"));
        }
        if old_used.insert(p, ()).is_some() {
            return Err(format!("old path {p:?} named twice"));
        }
    }
    for &p in &change.inserted_items {
        new_at(p)?;
        if origin.get(p.section as usize).copied().flatten().is_none() {
            return Err(format!("inserted item {p:?} in inserted section"));
        }
        if new_used.insert(p, ()).is_some() {
            return Err(format!("new path {p:?} named twice"));
        }
    }
    let mut placed: HashMap<IndexPath, RowKey> = HashMap::new();
    for &(from, to) in &change.moved_items {
        let key = old_at(from)?;
        new_at(to)?;
        if deleted_section(from.section) {
            return Err(format!("moved from {from:?} in deleted section"));
        }
        if origin.get(to.section as usize).copied().flatten().is_none() {
            return Err(format!("moved to {to:?} in inserted section"));
        }
        if old_used.insert(from, ()).is_some() {
            return Err(format!("old path {from:?} named twice"));
        }
        if new_used.insert(to, ()).is_some() {
            return Err(format!("new path {to:?} named twice"));
        }
        placed.insert(to, key);
    }

    // Build each new section: inserted sections take their rows directly; surviving ones merge
    // their stable old rows in order with the inserts and move destinations.
    let mut out = Vec::with_capacity(new_count);
    for (s, section) in new.sections.iter().enumerate() {
        let Some(old_s) = origin.get(s).copied().flatten() else {
            out.push(section.rows.iter().map(|r| r.key).collect());
            continue;
        };
        let old_rows = old.sections.get(old_s).map(|sec| sec.rows.as_slice()).unwrap_or_default();
        let mut stable = old_rows
            .iter()
            .enumerate()
            .filter(|&(i, _)| !old_used.contains_key(&IndexPath::new(old_s, i)))
            .map(|(_, row)| row.key);
        let mut rows = Vec::with_capacity(section.rows.len());
        for i in 0..section.rows.len() {
            let p = IndexPath::new(s, i);
            if let Some(&key) = placed.get(&p) {
                rows.push(key);
            } else if new_used.contains_key(&p) {
                rows.push(new_at(p)?);
            } else {
                let key = stable.next().ok_or_else(|| format!("section {s} short of rows"))?;
                rows.push(key);
            }
        }
        if stable.next().is_some() {
            return Err(format!("section {s} has leftover rows"));
        }
        out.push(rows);
    }
    Ok(out)
}

#[cfg(test)]
#[path = "diff_tests.rs"]
mod tests;
