//! The person's pin order (`HomePins`): which rows sit pinned, in what order, and the Cloud
//! positions a drag numbered.

use super::model::{Row, RowKind};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

/// `HomePins` as Swift encodes it (`unpinned` is a set; it comes back sorted).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct Pins {
    pub pinned: Vec<String>,
    pub unpinned: BTreeSet<String>,
    #[serde(default)]
    pub positions: BTreeMap<String, u64>,
}

impl Pins {
    /// `HomePins.isPinned`: the person's choice wins, else Chiefs and owner pins are pinned.
    pub fn is_pinned(&self, row: &Row) -> bool {
        if self.pinned.contains(&row.id) {
            return true;
        }
        if self.unpinned.contains(&row.id) {
            return false;
        }
        row.kind == RowKind::Chief || row.is_pinned
    }

    /// `HomePins.split`: pinned rows in pin order (unordered ones after, as given), the rest
    /// newest first, ties by id.
    pub fn split<'a>(&self, rows: &'a [Row]) -> (Vec<&'a Row>, Vec<&'a Row>) {
        let mut order: HashMap<&str, usize> = HashMap::with_capacity(self.pinned.len());
        for (index, id) in self.pinned.iter().enumerate() {
            order.entry(id.as_str()).or_insert(index);
        }
        let mut pinned: Vec<(usize, usize, &'a Row)> = Vec::new();
        let mut rest: Vec<&'a Row> = Vec::with_capacity(rows.len());
        for (offset, row) in rows.iter().enumerate() {
            if let Some(&pin_index) = order.get(row.id.as_str()) {
                pinned.push((pin_index, offset, row));
            } else if !self.unpinned.contains(&row.id)
                && (row.kind == RowKind::Chief || row.is_pinned)
            {
                pinned.push((usize::MAX, offset, row));
            } else {
                rest.push(row);
            }
        }
        pinned.sort_unstable_by_key(|&(pin_index, offset, _)| (pin_index, offset));
        rest.sort_by(|a, b| {
            b.timestamp
                .partial_cmp(&a.timestamp)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| a.id.cmp(&b.id))
        });
        (pinned.into_iter().map(|(_, _, row)| row).collect(), rest)
    }

    /// `HomePins.setPinned`.
    pub fn set_pinned(&mut self, on: bool, row: &Row) {
        if on && self.is_pinned(row) {
            return;
        }
        self.pinned.retain(|id| id != &row.id);
        self.unpinned.remove(&row.id);
        self.positions.remove(&row.id);
        if on {
            self.pinned.push(row.id.clone());
        } else if row.kind == RowKind::Chief || row.is_pinned {
            self.unpinned.insert(row.id.clone());
        }
    }

    /// `HomePins.place(_:at:shown:)`: a drag dropped `id` at `index` of the shown pinned rows.
    pub fn place(&mut self, id: &str, index: i64, shown: &[String]) {
        let mut order: Vec<String> = shown.iter().filter(|s| *s != id).cloned().collect();
        let at = usize::try_from(index.clamp(0, i64::try_from(order.len()).unwrap_or(i64::MAX)))
            .unwrap_or(0);
        order.insert(at, id.to_owned());
        self.arrange(&order, &[]);
    }

    /// `HomePins.arrange(_:positions:)`.
    pub fn arrange(&mut self, order: &[String], numbered: &[u64]) {
        let placed: HashSet<&str> = order.iter().map(String::as_str).collect();
        let mut pinned = Vec::with_capacity(order.len().saturating_add(self.pinned.len()));
        pinned.extend(order.iter().cloned());
        pinned.extend(self.pinned.iter().filter(|id| !placed.contains(id.as_str())).cloned());
        self.pinned = pinned;
        self.unpinned.retain(|id| !placed.contains(id.as_str()));
        for (id, position) in order.iter().zip(numbered) {
            self.positions.insert(id.clone(), *position);
        }
    }

    /// `HomePins.leading`: the main Chief leads the pinned rows until the person places it.
    pub fn leading<'a>(&self, main: Option<&'a str>) -> Option<&'a str> {
        main.filter(|main| !self.pinned.iter().any(|id| id == main))
    }
}
