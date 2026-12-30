//! Splice-tracking row key index for [`super::sidebar_layout_fold`].

use crate::sidebar_layout_engine::Key;
use std::collections::HashMap;

// MARK: - Key index

/// Splices a [`KeyIndex`] keeps before it is built again (`SidebarLayoutKeyIndex.compactAfter`).
pub const COMPACT_AFTER: usize = 32;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Splice {
    start: usize,
    removed: usize,
    inserted: usize,
}

/// `SidebarLayoutKeyIndex`: each row key's position, kept current through splices without rehashing every row. A
/// lookup moves the position it was built with past each splice since; after [`COMPACT_AFTER`] splices the table is
/// built again, once.
#[derive(Debug, Clone, Default)]
pub struct KeyIndex {
    /// Positions as built (valid before every splice).
    base: HashMap<Key, usize>,
    /// Keys a splice inserted: their position right after splice `epoch - 1`.
    added: HashMap<Key, (usize, usize)>,
    splices: Vec<Splice>,
}

impl KeyIndex {
    pub fn new<'a>(keys: impl IntoIterator<Item = &'a Key>) -> KeyIndex {
        let mut base = HashMap::new();
        for (i, key) in keys.into_iter().enumerate() {
            base.insert(key.clone(), i);
        }
        KeyIndex { base, added: HashMap::new(), splices: Vec::new() }
    }

    /// The position of `key`'s row, or nil when no row has it.
    pub fn position(&self, key: &Key) -> Option<usize> {
        if let Some(&(position, epoch)) = self.added.get(key) {
            return self.moved(position, epoch);
        }
        self.base.get(key).and_then(|&p| self.moved(p, 0))
    }

    /// `position` (valid after `epoch` splices) moved past the splices after it; nil when one removed it.
    fn moved(&self, position: usize, epoch: usize) -> Option<usize> {
        let mut p = position;
        for splice in self.splices.get(epoch..).unwrap_or(&[]) {
            if p >= splice.start.saturating_add(splice.removed) {
                p = (p.saturating_sub(splice.removed)).saturating_add(splice.inserted);
            } else if p >= splice.start {
                return None;
            }
        }
        Some(p)
    }

    /// The rows (whose keys are `keys`, already spliced) replaced `removed` rows at `start` with `inserted`.
    pub fn splice<'a>(
        &mut self,
        start: usize,
        removed: usize,
        inserted: &[Key],
        keys: impl IntoIterator<Item = &'a Key>,
    ) {
        if self.splices.len() >= COMPACT_AFTER {
            *self = KeyIndex::new(keys);
            return;
        }
        self.splices.push(Splice { start, removed, inserted: inserted.len() });
        let epoch = self.splices.len();
        for (offset, key) in inserted.iter().enumerate() {
            self.added.insert(key.clone(), (start.saturating_add(offset), epoch));
        }
    }
}
