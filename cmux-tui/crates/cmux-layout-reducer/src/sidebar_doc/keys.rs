//! Zero-allocation borrowed lookup keys for [`super::doc::Doc`] index maps.

use std::borrow::Borrow;
use std::hash::{Hash, Hasher};

use super::model::{ItemId, SectionId};

/// Zero-allocation borrowed lookup key for `(String, String)` index maps.
pub(super) trait PairKeyRef {
    fn as_pair(&self) -> (&str, &str);
}

impl PartialEq for dyn PairKeyRef + '_ {
    fn eq(&self, other: &Self) -> bool {
        self.as_pair() == other.as_pair()
    }
}

impl Eq for dyn PairKeyRef + '_ {}

impl Hash for dyn PairKeyRef + '_ {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.as_pair().hash(state);
    }
}

#[derive(Debug, Clone)]
pub(super) struct RefKey(pub(super) String, pub(super) String);

impl PairKeyRef for RefKey {
    fn as_pair(&self) -> (&str, &str) {
        (self.0.as_str(), self.1.as_str())
    }
}

impl PairKeyRef for (&str, &str) {
    fn as_pair(&self) -> (&str, &str) {
        *self
    }
}

impl PartialEq for RefKey {
    fn eq(&self, other: &Self) -> bool {
        self.as_pair() == other.as_pair()
    }
}

impl Eq for RefKey {}

impl Hash for RefKey {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.as_pair().hash(state);
    }
}

impl<'a> Borrow<dyn PairKeyRef + 'a> for RefKey {
    fn borrow(&self) -> &(dyn PairKeyRef + 'a) {
        self
    }
}

/// Zero-allocation borrowed lookup key for `(SectionId, Option<ItemId>)` list index.
pub(super) trait ListKeyRef {
    fn as_list_pair(&self) -> (&str, Option<&str>);
}

impl PartialEq for dyn ListKeyRef + '_ {
    fn eq(&self, other: &Self) -> bool {
        self.as_list_pair() == other.as_list_pair()
    }
}

impl Eq for dyn ListKeyRef + '_ {}

impl Hash for dyn ListKeyRef + '_ {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.as_list_pair().hash(state);
    }
}

#[derive(Debug, Clone)]
pub(super) struct StoredListKey(pub(super) SectionId, pub(super) Option<ItemId>);

impl ListKeyRef for StoredListKey {
    fn as_list_pair(&self) -> (&str, Option<&str>) {
        (self.0.as_str(), self.1.as_deref())
    }
}

impl ListKeyRef for (&str, Option<&str>) {
    fn as_list_pair(&self) -> (&str, Option<&str>) {
        *self
    }
}

impl PartialEq for StoredListKey {
    fn eq(&self, other: &Self) -> bool {
        self.as_list_pair() == other.as_list_pair()
    }
}

impl Eq for StoredListKey {}

impl Hash for StoredListKey {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.as_list_pair().hash(state);
    }
}

impl<'a> Borrow<dyn ListKeyRef + 'a> for StoredListKey {
    fn borrow(&self) -> &(dyn ListKeyRef + 'a) {
        self
    }
}
