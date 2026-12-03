//! `NativePopupInputState` (NativePopupInputState.swift): the text a person typed that the page
//! has not yet acknowledged. A model the page sends before it saw an edit keeps the local text,
//! scoped to the presentation and to fields still live under the same ancestors.

use super::super::popup::RowKind;
use super::protocol::{Model, Row};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// One unacknowledged edit.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Pending {
    pub sequence: i64,
    pub value: String,
    /// `["search"]`, or `["row", ancestor ids...]`: an edit never lands on a field that moved.
    pub identity: Vec<String>,
}

/// The input state; serializable so the app can hold it between ops.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct InputState {
    pub pending: BTreeMap<String, Pending>,
    pub sequence: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_sequence: Option<i64>,
}

/// A live text field: the page's acknowledged sequence and the field's identity.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveField {
    pub acknowledgment: i64,
    pub identity: Vec<String>,
}

impl InputState {
    /// `record(id:value:model:allocate:)` (NativePopupInputState.swift:9). `allocate` maps the
    /// floor to the edit's sequence (the host's shared counter); without it, floor + 1.
    pub fn record(
        &mut self,
        id: &str,
        value: &str,
        model: Option<&Model>,
        allocate: Option<&dyn Fn(i64) -> i64>,
    ) {
        let Some(field) = model.and_then(|m| fields(m).remove(id)) else {
            self.last_sequence = None;
            return;
        };
        let floor = self.sequence.max(field.acknowledgment);
        self.sequence = allocate.map_or(floor.saturating_add(1), |allocate| allocate(floor));
        self.pending.insert(
            id.to_string(),
            Pending { sequence: self.sequence, value: value.to_string(), identity: field.identity },
        );
        self.last_sequence = Some(self.sequence);
    }

    /// `preservingLocalEdits(in:)` (NativePopupInputState.swift:17): drops edits the page has
    /// acknowledged or whose field went away, and puts the rest over `incoming`'s text.
    pub fn preserving_local_edits(&mut self, incoming: &Model) -> Model {
        let active = fields(incoming);
        self.pending.retain(|id, local| {
            active
                .get(id)
                .is_some_and(|f| f.identity == local.identity && f.acknowledgment < local.sequence)
        });
        let mut next = incoming.clone();
        if let Some(field) = next.search.as_mut()
            && let Some(local) = self.pending.get(&field.id)
        {
            field.value = local.value.clone();
        }
        let pending = &self.pending;
        fn preserve(rows: &[Row], pending: &BTreeMap<String, Pending>) -> Vec<Row> {
            rows.iter()
                .map(|input| {
                    let mut row = input.clone();
                    if row.kind == RowKind::TextField
                        && let Some(local) = pending.get(&row.id)
                    {
                        row.value = Some(local.value.clone());
                    }
                    if let Some(children) = &input.children {
                        row.children = Some(preserve(children, pending));
                    }
                    row
                })
                .collect()
        }
        next.mapping_rows(|rows| preserve(rows, pending))
    }
}

/// `fields(in:)` (NativePopupInputState.swift:38): every enabled text field with an edit
/// sequence, by id. A row field with the search's id replaces it, as Swift's dictionary does.
pub fn fields(model: &Model) -> BTreeMap<String, LiveField> {
    let mut result = BTreeMap::new();
    if let Some(search) = &model.search
        && search.disabled != Some(true)
        && let Some(acknowledgment) = search.edit_sequence
    {
        result.insert(
            search.id.clone(),
            LiveField { acknowledgment, identity: vec!["search".to_string()] },
        );
    }
    fn visit<'a>(
        rows: impl Iterator<Item = &'a Row>,
        ancestors: &[String],
        result: &mut BTreeMap<String, LiveField>,
    ) {
        for row in rows.filter(|r| !r.is_disabled()) {
            if row.kind == RowKind::TextField
                && let Some(acknowledgment) = row.edit_sequence
            {
                let mut identity = vec!["row".to_string()];
                identity.extend(ancestors.iter().cloned());
                result.insert(row.id.clone(), LiveField { acknowledgment, identity });
            }
            if let Some(children) = &row.children {
                let mut next = ancestors.to_vec();
                next.push(row.id.clone());
                visit(children.iter(), &next, result);
            }
        }
    }
    visit(model.all_rows().into_iter(), &[], &mut result);
    result
}
