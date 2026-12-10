//! The list plan: what the Workspaces list shows, as sections of rows, each
//! named by a stable integer key. Built off the main thread
//! ([`crate::store`]); immutable once built, so the main thread reads one
//! while the next is being worked out.

use std::collections::HashMap;
use std::sync::Arc;

use crate::diff::IndexPath;

/// A row's stable key for the life of the store: one per row id
/// ([`Interner`]). The list keys its cells and height cache by it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct RowKey(pub u64);

/// A section's stable key, as [`RowKey`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SectionKey(pub u64);

/// What a section is. The plan's sections come in this order, each only
/// when it has a row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SectionKind {
    /// The rows that need you, from every live Mac.
    NeedsYou,
    /// Pinned workspaces across Macs.
    Pinned,
    /// Every Mac's rows in its sidebar's order, Mac after Mac: loose
    /// workspaces, group headers and their members.
    Workspaces,
}

impl SectionKind {
    pub fn id(self) -> &'static str {
        match self {
            SectionKind::NeedsYou => "needs",
            SectionKind::Pinned => "pinned",
            SectionKind::Workspaces => "workspaces",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlanSection {
    pub key: SectionKey,
    /// Stable text id: `needs`, `pinned`, `workspaces`.
    pub id: Arc<str>,
    pub kind: SectionKind,
    pub rows: Vec<PlanRow>,
}

/// What a row is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RowKind {
    /// A section's title row (the list draws "Needs You", "Pinned",
    /// "Workspaces"): first in its section.
    Title { section: SectionKind },
    /// A workspace of Mac `mac` (the phone's Mac id), `workspace` its
    /// daemon key (the app's `Workspace.id`).
    Workspace { mac: Arc<str>, workspace: Arc<str> },
    /// A group's header. `group` is its sidebar document item id;
    /// `folded` when its members are hidden on this phone; `members`
    /// counts its workspaces listed under it, shown or folded away (not
    /// the ones in Needs You or Pinned).
    GroupHeader { mac: Arc<str>, group: Arc<str>, name: Arc<str>, folded: bool, members: u32 },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlanRow {
    pub key: RowKey,
    /// Stable text id, its parts joined by U+001F (shown here as `␟`):
    /// `t␟<section>`, `w␟<mac>␟<workspace>`, `g␟<mac>␟<group item>`. A
    /// workspace keeps its id (and key) when it moves between sections, and
    /// is listed once.
    pub id: Arc<str>,
    pub kind: RowKind,
    /// Group levels above it: 0 for a title, a loose workspace and a
    /// top-level group; a member of a top-level group is 1.
    pub depth: u8,
}

/// One plan. `version` grows by one per plan the store builds.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Plan {
    pub version: u64,
    pub sections: Vec<PlanSection>,
}

impl Plan {
    pub fn row_count(&self) -> usize {
        self.sections.iter().map(|s| s.rows.len()).sum()
    }

    /// Every row's index path (the first place of a key named twice).
    pub fn index(&self) -> HashMap<RowKey, IndexPath> {
        let mut out = HashMap::with_capacity(self.row_count());
        for (s, section) in self.sections.iter().enumerate() {
            for (i, row) in section.rows.iter().enumerate() {
                out.entry(row.key).or_insert(IndexPath::new(s, i));
            }
        }
        out
    }

    pub fn row(&self, at: IndexPath) -> Option<&PlanRow> {
        self.sections.get(at.section as usize)?.rows.get(at.item as usize)
    }

    /// The rows of each section, as keys: what the list shows.
    pub fn keys(&self) -> Vec<Vec<RowKey>> {
        self.sections.iter().map(|s| s.rows.iter().map(|r| r.key).collect()).collect()
    }
}

/// Text ids to stable integer keys, for rows and for sections. Keys are
/// never reused, so a key the list still holds never names another row.
#[derive(Debug, Default)]
pub struct Interner {
    keys: HashMap<Arc<str>, u64>,
    ids: Vec<Arc<str>>,
}

impl Interner {
    pub fn key(&mut self, id: &str) -> u64 {
        if let Some(&key) = self.keys.get(id) {
            return key;
        }
        let key = self.ids.len() as u64;
        let id: Arc<str> = Arc::from(id);
        self.ids.push(id.clone());
        self.keys.insert(id, key);
        key
    }

    /// The shared text of an id already interned (one allocation per id).
    pub fn text(&self, key: u64) -> Option<&Arc<str>> {
        self.ids.get(usize::try_from(key).ok()?)
    }

    pub fn get(&self, id: &str) -> Option<u64> {
        self.keys.get(id).copied()
    }
}
