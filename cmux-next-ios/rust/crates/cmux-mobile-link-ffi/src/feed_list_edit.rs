//! How the phone's Feed list changes from one store update to the next: the
//! inserts and removals that turn the shown row order into the new one so
//! the list applies them instead of rebuilding.
//!
//! These rules were a Swift copy in CmuxMobileFeed's `FeedListPlan.swift`
//! (`FeedSnapshotEdit`). Swift now hands the
//! row ids here and only applies the answer to its UIKit snapshot (Leo,
//! 2026-11-25: "i was wondering why we even have swift at all"; Lawrence,
//! 2026-11-02: "move as much from swift into rust as possible").
//!
//! It is linear in the rows given (hash sets, no nested scans).

use std::collections::HashSet;

/// New rows inserted before a row that was already shown.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FeedInsertGroup {
    pub before: String,
    pub ids: Vec<String>,
}

/// Inserts and removals that turn one row order into another.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FeedInsertEdit {
    pub removed: Vec<String>,
    pub groups: Vec<FeedInsertGroup>,
    /// New rows after the last kept row.
    pub tail: Vec<String>,
}

/// The edit when the rows both orders keep stay in the same order (a live
/// event, a done swipe); none when they do not (a re-sort), so the list
/// rebuilds the section instead.
#[uniffi::export]
pub fn feed_snapshot_edit(old: Vec<String>, new: Vec<String>) -> Option<FeedInsertEdit> {
    let old_set: HashSet<&str> = old.iter().map(String::as_str).collect();
    let new_set: HashSet<&str> = new.iter().map(String::as_str).collect();
    let kept_old = old.iter().filter(|id| new_set.contains(id.as_str()));
    let kept_new = new.iter().filter(|id| old_set.contains(id.as_str()));
    if !kept_old.eq(kept_new) {
        return None;
    }
    let removed = old.iter().filter(|id| !new_set.contains(id.as_str())).cloned().collect();
    let mut groups = Vec::new();
    let mut buffer: Vec<String> = Vec::new();
    for id in &new {
        if old_set.contains(id.as_str()) {
            if !buffer.is_empty() {
                groups.push(FeedInsertGroup { before: id.clone(), ids: std::mem::take(&mut buffer) });
            }
        } else {
            buffer.push(id.clone());
        }
    }
    Some(FeedInsertEdit { removed, groups, tail: buffer })
}

#[cfg(test)]
#[path = "feed_list_edit_tests.rs"]
mod tests;
