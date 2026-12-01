//! When a tool call started and ended, written on its row (decision 231). The page's v1 reader
//! works both out from the call's events (toolItems.ts `mergeToolItem`: a call starts at its first
//! event and ends at the first that reports it completed or failed); a page that reads rows gets
//! them from here and works nothing out.
use super::OwnedRow;

/// A call's new row, in its turn's group, dated at the line that bore it.
pub(super) fn born(mut row: OwnedRow, group: &Option<OwnedRow>, at_ms: u64) -> OwnedRow {
    row.group = group.as_ref().map(|group| group.id);
    row.fields.insert("startedAt".into(), at_ms.to_string());
    row
}
/// The call's row closes, dated at the line that ended it.
pub(super) fn end(row: &mut OwnedRow, at_ms: u64) {
    row.open = false;
    row.fields.insert("endedAt".into(), at_ms.to_string());
}

#[cfg(test)]
#[path = "calls_tests.rs"]
mod tests;
