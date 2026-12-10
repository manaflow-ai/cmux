//! The peers this device has linked with over an ML-KEM-keyed WireGuard tunnel (PROTOCOL.md
//! "Post-quantum key exchange", "Downgrade").
//!
//! An active attacker on signaling can strip `pqKey` from a phone's `wg-init`: the Mac then takes the
//! phone for an older one and answers classically, and the phone, seeing no `pqCiphertext`, takes the
//! Mac for an older one. Once a pair has linked with ML-KEM, neither side goes back: each records the
//! other's device id here, and a later classical offer or answer from a recorded peer is refused
//! instead of linked. A peer that has never linked with ML-KEM (an older build) still links
//! classically, as before.
//!
//! The record is one JSON array of device ids in a 0600 file, written whole (temp file, then rename).
//! A record that cannot be read is treated as empty and logged: the protection it adds is against a
//! network attacker, and a file this device cannot read must not cut the person off their Mac.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// The record of peers that linked with ML-KEM.
#[derive(Debug)]
pub struct PqPins {
    path: Option<PathBuf>,
    peers: Mutex<BTreeSet<String>>,
}

/// The most peers kept: a phone pairs with a few Macs, a Mac with a few phones.
const MAX_PEERS: usize = 4096;

impl PqPins {
    /// A record kept only in memory (tests, and a process with nowhere to write).
    pub fn in_memory() -> Self {
        Self { path: None, peers: Mutex::new(BTreeSet::new()) }
    }

    /// The record at `path`, read now; written back on each new peer.
    pub fn load(path: impl Into<PathBuf>) -> Self {
        let path = path.into();
        let peers = match std::fs::read(&path) {
            Ok(bytes) => match serde_json::from_slice::<Vec<String>>(&bytes) {
                Ok(list) => list.into_iter().collect(),
                Err(error) => {
                    tracing::warn!(path = %path.display(), %error, "unreadable ML-KEM pin record; starting empty");
                    BTreeSet::new()
                }
            },
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => BTreeSet::new(),
            Err(error) => {
                tracing::warn!(path = %path.display(), %error, "cannot read the ML-KEM pin record; starting empty");
                BTreeSet::new()
            }
        };
        Self { path: Some(path), peers: Mutex::new(peers) }
    }

    /// The phone's record: `$HOME/Library/Application Support/cmux-mobile-link/pq-pins.json` (on iOS,
    /// HOME is the app's container), or in memory when HOME is unset.
    pub fn phone_default() -> Self {
        match std::env::var_os("HOME") {
            Some(home) => {
                Self::load(Path::new(&home).join("Library/Application Support/cmux-mobile-link/pq-pins.json"))
            }
            None => Self::in_memory(),
        }
    }

    /// Whether `peer` linked with ML-KEM before.
    pub fn knows(&self, peer: &str) -> bool {
        self.peers.lock().unwrap_or_else(std::sync::PoisonError::into_inner).contains(peer)
    }

    /// Records that `peer` linked with ML-KEM. Never fails the link: a write error is logged.
    pub fn record(&self, peer: &str) {
        let snapshot = {
            let mut peers = self.peers.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if peers.contains(peer) || peers.len() >= MAX_PEERS || peer.is_empty() {
                return;
            }
            peers.insert(peer.to_owned());
            peers.iter().cloned().collect::<Vec<_>>()
        };
        let Some(path) = &self.path else { return };
        if let Err(error) = write_whole(path, &snapshot) {
            tracing::warn!(path = %path.display(), %error, "cannot write the ML-KEM pin record");
        }
    }
}

fn write_whole(path: &Path, peers: &[String]) -> std::io::Result<()> {
    use std::io::Write as _;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension(format!("json.{}.tmp", std::process::id()));
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.mode(0o600);
    }
    let mut file = options.open(&tmp)?;
    file.write_all(&serde_json::to_vec(peers).map_err(std::io::Error::other)?)?;
    file.sync_all()?;
    std::fs::rename(&tmp, path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_recorded_peer_is_known_again_after_a_reload() {
        let dir = std::env::temp_dir().join(format!("pq-pins-{}", uuid::Uuid::new_v4()));
        let path = dir.join("pins.json");
        let pins = PqPins::load(&path);
        assert!(!pins.knows("mac-1"));
        pins.record("mac-1");
        assert!(pins.knows("mac-1"));
        let again = PqPins::load(&path);
        assert!(again.knows("mac-1"));
        assert!(!again.knows("mac-2"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;
            assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn an_unreadable_record_starts_empty() {
        let dir = std::env::temp_dir().join(format!("pq-pins-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("pins.json");
        std::fs::write(&path, b"not json").unwrap();
        let pins = PqPins::load(&path);
        assert!(!pins.knows("mac-1"));
        pins.record("mac-1");
        assert!(PqPins::load(&path).knows("mac-1"));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
