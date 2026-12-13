//! `stamp.json`: what last wrote a profile root (engine, app, Safe Storage key)
//! and what its stores held at the last clean close. It lives in the sibling
//! `Chromium Lifecycle` folder, never in the root: Chromium reads every folder
//! of the root as a profile.

use crate::state::ProfileState;
use crate::store::MetaVersion;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::io::{self, Write};
use std::path::Path;

/// Bumped when a field changes meaning; a newer stamp than this crate knows is read as a downgrade.
pub const STAMP_VERSION: u32 = 1;

/// One profile folder's record in the stamp.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProfileRecord {
    /// The cookie database's `meta` (Network/Cookies, else Cookies), when it had one.
    #[serde(default)]
    pub cookie_db: Option<MetaVersion>,
    /// The newest login database's `meta`.
    #[serde(default)]
    pub login_db: Option<MetaVersion>,
    /// Persistent cookie rows at the last clean close.
    #[serde(default)]
    pub persistent_cookies: Option<u64>,
    /// When the person last cleared this profile's cookies (Clear Browsing Data), ms since 1970.
    #[serde(default)]
    pub cleared_at_ms: Option<i64>,
}

/// The stamp of a profile root.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stamp {
    pub stamp_version: u32,
    pub chromium_major: u32,
    pub cef_version: String,
    pub app_version: String,
    pub bundle_id: String,
    /// The Safe Storage key's prefix in encrypted values: "v10" or "v11".
    pub key_tag: String,
    /// The app's opaque verifier of the os_crypt key (never the key); empty when the app had none.
    pub key_check: String,
    /// Per profile folder name.
    #[serde(default)]
    pub profiles: BTreeMap<String, ProfileRecord>,
    /// The last close finished (stores flushed, the lock released by `close`).
    pub clean_close: bool,
    /// The lifecycle state the stamp was written in.
    pub state: ProfileState,
    /// RFC 3339 UTC.
    pub written_at: String,
    /// The same moment, ms since 1970.
    pub written_at_ms: i64,
}

/// Reading a stamp.
#[derive(Debug)]
pub enum StampRead {
    Absent,
    Read(Box<Stamp>),
    /// There is a file but not a stamp this crate can read (damaged, or a newer stamp_version's).
    Unreadable(String),
}

/// Reads the stamp at `path`.
pub fn read(path: &Path) -> StampRead {
    match std::fs::read(path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => StampRead::Absent,
        Err(e) => StampRead::Unreadable(e.to_string()),
        Ok(bytes) => match serde_json::from_slice::<Stamp>(&bytes) {
            Ok(stamp) if stamp.stamp_version <= STAMP_VERSION => StampRead::Read(Box::new(stamp)),
            Ok(stamp) => StampRead::Unreadable(format!(
                "stamp_version {} is newer than {STAMP_VERSION}",
                stamp.stamp_version
            )),
            Err(e) => StampRead::Unreadable(e.to_string()),
        },
    }
}

/// Writes `bytes` to `path` atomically: a temporary file beside it, fsync, rename, fsync of the folder.
pub fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let dir = path.parent().ok_or_else(|| io::Error::other("no parent folder"))?;
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("file");
    let tmp = dir.join(format!(".{name}.{}.tmp", std::process::id()));
    let result = (|| {
        let mut file = OpenOptions::new().write(true).create(true).truncate(true).open(&tmp)?;
        set_mode(&tmp, 0o600)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        std::fs::rename(&tmp, path)?;
        File::open(dir)?.sync_all()
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

/// Writes the stamp at `path` atomically.
pub fn write(path: &Path, stamp: &Stamp) -> io::Result<()> {
    let bytes = serde_json::to_vec_pretty(stamp).map_err(io::Error::other)?;
    write_atomic(path, &bytes)
}

pub(crate) fn set_mode(path: &Path, mode: u32) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
}

/// Creates `path` (and its parents) as 0700 folders.
pub(crate) fn private_dir(path: &Path) -> io::Result<()> {
    std::fs::create_dir_all(path)?;
    set_mode(path, 0o700)
}
