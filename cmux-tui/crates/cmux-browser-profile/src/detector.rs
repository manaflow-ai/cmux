//! The cookie-drop detector: after open, compares each profile's persistent cookie count with the last clean
//! close's, so a wipe like 2026-10-20 (#22671) or 2026-12-07 (#75865, #76493) is reported at the first launch that
//! did it, with the versions and key tags on both sides.

use crate::stamp::Stamp;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// A drop counts when at least this many rows went...
pub const MIN_LOST_ROWS: u64 = 20;
/// ...and at least this share of them (percent).
pub const MIN_LOST_PERCENT: u64 = 30;

/// One profile's cookie drop.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CookieDrop {
    pub profile: String,
    pub before: u64,
    pub after: u64,
    pub from_version: String,
    pub to_version: String,
    pub from_major: u32,
    pub to_major: u32,
    pub key_tag_changed: bool,
}

/// `before -> after` is a drop by the thresholds.
pub fn is_drop(before: u64, after: u64) -> bool {
    let lost = before.saturating_sub(after);
    lost >= MIN_LOST_ROWS && lost.saturating_mul(100) >= before.saturating_mul(MIN_LOST_PERCENT)
}

/// The worst drop (most rows lost) of `counts_now` against `previous`, the stamp read at acquire.
/// A profile cleared since that stamp was written (`cleared_at_ms`) is skipped, and so is a stamp that was not
/// written at a clean close (its counts may be stale).
pub fn check(
    previous: &Stamp,
    counts_now: &BTreeMap<String, u64>,
    cleared_since: &BTreeMap<String, i64>,
    to_version: &str,
    to_major: u32,
    to_key_tag: &str,
) -> Option<CookieDrop> {
    if !previous.clean_close {
        return None;
    }
    counts_now
        .iter()
        .filter_map(|(profile, &after)| {
            let record = previous.profiles.get(profile)?;
            let before = record.persistent_cookies?;
            let cleared =
                record.cleared_at_ms.into_iter().chain(cleared_since.get(profile).copied()).max();
            if cleared.is_some_and(|at| at >= previous.written_at_ms) {
                return None;
            }
            is_drop(before, after).then(|| CookieDrop {
                profile: profile.clone(),
                before,
                after,
                from_version: previous.app_version.clone(),
                to_version: to_version.to_string(),
                from_major: previous.chromium_major,
                to_major,
                key_tag_changed: previous.key_tag != to_key_tag,
            })
        })
        .max_by_key(|d| d.before.saturating_sub(d.after))
}

#[cfg(test)]
mod tests {
    use super::is_drop;

    #[test]
    fn thresholds() {
        assert!(is_drop(100, 50));
        assert!(is_drop(100, 70));
        assert!(!is_drop(100, 71));
        assert!(!is_drop(30, 11)); // 19 rows
        assert!(is_drop(20, 0));
        assert!(!is_drop(10_000, 7_100)); // 29 %
        assert!(!is_drop(5, 50));
    }
}
