//! Persistent one-way upgrade ratchet for trust-domain migrations from legacy unsigned or detached
//! classical formats to hybrid `cmux-signed-envelope` files.
//!
//! Once a caller verifies a signed envelope for a named `scope` (for example
//! `"acpmux-channel:feat-cmux-next"`, `"feature-flags"`, or `"team-signed"`), [`arm`] records that
//! scope on disk (`0o600`, atomic rename with `sync_all`, unioned across sibling processes). From
//! then on [`is_armed`] returns `Ok(true)`, and callers refuse to fall back to the legacy format
//! even if the signed URL is stripped to 404. Any symlink, non-regular file, oversized file, or
//! unreadable/corrupt JSON returns `Err(...)` so callers fail closed without overwriting evidence.

use std::collections::BTreeSet;
use std::io::Write as _;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

use serde::Deserialize;

const SCHEMA: u64 = 1;
const MAX_RATCHET_BYTES: u64 = 64 * 1024;
const MAX_SCOPE_LEN: usize = 128;
static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn valid_scope(scope: &str) -> bool {
    !scope.is_empty()
        && scope.len() <= MAX_SCOPE_LEN
        && scope.bytes().all(|b| b.is_ascii_graphic() && b != b'\\')
}

fn read_file(path: &Path) -> Result<Option<BTreeSet<String>>, String> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(format!("ratchet {} is unreadable: {err}", path.display())),
    };
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return Err(format!("ratchet {} is a symlink or not a regular file", path.display()));
    }
    if meta.len() > MAX_RATCHET_BYTES {
        return Err(format!("ratchet {} exceeds {MAX_RATCHET_BYTES} bytes", path.display()));
    }
    let bytes = std::fs::read(path)
        .map_err(|err| format!("ratchet {} could not be read: {err}", path.display()))?;
    #[derive(Deserialize)]
    struct File {
        schema: u64,
        armed: Vec<String>,
    }
    let file: File = serde_json::from_slice(&bytes)
        .map_err(|err| format!("ratchet {} is corrupt JSON: {err}", path.display()))?;
    if file.schema != SCHEMA {
        return Err(format!("ratchet {} has unknown schema {}", path.display(), file.schema));
    }
    if !file.armed.iter().all(|s| valid_scope(s)) {
        return Err(format!("ratchet {} contains an invalid scope entry", path.display()));
    }
    Ok(Some(file.armed.into_iter().collect()))
}

/// Whether `scope` has previously verified a signed envelope and must never downgrade to the
/// legacy unsigned/detached format. Fails closed (`Err`) on corrupt, unreadable, or symlinked
/// ratchet files.
pub fn is_armed(path: &Path, scope: &str) -> Result<bool, String> {
    if !valid_scope(scope) {
        return Err(format!("invalid ratchet scope {scope:?}"));
    }
    Ok(read_file(path)?.is_some_and(|armed| armed.contains(scope)))
}

/// Persistently arms `scope` in `path` (merging any sibling process entries via atomic `0o600`
/// `create_new` + `sync_all` + `rename`). Fails closed if `path` is corrupt or a symlink and
/// leaves the existing file untouched.
pub fn arm(path: &Path, scope: &str) -> Result<(), String> {
    if !valid_scope(scope) {
        return Err(format!("invalid ratchet scope {scope:?}"));
    }
    let mut armed = read_file(path)?.unwrap_or_default();
    if !armed.insert(scope.to_owned()) {
        return Ok(());
    }
    let body = serde_json::json!({"schema": SCHEMA, "armed": armed}).to_string();
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|err| {
            format!("cannot create ratchet directory {}: {err}", parent.display())
        })?;
    }
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("upgrade-ratchet");
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_file_name(format!(".{name}.tmp.{}.{seq}", std::process::id()));
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.mode(0o600);
    }
    let written = (|| -> std::io::Result<()> {
        let mut file = options.open(&tmp)?;
        file.write_all(body.as_bytes())?;
        file.sync_all()?;
        drop(file);
        std::fs::rename(&tmp, path)
    })();
    if let Err(err) = written {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("cannot persist ratchet {}: {err}", path.display()));
    }
    Ok(())
}

#[cfg(test)]
#[path = "upgrade_ratchet_tests.rs"]
mod tests;
