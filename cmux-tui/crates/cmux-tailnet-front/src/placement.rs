//! The placement table: workspace slug -> where the workspace runs now.
//!
//! Each entry is an immutable [`Placement`] behind an `Arc`. A move replaces the `Arc` in one
//! write; a reader that already cloned the old `Arc` (an accepted connection) keeps it, so open
//! connections never see a half-updated target and keep their old backend until they close.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, RwLock};

use serde::{Deserialize, Serialize};

use crate::messages::PlacementMessage;

/// One backend address, `host:port`, as the dialer takes it (a hostname, an IPv4 or a bracketed
/// IPv6 literal). Kept as text so a tailnet name or a relay name works as well as an IP.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Backend(pub String);

impl Backend {
    pub fn new(addr: impl Into<String>) -> Self {
        Self(addr.into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Where one workspace runs now.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Placement {
    /// The workspace's SSH server, if it serves one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssh: Option<Backend>,
    /// Preview port (the port the workspace's app listens on, as the user knows it) -> where that
    /// port is reachable now.
    ///
    /// On the wire the keys are strings (`{"3000": "host:3000"}`, as JSON maps need), read
    /// through `port_keys`: serde's integer-key parsing fails inside an internally tagged
    /// enum, which every [`crate::PlacementMessage`] is.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty", with = "port_keys")]
    pub previews: BTreeMap<u16, Backend>,
}

/// Preview maps with string port keys on the wire.
mod port_keys {
    use std::collections::BTreeMap;
    use std::fmt;

    use serde::de::{MapAccess, Visitor};
    use serde::ser::SerializeMap;
    use serde::{Deserialize, Deserializer, Serializer};

    use super::Backend;

    /// Formats a `u16` port into a 5-byte stack buffer with zero heap allocations.
    fn format_port(mut port: u16, buf: &mut [u8; 5]) -> &str {
        let mut pos = buf.len();
        loop {
            pos = pos.saturating_sub(1);
            let digit = (port % 10) as u8;
            if let Some(slot) = buf.get_mut(pos) {
                *slot = b'0'.saturating_add(digit);
            }
            port /= 10;
            if port == 0 {
                break;
            }
        }
        buf.get(pos..).and_then(|s| std::str::from_utf8(s).ok()).unwrap_or("0")
    }

    fn parse_port(s: &str) -> Option<u16> {
        let bytes = s.as_bytes();
        if bytes.is_empty() {
            return None;
        }
        if bytes.first() == Some(&b'+') {
            return s.parse::<u16>().ok();
        }
        if bytes.len() > 5 {
            // Leading zeros like "000080" are accepted by `str::parse::<u16>()`.
            return s.parse::<u16>().ok();
        }
        let mut acc: u32 = 0;
        for &b in bytes {
            if !b.is_ascii_digit() {
                return None;
            }
            acc = acc.saturating_mul(10).saturating_add(u32::from(b.saturating_sub(b'0')));
        }
        u16::try_from(acc).ok()
    }

    struct PortKey(u16);

    impl<'de> Deserialize<'de> for PortKey {
        fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            struct PortVisitor;

            impl Visitor<'_> for PortVisitor {
                type Value = PortKey;

                fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                    f.write_str("a decimal preview port string")
                }

                fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                    parse_port(v)
                        .map(PortKey)
                        .ok_or_else(|| E::custom(format!("preview port {v:?} is not a port")))
                }
            }

            deserializer.deserialize_str(PortVisitor)
        }
    }

    pub fn serialize<S: Serializer>(
        map: &BTreeMap<u16, Backend>,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        let mut entries = serializer.serialize_map(Some(map.len()))?;
        let mut buf = [0u8; 5];
        for (&port, backend) in map {
            entries.serialize_entry(format_port(port, &mut buf), backend)?;
        }
        entries.end()
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<BTreeMap<u16, Backend>, D::Error> {
        struct PreviewsVisitor;

        impl<'de> Visitor<'de> for PreviewsVisitor {
            type Value = BTreeMap<u16, Backend>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a map of preview ports to backend addresses")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut access: A) -> Result<Self::Value, A::Error> {
                let mut out = BTreeMap::new();
                while let Some((PortKey(port), backend)) =
                    access.next_entry::<PortKey, Backend>()?
                {
                    out.insert(port, backend);
                }
                Ok(out)
            }
        }

        deserializer.deserialize_map(PreviewsVisitor)
    }
}

/// One table entry: the placement and the generation it was written at.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub placement: Arc<Placement>,
    /// The table generation of the write that put this placement in. Strictly increasing per
    /// table, so "which target did this connection get" is answerable after the fact.
    pub generation: u64,
}

/// What [`PlacementTable::apply`] did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Applied {
    /// The workspace now has this placement (set or moved).
    Placed { generation: u64 },
    /// The workspace's placement was removed (it had one).
    Removed,
    /// Nothing changed: a remove of an unknown workspace, a move whose `from_generation` is not
    /// the current one, or a message kind this build does not know.
    Ignored,
}

#[derive(Debug, Default)]
struct Inner {
    entries: HashMap<String, Entry>,
    generation: u64,
}

/// The runtime table. Cheap to share (`Arc<PlacementTable>`); every method takes `&self`.
#[derive(Debug, Default)]
pub struct PlacementTable {
    inner: RwLock<Inner>,
}

impl PlacementTable {
    pub fn new() -> Self {
        Self::default()
    }

    fn read(&self) -> std::sync::RwLockReadGuard<'_, Inner> {
        // A panic while holding the lock cannot leave Inner half-written (every write is one
        // insert or remove), so a poisoned lock's data is still good.
        self.inner.read().unwrap_or_else(|e| e.into_inner())
    }

    fn write(&self) -> std::sync::RwLockWriteGuard<'_, Inner> {
        self.inner.write().unwrap_or_else(|e| e.into_inner())
    }

    /// Put (or replace) a workspace's placement. Returns the new generation.
    pub fn set(&self, workspace: &str, placement: Placement) -> u64 {
        let mut inner = self.write();
        inner.generation = inner.generation.saturating_add(1);
        let generation = inner.generation;
        let entry = Entry { placement: Arc::new(placement), generation };
        if let Some(slot) = inner.entries.get_mut(workspace) {
            *slot = entry;
        } else {
            inner.entries.insert(workspace.to_owned(), entry);
        }
        generation
    }

    /// Move a workspace: swap its placement atomically. With `from_generation`, the move only
    /// happens when the current entry is still that generation (a stale move from a racing
    /// orchestrator is dropped). Returns the new generation, or `None` when it was dropped.
    pub fn move_to(
        &self,
        workspace: &str,
        placement: Placement,
        from_generation: Option<u64>,
    ) -> Option<u64> {
        let mut inner = self.write();
        let next_gen = inner.generation.saturating_add(1);
        if let Some(slot) = inner.entries.get_mut(workspace) {
            if let Some(expected) = from_generation
                && slot.generation != expected
            {
                return None;
            }
            *slot = Entry { placement: Arc::new(placement), generation: next_gen };
            inner.generation = next_gen;
            return Some(next_gen);
        }
        if from_generation.is_some() {
            return None;
        }
        inner.generation = next_gen;
        inner.entries.insert(
            workspace.to_owned(),
            Entry { placement: Arc::new(placement), generation: next_gen },
        );
        Some(next_gen)
    }

    /// Remove a workspace. Open connections keep their target; new ones find nothing.
    pub fn remove(&self, workspace: &str) -> bool {
        self.write().entries.remove(workspace).is_some()
    }

    /// The workspace's current entry, cloned out (an `Arc` clone), so the caller holds no lock.
    pub fn get(&self, workspace: &str) -> Option<Entry> {
        self.read().entries.get(workspace).cloned()
    }

    /// The workspace's current SSH target.
    pub fn ssh_target(&self, workspace: &str) -> Option<(Backend, u64)> {
        let inner = self.read();
        let entry = inner.entries.get(workspace)?;
        let backend = entry.placement.ssh.clone()?;
        Some((backend, entry.generation))
    }

    /// The workspace's current target for one preview port.
    pub fn preview_target(&self, workspace: &str, port: u16) -> Option<(Backend, u64)> {
        let inner = self.read();
        let entry = inner.entries.get(workspace)?;
        let backend = entry.placement.previews.get(&port).cloned()?;
        Some((backend, entry.generation))
    }

    /// Every workspace slug in the table, sorted.
    pub fn workspaces(&self) -> Vec<String> {
        let mut out: Vec<String> = self.read().entries.keys().cloned().collect();
        out.sort_unstable();
        out
    }

    /// Apply one wire message.
    pub fn apply(&self, message: &PlacementMessage) -> Applied {
        match message {
            PlacementMessage::Set { workspace, placement, .. } => {
                Applied::Placed { generation: self.set(workspace, placement.clone()) }
            }
            PlacementMessage::Moved { workspace, placement, from_generation, .. } => {
                match self.move_to(workspace, placement.clone(), *from_generation) {
                    Some(generation) => Applied::Placed { generation },
                    None => Applied::Ignored,
                }
            }
            PlacementMessage::Removed { workspace, .. } => {
                if self.remove(workspace) {
                    Applied::Removed
                } else {
                    Applied::Ignored
                }
            }
            PlacementMessage::Unknown => Applied::Ignored,
        }
    }
}

#[cfg(test)]
#[path = "placement_tests.rs"]
mod tests;
