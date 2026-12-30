//! The fields of a daemon's `identify` reply the connection rules read.
//!
//! The daemon writes them in cmux-tui-core's `identify` (`server.rs`,
//! `server/capabilities.rs`); that crate is the daemon itself and is not
//! linked into the app, so this reads the same wire keys.

use serde::Deserialize;
use serde_json::Value;
use std::collections::BTreeSet;

#[derive(Clone, Debug, Default, Deserialize, PartialEq)]
pub struct Identity {
    pub app: String,
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub build_commit: Option<String>,
    #[serde(rename = "protocol")]
    pub protocol: i64,
    /// The oldest app protocol the daemon still serves; absent on daemons
    /// that predate the field (they serve only their own `protocol`'s window).
    #[serde(default)]
    pub min_protocol: Option<i64>,
    #[serde(default)]
    pub capabilities: Vec<String>,
    #[serde(default)]
    pub session: String,
    #[serde(default)]
    pub registry_id: Option<String>,
    /// Fences one daemon boot; compared, never read.
    #[serde(default)]
    pub generation: Value,
}

impl Identity {
    pub fn supports(&self, capability: &str) -> bool {
        self.capabilities.iter().any(|c| c == capability)
    }

    /// The capabilities as a set, for many lookups.
    pub fn capability_set(&self) -> BTreeSet<&str> {
        self.capabilities.iter().map(String::as_str).collect()
    }

    /// The session's stable identity: `registry_id` lowercased; `None` when
    /// absent or empty.
    pub fn session_id(&self) -> Option<String> {
        self.registry_id
            .as_deref()
            .filter(|id| !id.is_empty())
            .map(|id| if id.is_ascii() { id.to_ascii_lowercase() } else { id.to_lowercase() })
    }

    /// The identity in one reply line (`{"ok": true, "data": {...}}`). As the
    /// app's `DaemonIdentity` decodes it, the reply must name its boot's
    /// `generation` as a string: a reply without one would let two boots'
    /// replies fence as one (`handshake::metadata_fenced`).
    pub fn from_reply(line: &str) -> Result<Self, String> {
        #[derive(Deserialize)]
        struct Envelope {
            data: Identity,
        }
        let identity = serde_json::from_str::<Envelope>(line)
            .map(|e| e.data)
            .map_err(|e| format!("DaemonIdentity: {e}"))?;
        if !identity.generation.is_string() {
            return Err("DaemonIdentity: generation must be a string".to_string());
        }
        Ok(identity)
    }
}
