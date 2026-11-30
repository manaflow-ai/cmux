//! The Linux package's "update pending" marker (`cmux host package-upgraded`,
//! cmux-host `package_upgrade.rs`): a deb/rpm upgrade installed new binaries while sessions
//! were busy, so the restart onto them waits. The drain writes [`PATH`]; the status replies
//! (`cmux host status --json`, acpmux's `_acpmux/status`) carry its [`UpdatePending`] as
//! `update_pending`, which a client shows as "update available" and an older client ignores.

use serde::{Deserialize, Serialize};

/// Where the drain keeps the marker.
pub const PATH: &str = "/var/lib/cmux/update-pending.json";

/// What a status reply says of a pending update.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdatePending {
    /// The installed package version the running daemons are not on yet; empty when the marker
    /// was written by a drain that did not know it.
    #[serde(default)]
    pub version: String,
    /// Unix seconds since the update has waited.
    pub since: u64,
}

/// The marker as the drain writes it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Marker {
    #[serde(flatten)]
    pub pending: UpdatePending,
    /// `/proc/sys/kernel/random/boot_id` at the write: a reboot starts every daemon on the new
    /// binaries, so a marker of an earlier boot is spent.
    #[serde(default)]
    pub boot_id: String,
    /// The sessions that held it, as the drain last saw them.
    #[serde(default)]
    pub busy: String,
}

/// The marker file's text; None when it is not a marker.
pub fn parse_marker(text: &str) -> Option<Marker> {
    serde_json::from_str(text.trim()).ok()
}

/// The marker file's text to its status field; None when it is not a marker.
pub fn parse(text: &str) -> Option<UpdatePending> {
    parse_marker(text).map(|m| m.pending)
}

/// The status field of the marker on this boot (`boot_id`, None when unknown): None when there
/// is no marker or it was written before a reboot, which applied the update.
pub fn current(text: &str, boot_id: Option<&str>) -> Option<UpdatePending> {
    let marker = parse_marker(text)?;
    match boot_id {
        Some(now) if !marker.boot_id.is_empty() && marker.boot_id != now.trim() => None,
        _ => Some(marker.pending),
    }
}

#[cfg(test)]
#[path = "update_pending_tests.rs"]
mod tests;
