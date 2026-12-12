//! One owner for a cmux browser (CEF) profile root's on-disk lifecycle.
//!
//! Cookies were lost at Chromium updates three times (2026-10-20 #22671: a cancelled keychain prompt made
//! encryption unavailable; 2026-12-07 #75865: the CEF 159 roll moved the Safe Storage key from v10 to v11;
//! #76493 moved it back). Each time nothing recorded which engine and key last wrote the root, nothing held a
//! copy from before the launch, and nothing noticed. This crate is that record and that copy:
//!
//! - [`ProfileState`]: the plain state at the FFI and in the stamp; inside, the transitions are types
//!   ([`ProfileRoot`]`<`[`Closed`]`>` -> [`Locked`] -> [`Migrating`] / [`Open`]), so opening without the lock or
//!   mid-migration does not compile.
//! - [`stamp`]: `Chromium Lifecycle/stamp.json` beside the root: engine, app, key tag, key verifier, per-profile
//!   database versions and cookie counts, clean close.
//! - [`lock`]: one writer per root (`flock`), released by the kernel on a crash.
//! - [`plan`]: open, migrate, downgrade copy, refuse, or recover.
//! - [`snapshot`]: every encrypted store, cloned before a migration, kept by #78408's retention.
//! - [`detector`]: a cookie drop at open against the last clean close.
//! - [`flush`]: when the app flushes the cookie store.
//!
//! No keychain call and no key: the app passes `key_check`, its own verifier of the os_crypt key.

// A refused transition hands the root (and so its lock) back in the Err, once per launch: its size is the point.
#![allow(clippy::result_large_err)]

pub mod detector;
pub mod ffi;
pub mod flush;
pub mod lock;
pub mod plan;
pub mod root;
pub mod snapshot;
pub mod stamp;
pub mod state;
pub mod store;
mod time;

pub use detector::CookieDrop;
pub use flush::{FlushEvent, flush_due};
pub use lock::{HeldElsewhere, Holder};
pub use plan::{EngineInfo, LaunchPlan, RecoveryReason};
pub use root::{
    AcquireError, Closed, Locked, Migrating, NotAcquired, Open, OpenMode, Paths, ProfileRoot,
    TransitionError,
};
pub use stamp::Stamp;
pub use state::ProfileState;
