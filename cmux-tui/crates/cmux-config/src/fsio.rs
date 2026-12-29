//! File reads and atomic publishes (Swift `CmuxConfigFile.source` and
//! `publish`).

use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};

use crate::store::FileRead;

/// The file's text; `""` for a missing file.
pub fn read_source(path: &Path) -> FileRead {
    match fs::read(path) {
        Ok(bytes) => match String::from_utf8(bytes) {
            Ok(text) => FileRead::Text(text),
            Err(_) => FileRead::Unreadable(format!("{} is not UTF-8", path.display())),
        },
        Err(error) if error.kind() == io::ErrorKind::NotFound => FileRead::Text(String::new()),
        Err(error) => FileRead::Unreadable(error.to_string()),
    }
}

/// Writes `text` to `path` atomically (temp file + rename in the same
/// directory). A symlinked file (dotfile repos) is written through, so the
/// link stays; an existing file keeps its permission bits.
pub fn publish(path: &Path, text: &str) -> io::Result<()> {
    let (target, existing_meta) = resolve_symlinks_with_meta(path);
    write_atomic_with_meta(&target, text.as_bytes(), existing_meta)
}

/// Process-unique nonce generator seeded once from OS randomness (`Uuid::new_v4`),
/// avoiding a per-write `getrandom` syscall while remaining collision-free with
/// `create_new(true)`.
fn next_temp_nonce() -> (u64, u64) {
    static SEED: OnceLock<u64> = OnceLock::new();
    static SEQ: AtomicU64 = AtomicU64::new(1);
    let seed = *SEED.get_or_init(|| {
        let bytes = uuid::Uuid::new_v4().into_bytes();
        let hi = u64::from_le_bytes([
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        ]);
        let lo = u64::from_le_bytes([
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ]);
        hi ^ lo
    });
    (seed, SEQ.fetch_add(1, Ordering::Relaxed))
}

fn temp_path(directory: &Path, name: &str) -> PathBuf {
    let (seed, seq) = next_temp_nonce();
    let mut file_name = String::with_capacity(name.len().saturating_add(39));
    file_name.push('.');
    file_name.push_str(name);
    file_name.push('.');
    use std::fmt::Write as _;
    let _ = write!(file_name, "{seed:016x}{seq:016x}.tmp");
    directory.join(file_name)
}

/// Atomic write of `bytes` to `path` (no symlink resolution).
pub fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    #[cfg(unix)]
    let existing = fs::metadata(path).ok();
    #[cfg(not(unix))]
    let existing = None;
    write_atomic_with_meta(path, bytes, existing)
}

fn write_atomic_with_meta(
    path: &Path,
    bytes: &[u8],
    existing_meta: Option<fs::Metadata>,
) -> io::Result<()> {
    let directory =
        path.parent().filter(|dir| !dir.as_os_str().is_empty()).unwrap_or(Path::new("."));
    let name = path.file_name().map(|name| name.to_string_lossy()).unwrap_or_default();
    let temporary = temp_path(directory, &name);
    let result = (|| {
        // A fresh name (never follows a planted link) that has the existing
        // file's permission bits before any byte is written.
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        let existing_perms = existing_meta.map(|meta| {
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            let perms = meta.permissions();
            options.mode(perms.mode() & 0o7777);
            perms
        });
        #[cfg(not(unix))]
        let _ = existing_meta;

        // Avoid unconditional `create_dir_all` stat/mkdir syscalls on the common
        // path where the parent directory already exists.
        let mut file = match options.open(&temporary) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                fs::create_dir_all(directory)?;
                options.open(&temporary)?
            }
            Err(error) => return Err(error),
        };
        #[cfg(unix)]
        if let Some(perms) = existing_perms {
            // The mode passed at create is masked by the umask; set it via fchmod on the open fd.
            file.set_permissions(perms)?;
        }
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(&temporary, path)?;
        // The rename is durable only once the directory entry is on disk.
        #[cfg(unix)]
        File::open(directory)?.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

fn resolve_symlinks_with_meta(path: &Path) -> (PathBuf, Option<fs::Metadata>) {
    let mut current = path.to_path_buf();
    for _ in 0..32 {
        let Ok(metadata) = fs::symlink_metadata(&current) else {
            return (current, None);
        };
        if !metadata.file_type().is_symlink() {
            return (current, Some(metadata));
        }
        let Ok(target) = fs::read_link(&current) else {
            return (current, None);
        };
        current = match current.parent() {
            Some(parent) if !target.is_absolute() => parent.join(target),
            _ => target,
        };
    }
    #[cfg(unix)]
    let meta = fs::metadata(&current).ok();
    #[cfg(not(unix))]
    let meta = None;
    (current, meta)
}

/// `path` with symlinks in its last component followed (at most 32 hops).
pub fn resolve_symlinks(path: &Path) -> PathBuf {
    resolve_symlinks_with_meta(path).0
}
