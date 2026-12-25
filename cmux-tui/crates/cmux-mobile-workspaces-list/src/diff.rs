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

use std::collections::{HashMap, HashSet};

use crate::plan::{Plan, RowKey, SectionKey};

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

/// The indexes of `seq` in the longest strictly increasing subsequence
/// (patience sorting, O(n log n)).
pub(crate) fn longest_increasing(seq: &[u32]) -> Vec<usize> {
    if seq.is_empty() {
        return Vec::new();
    }
    if seq.windows(2).all(|w| w.first() < w.get(1)) {
        return (0..seq.len()).collect();
    }
    // tails[k] / tail_vals[k]: index & value of the smallest tail of length k+1.
    let mut tails: Vec<usize> = Vec::new();
    let mut tail_vals: Vec<u32> = Vec::new();
    let mut previous: Vec<usize> = vec![usize::MAX; seq.len()];
    for (i, &value) in seq.iter().enumerate() {
        let at = tail_vals.partition_point(|&tail| tail < value);
        if let Some(slot) = previous.get_mut(i)
            && let Some(before) = at.checked_sub(1)
            && let Some(&prev) = tails.get(before)
        {
            *slot = prev;
        }
        match (tails.get_mut(at), tail_vals.get_mut(at)) {
            (Some(tail), Some(val)) => {
                *tail = i;
                *val = value;
            }
            _ => {
                tails.push(i);
                tail_vals.push(value);
            }
        }
    }
    let mut out = Vec::with_capacity(tails.len());
    let mut at = tails.last().copied().unwrap_or(usize::MAX);
    while at != usize::MAX {
        out.push(at);
        at = previous.get(at).copied().unwrap_or(usize::MAX);
    }
    out.reverse();
    out
}

/// Emits moved items for a surviving section's staying rows, with a zero-alloc
/// O(N) fast-path when their target positions are already strictly increasing.
fn emit_staying_moves(
    rows: &[(IndexPath, IndexPath)],
    moved_items: &mut Vec<(IndexPath, IndexPath)>,
) {
    if rows.len() <= 1 {
        return;
    }
    let mut sorted = true;
    let mut prev = 0u32;
    for (i, &(_, to)) in rows.iter().enumerate() {
        if i > 0 && to.item <= prev {
            sorted = false;
            break;
        }
        prev = to.item;
    }
    if sorted {
        return;
    }
    let mut tails: Vec<usize> = Vec::new();
    let mut tail_vals: Vec<u32> = Vec::new();
    let mut previous: Vec<usize> = vec![usize::MAX; rows.len()];
    for (i, &(_, to)) in rows.iter().enumerate() {
        let value = to.item;
        let at = tail_vals.partition_point(|&tail| tail < value);
        if let Some(slot) = previous.get_mut(i)
            && let Some(before) = at.checked_sub(1)
            && let Some(&prev_idx) = tails.get(before)
        {
            *slot = prev_idx;
        }
        match (tails.get_mut(at), tail_vals.get_mut(at)) {
            (Some(tail), Some(val)) => {
                *tail = i;
                *val = value;
            }
            _ => {
                tails.push(i);
                tail_vals.push(value);
            }
        }
    }
    let mut stable = vec![false; rows.len()];
    let mut at = tails.last().copied().unwrap_or(usize::MAX);
    while at != usize::MAX {
        if let Some(flag) = stable.get_mut(at) {
            *flag = true;
        }
        at = previous.get(at).copied().unwrap_or(usize::MAX);
    }
    for (i, &(from, to)) in rows.iter().enumerate() {
        if stable.get(i) != Some(&true) {
            moved_items.push((from, to));
        }
    }
}

fn plans_same_structure(old: &Plan, new: &Plan) -> bool {
    old.sections.len() == new.sections.len()
        && old.sections.iter().zip(&new.sections).all(|(os, ns)| {
            os.key == ns.key
                && os.rows.len() == ns.rows.len()
                && os.rows.iter().zip(&ns.rows).all(|(or, nr)| or.key == nr.key)
        })
}

/// The batch from `old` to `new`.
pub fn structure(old: &Plan, new: &Plan) -> StructureChange {
    if plans_same_structure(old, new) {
        return StructureChange::default();
    }
    let mut change = StructureChange::default();
    let old_sec_len = old.sections.len();
    let new_sec_len = new.sections.len();

    // Map old sections to new indices (linear for typical <= 16 sections).
    let mut old_to_new: Vec<Option<usize>> = Vec::with_capacity(old_sec_len);
    let mut new_existed = vec![false; new_sec_len];
    if new_sec_len <= 16 {
        for section in &old.sections {
            let found = new.sections.iter().position(|ns| ns.key == section.key);
            if let Some(ni) = found
                && let Some(slot) = new_existed.get_mut(ni)
            {
                *slot = true;
            }
            old_to_new.push(found);
        }
    } else {
        let mut new_sections: HashMap<SectionKey, usize> = HashMap::with_capacity(new_sec_len);
        for (i, s) in new.sections.iter().enumerate() {
            new_sections.insert(s.key, i);
        }
        for section in &old.sections {
            let found = new_sections.get(&section.key).copied();
            if let Some(ni) = found
                && let Some(slot) = new_existed.get_mut(ni)
            {
                *slot = true;
            }
            old_to_new.push(found);
        }
    }

    // Sections: deleted, inserted, and the common ones out of order moved.
    let mut common: Vec<(usize, usize)> = Vec::with_capacity(old_sec_len.min(new_sec_len));
    let mut common_sorted = true;
    let mut prev_new = 0usize;
    for (old_index, &mapped) in old_to_new.iter().enumerate() {
        match mapped {
            Some(new_index) => {
                if !common.is_empty() && new_index <= prev_new {
                    common_sorted = false;
                }
                prev_new = new_index;
                common.push((old_index, new_index));
            }
            None => change.deleted_sections.push(to_u32(old_index)),
        }
    }
    for (new_index, &existed) in new_existed.iter().enumerate() {
        if !existed {
            change.inserted_sections.push(to_u32(new_index));
        }
    }
    if !common_sorted {
        let order: Vec<u32> = common.iter().map(|&(_, n)| to_u32(n)).collect();
        let mut stable_section = vec![false; common.len()];
        for idx in longest_increasing(&order) {
            if let Some(flag) = stable_section.get_mut(idx) {
                *flag = true;
            }
        }
        for (i, &(o, n)) in common.iter().enumerate() {
            if stable_section.get(i) != Some(&true) {
                change.moved_sections.push((to_u32(o), to_u32(n)));
            }
        }
    }

    // Rows: where each sits in the new plan, plus whether `old` matched it.
    let new_count = new.row_count();
    let mut new_rows: HashMap<RowKey, (IndexPath, bool)> = HashMap::with_capacity(new_count);
    for (s, section) in new.sections.iter().enumerate() {
        for (i, row) in section.rows.iter().enumerate() {
            new_rows.entry(row.key).or_insert((IndexPath::new(s, i), false));
        }
    }

    let mut deleted_seen: HashSet<RowKey> = HashSet::new();
    // Per surviving section (by its new index): rows staying in it, in old order.
    let mut staying: Vec<Vec<(IndexPath, IndexPath)>> = vec![Vec::new(); new_sec_len];
    for (s, section) in old.sections.iter().enumerate() {
        let survives = old_to_new.get(s).copied().flatten().is_some();
        for (i, row) in section.rows.iter().enumerate() {
            let from = IndexPath::new(s, i);
            let Some((to, matched)) = new_rows.get_mut(&row.key) else {
                if deleted_seen.insert(row.key) && survives {
                    change.deleted_items.push(from);
                }
                continue;
            };
            if *matched {
                continue;
            }
            *matched = true;
            let to = *to;
            let to_sec = to.section as usize;
            let to_existed = new_existed.get(to_sec).copied().unwrap_or(false);
            match (survives, to_existed) {
                (true, true) => {
                    if new.sections.get(to_sec).is_some_and(|n| n.key == section.key) {
                        if let Some(slot) = staying.get_mut(to_sec) {
                            slot.push((from, to));
                        }
                    } else {
                        change.moved_items.push((from, to));
                    }
                }
                // Leaves for an inserted section: out of its old one, into the new one with it.
                (true, false) => change.deleted_items.push(from),
                // Its section went: it comes back in a surviving section.
                (false, true) => change.inserted_items.push(to),
                (false, false) => {}
            }
        }
    }
    for rows in &staying {
        emit_staying_moves(rows, &mut change.moved_items);
    }
    // New rows: inserted, unless their section is (it brings them).
    if change.inserted_sections.is_empty() {
        for &(at, matched) in new_rows.values() {
            if !matched {
                change.inserted_items.push(at);
            }
        }
    } else {
        let mut seen_new: HashSet<RowKey> = HashSet::with_capacity(new_count);
        for (s, section) in new.sections.iter().enumerate() {
            if !new_existed.get(s).copied().unwrap_or(false) {
                continue;
            }
            for (i, row) in section.rows.iter().enumerate() {
                if !seen_new.insert(row.key) {
                    continue;
                }
                if new_rows.get(&row.key).is_none_or(|&(_, matched)| !matched) {
                    change.inserted_items.push(IndexPath::new(s, i));
                }
            }
        }
    }
    if change.deleted_items.len() > 1 {
        change.deleted_items.sort_unstable();
    }
    if change.inserted_items.len() > 1 {
        change.inserted_items.sort_unstable();
        change.inserted_items.dedup();
    }
    if change.moved_items.len() > 1 {
        change.moved_items.sort_unstable();
    }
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
    let mut deleted_sec_mask = vec![false; old_count];
    for &s in &change.deleted_sections {
        if let Some(slot) = deleted_sec_mask.get_mut(s as usize) {
            *slot = true;
        }
    }
    let deleted_section = |s: u32| deleted_sec_mask.get(s as usize).copied().unwrap_or(false);

    // Items: flat per-section masks instead of hashing every IndexPath.
    let mut old_used: Vec<Vec<bool>> =
        old.sections.iter().map(|s| vec![false; s.rows.len()]).collect();
    let mut placed: Vec<Vec<Option<RowKey>>> =
        new.sections.iter().map(|s| vec![None; s.rows.len()]).collect();
    let old_at = |p: IndexPath| -> Result<RowKey, String> {
        old.sections
            .get(p.section as usize)
            .and_then(|s| s.rows.get(p.item as usize))
            .map(|r| r.key)
            .ok_or_else(|| format!("old {p:?} out of range"))
    };
    let mark_old = |used: &mut [Vec<bool>], p: IndexPath| -> bool {
        let Some(slot) = used.get_mut(p.section as usize).and_then(|v| v.get_mut(p.item as usize))
        else {
            return true;
        };
        let was = *slot;
        *slot = true;
        was
    };
    let new_len = |s: u32| new.sections.get(s as usize).map(|s| s.rows.len());
    for &p in &change.deleted_items {
        old_at(p)?;
        if deleted_section(p.section) {
            return Err(format!("deleted {p:?} in a deleted section"));
        }
        if mark_old(&mut old_used, p) {
            return Err(format!("old {p:?} named twice"));
        }
    }
    for &(from, to) in &change.moved_items {
        let key = old_at(from)?;
        if deleted_section(from.section) {
            return Err(format!("moved {from:?} out of a deleted section"));
        }
        if origin.get(to.section as usize).copied().flatten().is_none() {
            return Err(format!("moved to {to:?} in an inserted section"));
        }
        if new_len(to.section).is_none_or(|len| to.item as usize >= len) {
            return Err(format!("moved to {to:?} out of range"));
        }
        let placed_slot =
            placed.get_mut(to.section as usize).and_then(|v| v.get_mut(to.item as usize));
        if mark_old(&mut old_used, from) || placed_slot.as_ref().is_none_or(|slot| slot.is_some()) {
            return Err(format!("move {from:?} -> {to:?} names a row twice"));
        }
        if let Some(slot) = placed_slot {
            *slot = Some(key);
        }
    }
    for &p in &change.inserted_items {
        if origin.get(p.section as usize).copied().flatten().is_none() {
            return Err(format!("inserted {p:?} in an inserted section"));
        }
        if new_len(p.section).is_none_or(|len| p.item as usize >= len) {
            return Err(format!("inserted {p:?} out of range"));
        }
        let key = new
            .sections
            .get(p.section as usize)
            .and_then(|s| s.rows.get(p.item as usize))
            .map(|r| r.key)
            .ok_or_else(|| format!("inserted {p:?} out of range"))?;
        let placed_slot =
            placed.get_mut(p.section as usize).and_then(|v| v.get_mut(p.item as usize));
        if placed_slot.as_ref().is_none_or(|slot| slot.is_some()) {
            return Err(format!("new {p:?} named twice"));
        }
        if let Some(slot) = placed_slot {
            *slot = Some(key);
        }
    }
    let mut out = Vec::with_capacity(new_count);
    for (n, section) in new.sections.iter().enumerate() {
        let Some((o, old_section)) =
            origin.get(n).copied().flatten().and_then(|o| old.sections.get(o).map(|s| (o, s)))
        else {
            out.push(section.rows.iter().map(|r| r.key).collect());
            continue;
        };
        let used_slice = old_used.get(o).map(Vec::as_slice).unwrap_or_default();
        let mut stable = old_section
            .rows
            .iter()
            .enumerate()
            .filter(|&(i, _)| !used_slice.get(i).copied().unwrap_or(false))
            .map(|(_, r)| r.key);
        let placed_slice = placed.get(n).map(Vec::as_slice).unwrap_or_default();
        let mut rows = Vec::with_capacity(section.rows.len());
        for i in 0..section.rows.len() {
            match placed_slice.get(i).copied().flatten() {
                Some(key) => rows.push(key),
                None => {
                    rows.push(
                        stable.next().ok_or_else(|| format!("section {n}: too few stable rows"))?,
                    );
                }
            }
        }
        if stable.next().is_some() {
            return Err(format!("section {n}: stable rows left over"));
        }
        out.push(rows);
    }
    Ok(out)
}

#[cfg(test)]
#[path = "diff_tests.rs"]
pub(crate) mod tests;
