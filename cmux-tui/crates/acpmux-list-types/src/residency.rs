//! What a chat costs its machine right now, as one versioned record: `residency` on its session
//! summary (`acpmux ls --json`, the v2 list row's `extra`) and the daemon's counts in `acpmux
//! daemon status`. acpmux writes it (`hub/residency.rs`); cmux-tui, NOW's lane caps and admission
//! read it, so a cap counts what holds memory and CPU (a resident harness, a running turn) rather
//! than records, most of which are hibernated chats that cost nothing.
//!
//! Compatibility: a reader takes a record with no `residency` (an older acpmux) as unknown, never
//! as resident or not; one with a higher `v` than [`RESIDENCY_V`] keeps the fields it knows, since a
//! newer writer only adds fields. Every field but `v` is optional on the wire.

use serde::{Deserialize, Serialize};

/// The version this build writes. Bump it only when a field's meaning changes; a new field is
/// optional and needs none.
pub const RESIDENCY_V: u32 = 1;

/// The idle policy that decides when a resident harness hibernates.
#[derive(Clone, Debug, Default, Eq, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IdlePolicy {
    /// `static` (one idle period for every chat) or `adaptive-v1` (`hub/residency.rs`).
    #[serde(default)]
    pub name: String,
    /// The idle period this chat waits now, in seconds (the daemon's base period in its status).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idle_secs: Option<u64>,
}

/// One chat's residency, or a daemon's counts of them.
#[derive(Clone, Debug, Default, Eq, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Residency {
    pub v: u32,
    /// A harness process runs for it, holding memory.
    #[serde(default)]
    pub resident: bool,
    /// A turn runs (or waits on a permission): it costs CPU too.
    #[serde(default)]
    pub busy: bool,
    /// When its harness hibernated (ms since the Unix epoch), while it is.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hibernated_at: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<IdlePolicy>,
}

impl Residency {
    /// Reads a summary's `residency` (its `extra` member, or the full summary's field). None from
    /// an older acpmux that writes none, or a value that is not one.
    pub fn of(value: Option<&serde_json::Value>) -> Option<Self> {
        let obj = value?.as_object()?;
        let v = u32::try_from(obj.get("v")?.as_u64()?).ok()?;
        if v < 1 {
            return None;
        }
        let resident = match obj.get("resident") {
            None => false,
            Some(val) => val.as_bool()?,
        };
        let busy = match obj.get("busy") {
            None => false,
            Some(val) => val.as_bool()?,
        };
        let hibernated_at = match obj.get("hibernatedAt") {
            None | Some(serde_json::Value::Null) => None,
            Some(val) => Some(val.as_u64()?),
        };
        let policy = match obj.get("policy") {
            None | Some(serde_json::Value::Null) => None,
            Some(val) => {
                let map = val.as_object()?;
                let name = match map.get("name") {
                    None => String::new(),
                    Some(name_val) => name_val.as_str()?.to_owned(),
                };
                let idle_secs = match map.get("idleSecs") {
                    None | Some(serde_json::Value::Null) => None,
                    Some(secs_val) => Some(secs_val.as_u64()?),
                };
                Some(IdlePolicy { name, idle_secs })
            }
        };
        Some(Self { v, resident, busy, hibernated_at, policy })
    }

    /// What a cap counts: every resident harness. A hibernated chat holds nothing.
    pub fn counts_for_cap(&self) -> bool {
        self.resident
    }
}

#[cfg(test)]
#[path = "residency_tests.rs"]
mod tests;
