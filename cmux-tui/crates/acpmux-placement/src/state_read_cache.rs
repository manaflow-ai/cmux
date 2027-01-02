//! Reads of small private state files that the daemon asks for many times a minute.
//!
//! Each read still `lstat`s the path, so a change is seen on the very next read, but the file is
//! opened, owner-checked and read only when its identity changed: device, inode, size, mode,
//! owner, mtime and ctime (a chmod, an ACL change, a rename over it or a write all move ctime).
//! A file whose ctime is within [`RACY`] of when it was read is never reused: a filesystem clock
//! coarser than a write could otherwise leave two same-size writes with one stamp, so a consent
//! revoked in place could read as the grant before it.
#[cfg(unix)]
use anyhow::Context;
use anyhow::Result;
use std::path::Path;
#[cfg(unix)]
use std::path::PathBuf;
use std::sync::Arc;

#[cfg(unix)]
const RACY: std::time::Duration = std::time::Duration::from_secs(2);
#[cfg(unix)]
const MAX_ENTRIES: usize = 64;
#[cfg(unix)]
const MAX_FILE_BYTES: usize = 256 * 1024;

#[cfg(unix)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Identity {
    dev: u64,
    ino: u64,
    size: u64,
    mode: u32,
    uid: u32,
    mtime: (i64, i64),
    ctime: (i64, i64),
}

#[cfg(unix)]
impl Identity {
    fn of(metadata: &std::fs::Metadata) -> Self {
        use std::os::unix::fs::MetadataExt;
        Self {
            dev: metadata.dev(),
            ino: metadata.ino(),
            size: metadata.size(),
            mode: metadata.mode(),
            uid: metadata.uid(),
            mtime: (metadata.mtime(), metadata.mtime_nsec()),
            ctime: (metadata.ctime(), metadata.ctime_nsec()),
        }
    }

    /// Whether a read at `read_at` could have raced a write still to come with the same stamp.
    fn racy(&self, read_at: std::time::SystemTime, window: std::time::Duration) -> bool {
        // Every write, chmod or rename moves ctime, and nothing can set it back.
        let newest = self.ctime;
        let stamp = std::time::UNIX_EPOCH
            .checked_add(std::time::Duration::new(
                newest.0.max(0) as u64,
                newest.1.clamp(0, 999_999_999) as u32,
            ))
            .unwrap_or(std::time::UNIX_EPOCH);
        read_at.duration_since(stamp).map_or(true, |age| age < window)
    }
}

#[cfg(unix)]
struct Entry {
    identity: Identity,
    bytes: Arc<[u8]>,
}

#[cfg(unix)]
static CACHE: std::sync::Mutex<Option<std::collections::HashMap<PathBuf, Entry>>> =
    std::sync::Mutex::new(None);

#[cfg(test)]
thread_local! {
    /// Opens on this thread: tests run in parallel, and each counts only its own.
    pub static OPENS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

fn open_and_read(path: &Path) -> Result<(std::fs::File, Vec<u8>)> {
    use std::io::Read;
    #[cfg(test)]
    OPENS.with(|opens| opens.set(opens.get() + 1));
    let mut file = crate::config::private_state_file(path)?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    Ok((file, bytes))
}

/// The bytes of the private state file at `path`, as [`crate::config::private_state_file`]
/// opens it (its errors, a missing file's included), reread only when the file changed.
pub fn read(path: &Path) -> Result<Arc<[u8]>> {
    #[cfg(unix)]
    {
        read_within(path, RACY)
    }
    #[cfg(not(unix))]
    {
        Ok(open_and_read(path)?.1.into())
    }
}

#[cfg(unix)]
fn read_within(path: &Path, window: std::time::Duration) -> Result<Arc<[u8]>> {
    {
        let identity = match std::fs::symlink_metadata(path) {
            Ok(metadata) if metadata.is_file() => Identity::of(&metadata),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                forget(path);
                return Err(error)
                    .with_context(|| format!("open private state file {}", path.display()));
            }
            // Let the validated open classify other failures and non-regular files.
            _ => {
                forget(path);
                return Ok(open_and_read(path)?.1.into());
            }
        };
        if let Some(entry) =
            CACHE.lock().unwrap_or_else(|e| e.into_inner()).as_ref().and_then(|c| c.get(path))
            && entry.identity == identity
        {
            return Ok(entry.bytes.clone());
        }
        let read_at = std::time::SystemTime::now();
        let (file, bytes) = open_and_read(path)?;
        let bytes: Arc<[u8]> = bytes.into();
        // Bind the bytes to the validated descriptor. A path swapped away and back during
        // the open could otherwise give the replacement's bytes the original file's stamp.
        let opened = file.metadata().ok().map(|m| Identity::of(&m));
        let mut cache = CACHE.lock().unwrap_or_else(|e| e.into_inner());
        let cache = cache.get_or_insert_with(Default::default);
        if bytes.len() <= MAX_FILE_BYTES
            && opened == Some(identity)
            && !identity.racy(read_at, window)
        {
            if cache.len() >= MAX_ENTRIES {
                cache.clear();
            }
            cache.insert(path.to_path_buf(), Entry { identity, bytes: bytes.clone() });
        } else {
            cache.remove(path);
        }
        Ok(bytes)
    }
}

#[cfg(unix)]
fn forget(path: &Path) {
    if let Some(cache) = CACHE.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
        cache.remove(path);
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn write_old(path: &Path, bytes: &[u8]) {
        std::fs::write(path, bytes).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
    }

    /// No racy window: these tests count opens, and a stamp is trusted as soon as it is read.
    const TRUST: std::time::Duration = std::time::Duration::ZERO;

    fn opens_for(path: &Path, reads: usize, window: std::time::Duration) -> (usize, Arc<[u8]>) {
        let before = OPENS.with(std::cell::Cell::get);
        let mut last = None;
        for _ in 0..reads {
            last = Some(read_within(path, window).unwrap());
        }
        (OPENS.with(std::cell::Cell::get) - before, last.unwrap())
    }

    #[test]
    fn a_hundred_reads_of_an_unchanged_file_open_it_once_and_a_change_is_read_next() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("consent.json");
        write_old(&path, br#"{"control":true}"#);
        let (opens, bytes) = opens_for(&path, 100, TRUST);
        assert_eq!(opens, 1, "100 reads of an unchanged file open it once, not 100 times");
        assert_eq!(&*bytes, br#"{"control":true}"#);

        // Revoked in place: the next read sees it.
        write_old(&path, br#"{"control":false}"#);
        let (opens, bytes) = opens_for(&path, 1, TRUST);
        assert_eq!(opens, 1);
        assert_eq!(&*bytes, br#"{"control":false}"#);
    }

    #[test]
    fn a_file_written_just_now_is_reread_every_time() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("consent.json");
        write_old(&path, b"{}");
        let (opens, _) = opens_for(&path, 3, std::time::Duration::from_secs(3600));
        assert_eq!(opens, 3, "a stamp inside the racy window is never trusted");
    }

    #[test]
    fn a_removed_file_is_an_error_and_a_chmod_is_rechecked() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("machine-credential.json");
        write_old(&path, b"{}");
        read_within(&path, TRUST).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o666)).unwrap();
        assert!(
            read_within(&path, TRUST).is_err(),
            "a group-writable file is refused, not served from memory"
        );
        std::fs::remove_file(&path).unwrap();
        assert!(read_within(&path, TRUST).is_err());
    }

    #[test]
    fn replacing_a_private_record_with_same_size_bytes_invalidates_the_cache() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("trust.json");
        let replacement = dir.path().join("replacement");
        write_old(&path, br#"{"folder":"trusted"}"#);
        let (opens, _) = opens_for(&path, 100, TRUST);
        assert_eq!(opens, 1);

        write_old(&replacement, br#"{"folder":"unknown"}"#);
        std::fs::rename(&replacement, &path).unwrap();
        let (opens, bytes) = opens_for(&path, 100, TRUST);
        assert_eq!(opens, 1);
        assert_eq!(&*bytes, br#"{"folder":"unknown"}"#);
    }
}
