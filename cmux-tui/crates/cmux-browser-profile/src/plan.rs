//! The launch plan: from the stamp, the engine about to start and what is on disk, what to do before Chromium
//! starts. A pure function of its inputs (`plan`); `crate::root` gathers them.

use crate::stamp::Stamp;
use crate::store::{CHROMIUM_COOKIE_DB_VERSION, CHROMIUM_LOGIN_DB_VERSION, MetaVersion};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;

/// The engine about to start on the root, as the app knows it before `CefInitialize`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct EngineInfo {
    pub chromium_major: u32,
    #[serde(default)]
    pub cef_version: String,
    /// The Safe Storage key's tag this build reads and writes: "v10" or "v11".
    pub key_tag: String,
    /// The app's opaque verifier of the os_crypt key (an HMAC of a constant under the key, say). Empty: unknown,
    /// never compared.
    #[serde(default)]
    pub key_check: String,
    /// The cookie database version this engine writes (its kCurrentVersionNumber).
    #[serde(default = "default_cookie_db")]
    pub cookie_db_version: i64,
    /// The login database version this engine writes.
    #[serde(default = "default_login_db")]
    pub login_db_version: i64,
}

fn default_cookie_db() -> i64 {
    CHROMIUM_COOKIE_DB_VERSION
}
fn default_login_db() -> i64 {
    CHROMIUM_LOGIN_DB_VERSION
}

/// Why a store needs recovery.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecoveryReason {
    /// A migration began (its snapshot was taken) and neither committed nor rolled back: the process died.
    InterruptedMigration,
    /// The last close was not clean and `PRAGMA quick_check` failed.
    QuickCheckFailed,
}

/// What to do before Chromium starts on the root.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum LaunchPlan {
    /// Start Chromium on the root.
    Open,
    /// Snapshot, move the stores to this engine (the app's key-tag re-encryption; Chromium's own schema
    /// migration at load), commit. `from_major` 0: the root had no stamp yet.
    Migrate { from_major: u32, to_major: u32, from_key_tag: String, to_key_tag: String },
    /// The root was written by a newer engine: run on a copy at `path`; never open the original.
    DowngradeCopy { path: PathBuf, stamp_major: u32, engine_major: u32, reason: String },
    /// The os_crypt key changed: start Chromium with encryption unavailable (`--cmux-mock-keychain-unavailable`)
    /// so it drops nothing it cannot decrypt; a snapshot is taken at open.
    Refused { reason: String },
    /// Restore `stores` (`<profile>/<file>`) from the newest snapshot (`snapshot`, None: there is none) and keep
    /// the damaged files aside, then plan again.
    CorruptRecovering { reason: RecoveryReason, stores: Vec<String>, snapshot: Option<String> },
}

impl LaunchPlan {
    /// The plain state a root is in under this plan.
    pub fn state(&self) -> crate::ProfileState {
        use crate::ProfileState;
        match self {
            LaunchPlan::Open => ProfileState::Locked,
            LaunchPlan::Migrate { .. } => ProfileState::Locked,
            LaunchPlan::DowngradeCopy { .. } => ProfileState::DowngradeCopy,
            LaunchPlan::Refused { .. } => ProfileState::Refused,
            LaunchPlan::CorruptRecovering { .. } => ProfileState::CorruptRecovering,
        }
    }
}

/// What `crate::root` read from disk for `plan`.
#[derive(Clone, Debug, Default)]
pub struct DiskView {
    /// The root has at least one profile store file.
    pub has_stores: bool,
    /// The stamp could not be read (damaged, or written by a newer crate).
    pub stamp_unreadable: Option<String>,
    /// Per profile: cookie and login database meta.
    pub metas: BTreeMap<String, (Option<MetaVersion>, Option<MetaVersion>)>,
    /// An interrupted migration's snapshot name.
    pub interrupted_migration: Option<String>,
    /// Stores that failed `quick_check` (`<profile>/<file>`), read only after an unclean close.
    pub corrupt: Vec<String>,
    /// The newest finished snapshot's name.
    pub newest_snapshot: Option<String>,
    /// `Chromium Lifecycle/downgrade-<major>` for the engine's major.
    pub downgrade_path: PathBuf,
}

/// The plan for `engine` on a root whose stamp is `stamp`.
pub fn plan(stamp: Option<&Stamp>, engine: &EngineInfo, disk: &DiskView) -> LaunchPlan {
    if let Some(snapshot) = &disk.interrupted_migration {
        return LaunchPlan::CorruptRecovering {
            reason: RecoveryReason::InterruptedMigration,
            stores: Vec::new(),
            snapshot: Some(snapshot.clone()),
        };
    }
    // A store newer than this engine can read, whatever the stamp says.
    for (profile, (cookie, login)) in &disk.metas {
        for (what, meta, supported) in [
            ("cookie", cookie, engine.cookie_db_version),
            ("login", login, engine.login_db_version),
        ] {
            if let Some(meta) = meta
                && meta.last_compatible_version > supported
            {
                return LaunchPlan::DowngradeCopy {
                    path: disk.downgrade_path.clone(),
                    stamp_major: stamp.map_or(0, |s| s.chromium_major),
                    engine_major: engine.chromium_major,
                    reason: format!(
                        "{profile}: {what} database last_compatible_version {} > {supported}",
                        meta.last_compatible_version
                    ),
                };
            }
        }
    }
    if let Some(reason) = &disk.stamp_unreadable
        && disk.has_stores
    {
        // A stamp this crate cannot read may be a newer crate's: treat it as a newer engine's root.
        return LaunchPlan::DowngradeCopy {
            path: disk.downgrade_path.clone(),
            stamp_major: 0,
            engine_major: engine.chromium_major,
            reason: format!("stamp unreadable: {reason}"),
        };
    }
    let Some(stamp) = stamp else {
        if !disk.has_stores {
            return LaunchPlan::Open;
        }
        // Stores without a stamp: written before this crate. Snapshot first, then stamp it.
        return LaunchPlan::Migrate {
            from_major: 0,
            to_major: engine.chromium_major,
            from_key_tag: String::new(),
            to_key_tag: engine.key_tag.clone(),
        };
    };
    if engine.chromium_major < stamp.chromium_major {
        return LaunchPlan::DowngradeCopy {
            path: disk.downgrade_path.clone(),
            stamp_major: stamp.chromium_major,
            engine_major: engine.chromium_major,
            reason: format!(
                "engine Chromium {} < stamp's {}",
                engine.chromium_major, stamp.chromium_major
            ),
        };
    }
    if stamp.key_tag == engine.key_tag
        && !stamp.key_check.is_empty()
        && !engine.key_check.is_empty()
        && stamp.key_check != engine.key_check
    {
        return LaunchPlan::Refused {
            reason: format!(
                "the {} Safe Storage key changed since {} wrote the root",
                engine.key_tag, stamp.app_version
            ),
        };
    }
    if !stamp.clean_close && !disk.corrupt.is_empty() {
        return LaunchPlan::CorruptRecovering {
            reason: RecoveryReason::QuickCheckFailed,
            stores: disk.corrupt.clone(),
            snapshot: disk.newest_snapshot.clone(),
        };
    }
    if engine.chromium_major > stamp.chromium_major || engine.key_tag != stamp.key_tag {
        return LaunchPlan::Migrate {
            from_major: stamp.chromium_major,
            to_major: engine.chromium_major,
            from_key_tag: stamp.key_tag.clone(),
            to_key_tag: engine.key_tag.clone(),
        };
    }
    LaunchPlan::Open
}
