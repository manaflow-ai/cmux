//! Reference-counted session identifier carried by [`super::HubEvent`].

use std::borrow::Borrow;
use std::ffi::OsStr;
use std::fmt;
use std::ops::Deref;
use std::sync::Arc;

/// Shared, reference-counted session identifier carried by [`super::HubEvent`]: cloning an event
/// into broadcast rings and per-connection inboxes bumps a refcount instead of allocating a new
/// `String` per token per subscriber.
#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd, Hash)]
#[repr(transparent)]
pub struct SharedSessionId(Arc<str>);

impl Default for SharedSessionId {
    fn default() -> Self {
        Self(Arc::from(""))
    }
}

impl SharedSessionId {
    pub fn as_str(&self) -> &str {
        &self.0
    }

    #[cfg(test)]
    pub(crate) fn ptr_eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
}

impl Deref for SharedSessionId {
    type Target = str;

    fn deref(&self) -> &str {
        &self.0
    }
}

impl AsRef<str> for SharedSessionId {
    fn as_ref(&self) -> &str {
        &self.0
    }
}

impl AsRef<OsStr> for SharedSessionId {
    fn as_ref(&self) -> &OsStr {
        OsStr::new(&*self.0)
    }
}

impl Borrow<str> for SharedSessionId {
    fn borrow(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for SharedSessionId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl serde::Serialize for SharedSessionId {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.0.as_ref().serialize(serializer)
    }
}

impl From<&str> for SharedSessionId {
    fn from(s: &str) -> Self {
        Self(Arc::from(s))
    }
}

impl From<String> for SharedSessionId {
    fn from(s: String) -> Self {
        Self(Arc::from(s))
    }
}

impl From<&String> for SharedSessionId {
    fn from(s: &String) -> Self {
        Self(Arc::from(s.as_str()))
    }
}

impl From<Arc<str>> for SharedSessionId {
    fn from(s: Arc<str>) -> Self {
        Self(s)
    }
}

impl From<SharedSessionId> for Arc<str> {
    fn from(s: SharedSessionId) -> Self {
        s.0
    }
}

impl From<SharedSessionId> for String {
    fn from(s: SharedSessionId) -> Self {
        s.0.as_ref().to_owned()
    }
}

impl PartialEq<str> for SharedSessionId {
    fn eq(&self, other: &str) -> bool {
        &*self.0 == other
    }
}

impl PartialEq<&str> for SharedSessionId {
    fn eq(&self, other: &&str) -> bool {
        &*self.0 == *other
    }
}

impl PartialEq<String> for SharedSessionId {
    fn eq(&self, other: &String) -> bool {
        &*self.0 == other.as_str()
    }
}

impl PartialEq<&String> for SharedSessionId {
    fn eq(&self, other: &&String) -> bool {
        &*self.0 == other.as_str()
    }
}

impl PartialEq<SharedSessionId> for str {
    fn eq(&self, other: &SharedSessionId) -> bool {
        self == &*other.0
    }
}

impl PartialEq<SharedSessionId> for &str {
    fn eq(&self, other: &SharedSessionId) -> bool {
        *self == &*other.0
    }
}

impl PartialEq<SharedSessionId> for String {
    fn eq(&self, other: &SharedSessionId) -> bool {
        self.as_str() == &*other.0
    }
}
