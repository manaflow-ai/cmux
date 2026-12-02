//! The edits that turn one drawn order into the next, in the vocabulary of PagedList's
//! `PagedListChange` (`CmuxMobileDesign/PagedList/PagedListSource.swift`): removals, runs of new
//! rows inserted after a row (or at the top), single-row moves, and rows whose bodies changed in
//! place. The list applies them under its anchor, so the reader's row never moves (SH-11).
//!
//! Rows that keep their relative order are never moved: the moved rows are the complement of a
//! longest increasing run of the kept rows' old places, so a row arriving or leaving above the
//! reader costs one edit, not a move of every row under it.

use std::collections::{HashMap, HashSet};

/// One edit of a drawn order (top to bottom).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Edit {
    /// These rows leave.
    Remove(Vec<String>),
    /// New rows, in order, right below `after` (at the top when `None`).
    Insert { ids: Vec<String>, after: Option<String> },
    /// A row moves right below `after` (to the top when `None`).
    Move { id: String, after: Option<String> },
    /// Rows whose bodies came again, in place.
    Update(Vec<String>),
}

/// The edits that turn `before` into `after` (both without repeats), and, with `tail`, the run of
/// new rows that ends `after`, left out of the edits: a page the list appends itself. Applied in
/// order, each edit's anchor is already where `after` puts it.
pub fn diff(before: &[String], after: &[String], tail: bool) -> (Vec<Edit>, Vec<String>) {
    let old: HashMap<&str, usize> = before.iter().enumerate().map(|(at, id)| (id.as_str(), at)).collect();
    let new: HashSet<&str> = after.iter().map(String::as_str).collect();
    let mut edits = Vec::new();
    let removed: Vec<String> = before.iter().filter(|id| !new.contains(id.as_str())).cloned().collect();
    if !removed.is_empty() {
        edits.push(Edit::Remove(removed));
    }
    let mut body_end = after.len();
    if tail {
        while body_end > 0 && !old.contains_key(after[body_end - 1].as_str()) {
            body_end -= 1;
        }
    }
    let body = &after[..body_end];
    let kept: Vec<usize> = body.iter().filter_map(|id| old.get(id.as_str()).copied()).collect();
    let still: HashSet<usize> = longest_increasing(&kept).into_iter().collect();
    let mut previous: Option<&String> = None;
    let mut run: Vec<String> = Vec::new();
    let mut run_after: Option<String> = None;
    for id in body {
        match old.get(id.as_str()) {
            None => {
                if run.is_empty() {
                    run_after = previous.cloned();
                }
                run.push(id.clone());
            }
            Some(at) => {
                if !run.is_empty() {
                    edits.push(Edit::Insert { ids: std::mem::take(&mut run), after: run_after.take() });
                }
                if !still.contains(at) {
                    edits.push(Edit::Move { id: id.clone(), after: previous.cloned() });
                }
            }
        }
        previous = Some(id);
    }
    if !run.is_empty() {
        edits.push(Edit::Insert { ids: run, after: run_after });
    }
    (edits, after[body_end..].to_vec())
}

/// The values of one longest strictly increasing subsequence of `values` (patience sorting,
/// O(n log n)).
fn longest_increasing(values: &[usize]) -> Vec<usize> {
    // tails[k]: the index in `values` of the smallest last value of an increasing run of k + 1.
    let mut tails: Vec<usize> = Vec::new();
    let mut parent: Vec<Option<usize>> = vec![None; values.len()];
    for (index, value) in values.iter().enumerate() {
        let place = tails.partition_point(|&tail| values[tail] < *value);
        parent[index] = place.checked_sub(1).map(|before| tails[before]);
        if place == tails.len() {
            tails.push(index);
        } else {
            tails[place] = index;
        }
    }
    let mut out = Vec::with_capacity(tails.len());
    let mut cursor = tails.last().copied();
    while let Some(index) = cursor {
        out.push(values[index]);
        cursor = parent[index];
    }
    out.reverse();
    out
}

/// Applies `edits` and a `tail` page to `order` the way PagedList's model does (tests and the
/// parity harness): a move or insert of a row already there moves it; an anchor that is missing
/// drops the edit.
pub fn apply(order: &mut Vec<String>, edits: &[Edit], tail: &[String]) {
    for edit in edits {
        match edit {
            Edit::Remove(ids) => {
                let gone: HashSet<&String> = ids.iter().collect();
                order.retain(|id| !gone.contains(id));
            }
            Edit::Insert { ids, after } => {
                let mut anchor = after.clone();
                for id in ids {
                    if !place(order, id, anchor.as_deref()) {
                        break;
                    }
                    anchor = Some(id.clone());
                }
            }
            Edit::Move { id, after } => {
                place(order, id, after.as_deref());
            }
            Edit::Update(_) => {}
        }
    }
    for id in tail {
        if !order.contains(id) {
            order.push(id.clone());
        }
    }
}

fn place(order: &mut Vec<String>, id: &str, after: Option<&str>) -> bool {
    if after == Some(id) {
        return true;
    }
    if let Some(anchor) = after
        && !order.iter().any(|row| row == anchor)
    {
        return false;
    }
    order.retain(|row| row != id);
    let at = match after {
        None => 0,
        Some(anchor) => order.iter().position(|row| row == anchor).map_or(order.len(), |at| at + 1),
    };
    order.insert(at, id.to_owned());
    true
}

#[cfg(test)]
#[path = "edits_tests.rs"]
mod tests;
