//! Persistent one-way upgrade ratchet for trust-domain migrations from legacy unsigned or detached
//! classical formats to hybrid `cmux-signed-envelope` files.
//!
//! Once a caller verifies a signed envelope for a named `scope` (for example
//! `"acpmux-channel:feat-cmux-next"`, `"feature-flags"`, or `"team-signed"`), [`arm`] records that
//! scope on disk (`0o600`, atomic rename with `sync_all`, unioned across sibling processes). From
//! then on [`is_armed`] returns `Ok(true)`, and callers refuse to fall back to the legacy format
//! even if the signed URL is stripped to 404. Any symlink, non-regular file, oversized file, or
//! unreadable/corrupt JSON returns `Err(...)` so callers fail closed without overwriting evidence.

use std::borrow::Cow;
use std::collections::BTreeSet;
use std::io::{Read as _, Write as _};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};

const SCHEMA: u64 = 1;
const MAX_RATCHET_BYTES: u64 = 64 * 1024;
const MAX_SCOPE_LEN: usize = 128;
static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn valid_scope(scope: &str) -> bool {
    !scope.is_empty()
        && scope.len() <= MAX_SCOPE_LEN
        && scope.bytes().all(|b| b.is_ascii_graphic() && b != b'\\')
}

fn ensure_parent_dir(path: &Path) -> Result<(), String> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent).map_err(|err| {
            format!("cannot create ratchet directory {}: {err}", parent.display())
        })?;
    }
    Ok(())
}

fn lock_ratchet(path: &Path) -> Result<std::fs::File, String> {
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|n| !n.is_empty())
        .ok_or_else(|| format!("invalid ratchet path {}", path.display()))?;
    ensure_parent_dir(path)?;
    let lock_path = path.with_file_name(format!(".{name}.lock"));
    let pre_meta = match std::fs::symlink_metadata(&lock_path) {
        Ok(meta) if meta.file_type().is_file() => Some(meta),
        Ok(_) => {
            return Err(format!(
                "ratchet lock {} is a symlink or not a regular file",
                lock_path.display()
            ));
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(err) => {
            return Err(format!("cannot stat ratchet lock {}: {err}", lock_path.display()));
        }
    };
    let mut options = std::fs::OpenOptions::new();
    options.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.mode(0o600);
    }
    let lock_file = options
        .open(&lock_path)
        .map_err(|err| format!("cannot open ratchet lock {}: {err}", lock_path.display()))?;
    let fd_meta = lock_file
        .metadata()
        .map_err(|err| format!("cannot stat ratchet lock {}: {err}", lock_path.display()))?;
    if !fd_meta.file_type().is_file() {
        return Err(format!("ratchet lock {} is not a regular file", lock_path.display()));
    }
    #[cfg(unix)]
    if let Some(pre) = pre_meta {
        use std::os::unix::fs::MetadataExt as _;
        if fd_meta.dev() != pre.dev() || fd_meta.ino() != pre.ino() {
            return Err(format!("ratchet lock {} changed during open", lock_path.display()));
        }
    }
    let _ = pre_meta;
    lock_file
        .lock()
        .map_err(|err| format!("cannot lock ratchet {}: {err}", lock_path.display()))?;
    Ok(lock_file)
}

#[cfg(unix)]
fn sync_parent_dir(path: &Path) {
    let dir = match path.parent() {
        Some(parent) if !parent.as_os_str().is_empty() => parent,
        _ => Path::new("."),
    };
    if let Ok(handle) = std::fs::File::open(dir) {
        let _ = handle.sync_all();
    }
}

#[cfg(not(unix))]
fn sync_parent_dir(_path: &Path) {}

#[derive(Deserialize)]
struct RatchetFileRef<'a> {
    schema: u64,
    #[serde(borrow)]
    armed: Vec<Cow<'a, str>>,
}

#[derive(Serialize)]
struct RatchetWire<'a> {
    schema: u64,
    armed: &'a BTreeSet<String>,
}

fn read_raw_file(path: &Path) -> Result<Option<Vec<u8>>, String> {
    for attempt in 0..3 {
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
        let file = match std::fs::File::open(path) {
            Ok(file) => file,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(err) => return Err(format!("ratchet {} could not be read: {err}", path.display())),
        };
        let fd_meta = file
            .metadata()
            .map_err(|err| format!("ratchet {} metadata unreadable: {err}", path.display()))?;
        if !fd_meta.file_type().is_file() || fd_meta.len() > MAX_RATCHET_BYTES {
            return Err(format!("ratchet {} is not a valid regular file", path.display()));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt as _;
            if fd_meta.dev() != meta.dev() || fd_meta.ino() != meta.ino() {
                if attempt < 2 {
                    continue;
                }
                return Err(format!("ratchet {} changed during read", path.display()));
            }
        }
        let _ = attempt;
        let cap = usize::try_from(fd_meta.len()).unwrap_or(0).saturating_add(1);
        let mut bytes = Vec::with_capacity(cap);
        file.take(MAX_RATCHET_BYTES + 1)
            .read_to_end(&mut bytes)
            .map_err(|err| format!("ratchet {} could not be read: {err}", path.display()))?;
        if bytes.len() as u64 > MAX_RATCHET_BYTES {
            return Err(format!("ratchet {} exceeds {MAX_RATCHET_BYTES} bytes", path.display()));
        }
        return Ok(Some(bytes));
    }
    Err(format!("ratchet {} changed during read", path.display()))
}

fn parse_ratchet_ref<'a>(path: &Path, bytes: &'a [u8]) -> Result<RatchetFileRef<'a>, String> {
    let file: RatchetFileRef<'a> = serde_json::from_slice(bytes)
        .map_err(|err| format!("ratchet {} is corrupt JSON: {err}", path.display()))?;
    if file.schema != SCHEMA {
        return Err(format!("ratchet {} has unknown schema {}", path.display(), file.schema));
    }
    if !file.armed.iter().all(|s| valid_scope(s)) {
        return Err(format!("ratchet {} contains an invalid scope entry", path.display()));
    }
    Ok(file)
}

fn read_file(path: &Path) -> Result<Option<BTreeSet<String>>, String> {
    let Some(bytes) = read_raw_file(path)? else { return Ok(None) };
    let file = parse_ratchet_ref(path, &bytes)?;
    Ok(Some(file.armed.into_iter().map(Cow::into_owned).collect()))
}

fn check_armed(path: &Path, scope: &str) -> Result<bool, String> {
    let Some(bytes) = read_raw_file(path)? else { return Ok(false) };
    let file = parse_ratchet_ref(path, &bytes)?;
    Ok(file.armed.iter().any(|s| s.as_ref() == scope))
}

/// Whether `scope` has previously verified a signed envelope and must never downgrade to the
/// legacy unsigned/detached format. Fails closed (`Err`) on corrupt, unreadable, or symlinked
/// ratchet files.
pub fn is_armed(path: &Path, scope: &str) -> Result<bool, String> {
    if !valid_scope(scope) {
        return Err(format!("invalid ratchet scope {scope:?}"));
    }
    check_armed(path, scope)
}

/// Persistently arms `scope` in `path` (merging any sibling process entries via atomic `0o600`
/// `create_new` + `sync_all` + `rename` under an exclusive advisory lock). Fails closed if `path`
/// is corrupt or a symlink and leaves the existing file untouched.
pub fn arm(path: &Path, scope: &str) -> Result<(), String> {
    if !valid_scope(scope) {
        return Err(format!("invalid ratchet scope {scope:?}"));
    }
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|n| !n.is_empty())
        .ok_or_else(|| format!("invalid ratchet path {}", path.display()))?;
    // Pre-check before acquiring the lock so corrupt/symlinked files fail closed without creating
    // a lock file, and already-armed scopes succeed without writing even in read-only directories.
    if check_armed(path, scope)? {
        return Ok(());
    }
    let _lock = lock_ratchet(path)?;
    let mut armed = read_file(path)?.unwrap_or_default();
    if !armed.insert(scope.to_owned()) {
        return Ok(());
    }
    let body = serde_json::to_string(&RatchetWire { schema: SCHEMA, armed: &armed })
        .map_err(|err| format!("cannot serialize ratchet {}: {err}", path.display()))?;
    if body.len() as u64 > MAX_RATCHET_BYTES {
        return Err(format!("ratchet {} exceeds {MAX_RATCHET_BYTES} bytes", path.display()));
    }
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
    sync_parent_dir(path);
    Ok(())
}

#[cfg(test)]
#[path = "upgrade_ratchet_tests.rs"]
mod tests;
