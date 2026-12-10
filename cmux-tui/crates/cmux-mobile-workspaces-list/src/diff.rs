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
    // tails[k]: index into seq of the smallest tail of an increasing run of length k+1.
    let mut tails: Vec<usize> = Vec::new();
    let mut previous: Vec<Option<usize>> = vec![None; seq.len()];
    for (i, &value) in seq.iter().enumerate() {
        let at = tails.partition_point(|&t| seq.get(t).is_some_and(|&tail| tail < value));
        if let Some(slot) = previous.get_mut(i) {
            *slot = at.checked_sub(1).and_then(|before| tails.get(before)).copied();
        }
        match tails.get_mut(at) {
            Some(tail) => *tail = i,
            None => tails.push(i),
        }
    }
    let mut out = Vec::with_capacity(tails.len());
    let mut at = tails.last().copied();
    while let Some(i) = at {
        out.push(i);
        at = previous.get(i).copied().flatten();
    }
    out.reverse();
    out
}

/// The batch from `old` to `new`.
pub fn structure(old: &Plan, new: &Plan) -> StructureChange {
    let mut change = StructureChange::default();
    let old_sections: HashMap<SectionKey, usize> =
        old.sections.iter().enumerate().map(|(i, s)| (s.key, i)).collect();
    let new_sections: HashMap<SectionKey, usize> =
        new.sections.iter().enumerate().map(|(i, s)| (s.key, i)).collect();

    // Sections: deleted, inserted, and the common ones out of order moved.
    let mut common: Vec<(usize, usize)> = Vec::new();
    for (old_index, section) in old.sections.iter().enumerate() {
        match new_sections.get(&section.key) {
            Some(&new_index) => common.push((old_index, new_index)),
            None => change.deleted_sections.push(to_u32(old_index)),
        }
    }
    for (new_index, section) in new.sections.iter().enumerate() {
        if !old_sections.contains_key(&section.key) {
            change.inserted_sections.push(to_u32(new_index));
        }
    }
    let order: Vec<u32> = common.iter().map(|&(_, n)| to_u32(n)).collect();
    let stable_section: HashSet<usize> = longest_increasing(&order).into_iter().collect();
    for (i, &(o, n)) in common.iter().enumerate() {
        if !stable_section.contains(&i) {
            change.moved_sections.push((to_u32(o), to_u32(n)));
        }
    }

    // Rows: where each sits in the new plan.
    let mut new_rows: HashMap<RowKey, IndexPath> = HashMap::with_capacity(new.row_count());
    for (s, section) in new.sections.iter().enumerate() {
        for (i, row) in section.rows.iter().enumerate() {
            new_rows.entry(row.key).or_insert(IndexPath::new(s, i));
        }
    }
    let section_existed = |new_index: usize| {
        new.sections.get(new_index).is_some_and(|section| old_sections.contains_key(&section.key))
    };

    let mut seen_old: HashMap<RowKey, ()> = HashMap::with_capacity(old.row_count());
    // Per surviving section (by its new index): the rows staying in it, in old order, with their new item index.
    let mut staying: HashMap<usize, Vec<(IndexPath, IndexPath)>> = HashMap::new();
    for (s, section) in old.sections.iter().enumerate() {
        let survives = new_sections.contains_key(&section.key);
        for (i, row) in section.rows.iter().enumerate() {
            if seen_old.insert(row.key, ()).is_some() {
                continue;
            }
            let from = IndexPath::new(s, i);
            let Some(&to) = new_rows.get(&row.key) else {
                if survives {
                    change.deleted_items.push(from);
                }
                continue;
            };
            let to_existed = section_existed(to.section as usize);
            match (survives, to_existed) {
                (true, true) => {
                    if new.sections.get(to.section as usize).is_some_and(|n| n.key == section.key) {
                        staying.entry(to.section as usize).or_default().push((from, to));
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
    let mut sections: Vec<usize> = staying.keys().copied().collect();
    sections.sort_unstable();
    for s in sections {
        let Some(rows) = staying.get(&s) else { continue };
        let order: Vec<u32> = rows.iter().map(|(_, to)| to.item).collect();
        let stable: HashSet<usize> = longest_increasing(&order).into_iter().collect();
        for (i, &(from, to)) in rows.iter().enumerate() {
            if !stable.contains(&i) {
                change.moved_items.push((from, to));
            }
        }
    }
    // New rows: inserted, unless their section is (it brings them).
    let mut seen_new: HashMap<RowKey, ()> = HashMap::with_capacity(new.row_count());
    for (s, section) in new.sections.iter().enumerate() {
        if !section_existed(s) {
            continue;
        }
        for (i, row) in section.rows.iter().enumerate() {
            if seen_new.insert(row.key, ()).is_some() {
                continue;
            }
            if !seen_old.contains_key(&row.key) {
                change.inserted_items.push(IndexPath::new(s, i));
            }
        }
    }
    change.deleted_items.sort_unstable();
    change.inserted_items.sort_unstable();
    change.moved_items.sort_unstable();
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
            .ok_or(format!("old {p:?} out of range"))
    };
    let new_len = |s: u32| new.sections.get(s as usize).map(|s| s.rows.len());
    for &p in &change.deleted_items {
        old_at(p)?;
        if deleted_section(p.section) {
            return Err(format!("deleted {p:?} in a deleted section"));
        }
        if old_used.insert(p, ()).is_some() {
            return Err(format!("old {p:?} named twice"));
        }
    }
    let mut placed: HashMap<IndexPath, RowKey> = HashMap::new();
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
        if old_used.insert(from, ()).is_some() || new_used.insert(to, ()).is_some() {
            return Err(format!("move {from:?} -> {to:?} names a row twice"));
        }
        placed.insert(to, key);
    }
    for &p in &change.inserted_items {
        if origin.get(p.section as usize).copied().flatten().is_none() {
            return Err(format!("inserted {p:?} in an inserted section"));
        }
        if new_len(p.section).is_none_or(|len| p.item as usize >= len) {
            return Err(format!("inserted {p:?} out of range"));
        }
        if new_used.insert(p, ()).is_some() {
            return Err(format!("new {p:?} named twice"));
        }
        let key = new
            .sections
            .get(p.section as usize)
            .and_then(|s| s.rows.get(p.item as usize))
            .map(|r| r.key)
            .ok_or(format!("inserted {p:?} out of range"))?;
        placed.insert(p, key);
    }
    let mut out = Vec::with_capacity(new_count);
    for (n, section) in new.sections.iter().enumerate() {
        let Some(old_section) =
            origin.get(n).copied().flatten().and_then(|o| old.sections.get(o).map(|s| (o, s)))
        else {
            out.push(section.rows.iter().map(|r| r.key).collect());
            continue;
        };
        let (o, old_section) = old_section;
        let mut stable = old_section
            .rows
            .iter()
            .enumerate()
            .filter(|(i, _)| !old_used.contains_key(&IndexPath::new(o, *i)))
            .map(|(_, r)| r.key);
        let mut rows = Vec::with_capacity(section.rows.len());
        for i in 0..section.rows.len() {
            match placed.get(&IndexPath::new(n, i)) {
                Some(&key) => rows.push(key),
                None => {
                    rows.push(stable.next().ok_or(format!("section {n}: too few stable rows"))?);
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
