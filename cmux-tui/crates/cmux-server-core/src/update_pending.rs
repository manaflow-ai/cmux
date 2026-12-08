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
mod tests {
    use super::*;

    #[test]
    fn a_marker_reads_with_or_without_a_version() {
        let full = r#"{"since":7,"version":"0.1.0+1","busy":"cmux/chat","reason":"x","apply":"y"}"#;
        assert_eq!(parse(full), Some(UpdatePending { version: "0.1.0+1".into(), since: 7 }));
        assert_eq!(
            parse(r#"{"since":7,"busy":"a"}"#),
            Some(UpdatePending { version: String::new(), since: 7 })
        );
        assert_eq!(parse("not json"), None);
        assert_eq!(parse(r#"{"version":"1"}"#), None);
    }

    #[test]
    fn a_marker_of_an_earlier_boot_is_spent() {
        let m = r#"{"since":7,"version":"2","boot_id":"aaa"}"#;
        let want = Some(UpdatePending { version: "2".into(), since: 7 });
        assert_eq!(current(m, Some("aaa\n")), want);
        assert_eq!(current(m, None), want);
        assert_eq!(current(m, Some("bbb")), None);
        assert_eq!(current(r#"{"since":7}"#, Some("bbb")).map(|p| p.since), Some(7));
    }
}
