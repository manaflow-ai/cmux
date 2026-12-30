//! The conversation list's sections (`HomeConversationList`) and the invites still out.

use super::model::{Membership, Row, RowKind};
use serde::{Deserialize, Serialize};

/// `HomeConversationSectionKind`, in list order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SectionKind {
    Chiefs,
    Pinned,
    Messages,
    Invited,
}

const ORDER: [SectionKind; 4] =
    [SectionKind::Chiefs, SectionKind::Pinned, SectionKind::Messages, SectionKind::Invited];

/// `InboxRow.homeSectionKind`.
#[inline]
pub fn section_kind(row: &Row) -> SectionKind {
    if row.kind == RowKind::Chief {
        SectionKind::Chiefs
    } else if row.is_pinned {
        SectionKind::Pinned
    } else if row.kind == RowKind::Direct && row.has_invited_participant() {
        SectionKind::Invited
    } else {
        SectionKind::Messages
    }
}

/// One section: its kind and its rows' ids, in the order given.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Section {
    pub kind: SectionKind,
    pub rows: Vec<String>,
}

/// `[InboxRow].homeSections`: non-empty sections in list order.
pub fn sections(rows: &[Row]) -> Vec<Section> {
    let mut chiefs = Vec::new();
    let mut pinned = Vec::new();
    let mut messages = Vec::with_capacity(rows.len());
    let mut invited = Vec::new();
    for row in rows {
        match section_kind(row) {
            SectionKind::Chiefs => chiefs.push(row.id.clone()),
            SectionKind::Pinned => pinned.push(row.id.clone()),
            SectionKind::Messages => messages.push(row.id.clone()),
            SectionKind::Invited => invited.push(row.id.clone()),
        }
    }
    ORDER
        .into_iter()
        .zip([chiefs, pinned, messages, invited])
        .filter_map(|(kind, ids)| (!ids.is_empty()).then_some(Section { kind, rows: ids }))
        .collect()
}

/// Owned version of [`sections`]: moves `row.id` without cloning.
pub(crate) fn sections_owned(rows: Vec<Row>) -> Vec<Section> {
    let mut chiefs = Vec::new();
    let mut pinned = Vec::new();
    let mut messages = Vec::with_capacity(rows.len());
    let mut invited = Vec::new();
    for row in rows {
        let kind = section_kind(&row);
        match kind {
            SectionKind::Chiefs => chiefs.push(row.id),
            SectionKind::Pinned => pinned.push(row.id),
            SectionKind::Messages => messages.push(row.id),
            SectionKind::Invited => invited.push(row.id),
        }
    }
    ORDER
        .into_iter()
        .zip([chiefs, pinned, messages, invited])
        .filter_map(|(kind, ids)| (!ids.is_empty()).then_some(Section { kind, rows: ids }))
        .collect()
}

/// `HomeConversationLine`: a header or a row.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", tag = "kind")]
pub enum Line {
    Header { section: SectionKind },
    Row { id: String },
}

/// `[InboxRow].homeLines`.
pub fn lines(rows: &[Row]) -> Vec<Line> {
    let mut buckets: [Vec<&str>; 4] =
        [Vec::new(), Vec::new(), Vec::with_capacity(rows.len()), Vec::new()];
    for row in rows {
        let slot = match section_kind(row) {
            SectionKind::Chiefs => 0,
            SectionKind::Pinned => 1,
            SectionKind::Messages => 2,
            SectionKind::Invited => 3,
        };
        if let Some(bucket) = buckets.get_mut(slot) {
            bucket.push(row.id.as_str());
        }
    }
    let non_empty = buckets.iter().filter(|b| !b.is_empty()).count();
    let mut out = Vec::with_capacity(rows.len().saturating_add(non_empty));
    for (kind, ids) in ORDER.into_iter().zip(buckets) {
        if !ids.is_empty() {
            out.push(Line::Header { section: kind });
            out.extend(ids.into_iter().map(|id| Line::Row { id: id.to_owned() }));
        }
    }
    out
}

/// Owned version of [`lines`]: moves `row.id` without cloning.
pub(crate) fn lines_owned(rows: Vec<Row>) -> Vec<Line> {
    let total = rows.len();
    let mut buckets: [Vec<String>; 4] =
        [Vec::new(), Vec::new(), Vec::with_capacity(total), Vec::new()];
    for row in rows {
        let slot = match section_kind(&row) {
            SectionKind::Chiefs => 0,
            SectionKind::Pinned => 1,
            SectionKind::Messages => 2,
            SectionKind::Invited => 3,
        };
        if let Some(bucket) = buckets.get_mut(slot) {
            bucket.push(row.id);
        }
    }
    let non_empty = buckets.iter().filter(|b| !b.is_empty()).count();
    let mut out = Vec::with_capacity(total.saturating_add(non_empty));
    for (kind, ids) in ORDER.into_iter().zip(buckets) {
        if !ids.is_empty() {
            out.push(Line::Header { section: kind });
            out.extend(ids.into_iter().map(|id| Line::Row { id }));
        }
    }
    out
}

/// One invite still out (`pendingInvites`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingInvite {
    pub conversation: String,
    pub contact: String,
}

/// `[InboxRow].pendingInvites`.
pub fn pending_invites(rows: &[Row]) -> Vec<PendingInvite> {
    rows.iter()
        .flat_map(|row| {
            row.participants.iter().filter(|p| p.membership == Membership::Invited).map(|p| {
                PendingInvite {
                    conversation: row.id.clone(),
                    contact: p.invited_contact.clone().unwrap_or_else(|| p.display_name.clone()),
                }
            })
        })
        .collect()
}
