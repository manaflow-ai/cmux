//! Keeps the cmux browser's imported cookies in step with a Chromium-family
//! browser on the same Mac, asked over the app FFI
//! (`include/cmux_cookie_sync.h`, Swift module `CCmuxCookieSyncFFI`, linked
//! through cmux-app-ffi).
//!
//! After the app imports a profile's cookies, it starts a sync on that
//! profile's `Cookies` database. One thread watches the database's
//! directory, reads a private copy after the browser commits, and tells the
//! app which cookie domains changed since the last import; the app
//! re-imports those domains with its own importer (decryption and the
//! browser engine write stay there) and commits. Nothing here decrypts a
//! value, keeps one, or sends anything anywhere: the fingerprint is a hash
//! per host.
//!
//! - [`mod@fingerprint`]: a database's per-host hashes (access times excluded; SQLite reading requires `full`);
//! - `newer` (`full`): the cookies the cmux profile holds newer than a source's (never overwritten);
//! - [`mod@diff`]: the domains that differ between two fingerprints;
//! - [`baseline`]: the last imported fingerprint, saved per source;
//! - [`schedule`]: the debounce and minimum interval, on an injected clock;
//! - `engine` (`full`): what a scan reports, and the watching thread (`watch`:
//!   kqueue on macOS, notify elsewhere);
//! - `ffi` (`full`): the C ABI.

pub mod baseline;
pub mod diff;
#[cfg(feature = "full")]
pub mod engine;
#[cfg(feature = "full")]
pub mod ffi;
pub mod fingerprint;
mod hash;
#[cfg(feature = "full")]
pub mod newer;
pub mod schedule;
#[cfg(feature = "full")]
mod watch;

pub use diff::{Diff, diff};
#[cfg(feature = "full")]
pub use engine::{Config, CookieSync, Core, Cost, Reason, Report, Source};
#[cfg(feature = "full")]
pub use fingerprint::fingerprint;
pub use fingerprint::{Fingerprint, Scan, ScanError};
pub use schedule::Scheduler;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn lean_diff_and_scheduler_work_without_full_feature() {
        let mut before = crate::Fingerprint::new();
        before.insert(".example.com".into(), 1);
        let mut after = crate::Fingerprint::new();
        after.insert(".example.com".into(), 2);
        let d = crate::diff(&before, &after);
        assert_eq!(d.changed, vec!["example.com"]);
        assert!(d.removed.is_empty());
    }
}
