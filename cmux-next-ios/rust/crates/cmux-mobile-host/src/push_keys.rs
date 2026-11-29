//! The push keys of paired phones (PROTOCOL.md "Keys at pairing"): a phone
//! sends its push key, signed by its identity key, on every `auth`; once
//! `auth` passes, hostd keeps it here and seals that phone's notifications
//! to it (`sealed_notify.rs`).
//!
//! An entry counts only while the Mac still pairs that phone with the same
//! identity key ([`PushKeys::for_paired`]): a removed or re-keyed phone gets
//! no sealed push. The file (`<state>/push-keys.json`, mode 0600) holds
//! public keys only.
//!
//! There is no cap on how many phones it remembers: a key is set only after
//! `auth` passes for a phone the person paired, and removing that phone
//! removes its key, so the map is as large as the phones the person paired.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Mutex, PoisonError};

use serde::{Deserialize, Serialize};

use crate::pairing::DeviceTrust;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Entry {
    identity_key: String,
    push_key: String,
}

/// Paired phones' push keys, by phone device id.
#[derive(Debug, Default)]
pub struct PushKeys {
    path: Option<PathBuf>,
    keys: Mutex<BTreeMap<String, Entry>>,
}

impl PushKeys {
    /// Kept in memory only (tests, unsupervised hostd).
    pub fn memory() -> Self {
        Self::default()
    }

    /// Kept in `path`; starts with what the file holds (nothing when it is
    /// missing or unreadable).
    pub fn load(path: PathBuf) -> Self {
        let keys = std::fs::read(&path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<BTreeMap<String, Entry>>(&bytes).ok())
            .unwrap_or_default();
        Self { path: Some(path), keys: Mutex::new(keys) }
    }

    /// Records `push_key` for `phone`, which proved `identity_key`.
    pub fn set(&self, phone: &str, identity_key: &str, push_key: &str) {
        let mut keys = self.keys.lock().unwrap_or_else(PoisonError::into_inner);
        if keys.get(phone).is_some_and(|e| e.identity_key == identity_key && e.push_key == push_key) {
            return;
        }
        let entry = Entry { identity_key: identity_key.to_owned(), push_key: push_key.to_owned() };
        keys.insert(phone.to_owned(), entry);
        self.save(&keys);
    }

    /// Forgets `phone`'s push key.
    pub fn remove(&self, phone: &str) {
        let mut keys = self.keys.lock().unwrap_or_else(PoisonError::into_inner);
        if keys.remove(phone).is_some() {
            self.save(&keys);
        }
    }

    /// `(phone, push key)` for every phone the Mac pairs now with the same
    /// identity key that vouched for its push key.
    pub fn for_paired(&self, trust: &DeviceTrust) -> Vec<(String, String)> {
        let keys = self.keys.lock().unwrap_or_else(PoisonError::into_inner);
        trust
            .devices
            .iter()
            .filter_map(|device| {
                let entry = keys.get(&device.id)?;
                (entry.identity_key == device.identity_key)
                    .then(|| (device.id.clone(), entry.push_key.clone()))
            })
            .collect()
    }

    fn save(&self, keys: &BTreeMap<String, Entry>) {
        let Some(path) = &self.path else { return };
        if let Err(error) = write_private(path, &serde_json::to_vec(keys).unwrap_or_default()) {
            tracing::warn!(%error, "could not save phone push keys");
        }
    }
}

/// Writes `bytes` to `path` with mode 0600, through a temporary file and a rename.
pub fn write_private(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write as _;
    use std::os::unix::fs::OpenOptionsExt as _;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let temporary = path.with_extension("tmp");
    let mut file =
        std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&temporary)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    std::fs::rename(&temporary, path)
}

#[cfg(test)]
#[path = "push_keys_tests.rs"]
mod tests;
