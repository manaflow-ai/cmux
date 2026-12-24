//! Resolve folders using the spelling stored by the filesystem.

use std::path::{Path, PathBuf};

/// `path` resolved (symlinks, `..`) and spelled as the filesystem stores it:
/// on macOS, F_GETPATH gives the stored case and Unicode form of every
/// component for directories, so a case-different or differently normalized
/// spelling of a path compares equal to its root. Elsewhere `realpath`
/// already returns the stored names.
pub(crate) async fn fs_spelling(path: &str) -> Option<PathBuf> {
    let canonical = tokio::fs::canonicalize(path).await.ok()?;
    if !tokio::fs::metadata(&canonical).await.ok()?.is_dir() {
        return Some(canonical);
    }
    #[cfg(target_os = "macos")]
    if let Some(stored) = stored_path_async(canonical.clone()).await {
        return Some(stored);
    }
    Some(canonical)
}

#[cfg(target_os = "macos")]
async fn stored_path_async(path: PathBuf) -> Option<PathBuf> {
    tokio::task::spawn_blocking(move || stored_path(&path)).await.ok().flatten()
}

#[cfg(target_os = "macos")]
fn stored_path(path: &Path) -> Option<PathBuf> {
    use std::os::fd::AsRawFd;
    use std::os::unix::ffi::OsStringExt;
    use std::os::unix::fs::OpenOptionsExt;

    // O_DIRECTORY + O_NONBLOCK prevents blocking on a FIFO even if the entry
    // is swapped after the metadata check (TOCTOU); O_CLOEXEC keeps the fd
    // from leaking across exec.
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_DIRECTORY | libc::O_CLOEXEC)
        .open(path)
        .ok()?;
    let mut buf = vec![0u8; libc::PATH_MAX as usize];
    // SAFETY: F_GETPATH writes at most PATH_MAX bytes into `buf`, which holds
    // PATH_MAX bytes, for a descriptor this function owns.
    let r = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, buf.as_mut_ptr()) };
    if r == -1 {
        return None;
    }
    let end = buf.iter().position(|&b| b == 0)?;
    buf.truncate(end);
    Some(PathBuf::from(std::ffi::OsString::from_vec(buf)))
}

/// The canonical form of `path` when it is absolute and names a directory.
pub(super) async fn canonical_dir(path: &str) -> Option<String> {
    if !Path::new(path).is_absolute() {
        return None;
    }
    let canonical = tokio::fs::canonicalize(path).await.ok()?;
    if !tokio::fs::metadata(&canonical).await.ok()?.is_dir() {
        return None;
    }
    #[cfg(target_os = "macos")]
    let canonical = stored_path_async(canonical.clone()).await.unwrap_or(canonical);
    Some(canonical.to_string_lossy().into_owned())
}

#[cfg(all(test, acpmux_tests_server, unix))]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    use std::time::Duration;

    fn make_fifo(path: &Path) {
        let c_path = CString::new(path.as_os_str().as_bytes()).expect("fifo path has no NUL");
        // SAFETY: `c_path` is a valid NUL-terminated path passed to POSIX `mkfifo`.
        let rc = unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) };
        assert_eq!(rc, 0, "mkfifo({}) failed: {}", path.display(), std::io::Error::last_os_error());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn canonical_dir_rejects_fifo_without_blocking() {
        let dir = tempfile::tempdir().expect("tempdir");
        let fifo = dir.path().join("hang.fifo");
        make_fifo(&fifo);
        let fifo_str = fifo.to_string_lossy().into_owned();

        let handle = tokio::spawn(async move { canonical_dir(&fifo_str).await });
        let result = tokio::time::timeout(Duration::from_secs(1), handle).await;
        assert!(
            matches!(result, Ok(Ok(None))),
            "canonical_dir on a FIFO must promptly return Ok(None), got {result:?}"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn fs_spelling_does_not_block_on_fifo() {
        let dir = tempfile::tempdir().expect("tempdir");
        let fifo = dir.path().join("spelling.fifo");
        make_fifo(&fifo);
        let fifo_str = fifo.to_string_lossy().into_owned();

        let handle = tokio::spawn(async move { fs_spelling(&fifo_str).await });
        let result = tokio::time::timeout(Duration::from_secs(1), handle).await;
        assert!(
            matches!(result, Ok(Ok(Some(_)))),
            "fs_spelling on a FIFO must promptly return without blocking, got {result:?}"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn stored_path_rejects_fifo_without_blocking() {
        let dir = tempfile::tempdir().expect("tempdir");
        let fifo = dir.path().join("direct.fifo");
        make_fifo(&fifo);
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let _ = tx.send(stored_path(&fifo));
        });
        assert_eq!(
            rx.recv_timeout(Duration::from_secs(1)),
            Ok(None),
            "stored_path on a FIFO must fail immediately without blocking"
        );
    }

    #[tokio::test]
    async fn canonical_dir_resolves_real_directory() {
        let dir = tempfile::tempdir().expect("tempdir");
        let sub = dir.path().join("MixedCaseDir");
        std::fs::create_dir(&sub).expect("create subdir");
        let expected = std::fs::canonicalize(&sub).expect("canonicalize subdir");
        let resolved = canonical_dir(&sub.to_string_lossy()).await;
        assert_eq!(resolved.as_deref(), Some(expected.to_string_lossy().as_ref()));

        // On case-insensitive filesystems (e.g. macOS APFS), querying a
        // different-case spelling must still return the stored directory name.
        let lower = dir.path().join("mixedcasedir");
        if lower.exists() {
            let resolved_lower = canonical_dir(&lower.to_string_lossy()).await;
            assert_eq!(resolved_lower.as_deref(), Some(expected.to_string_lossy().as_ref()));
        }
    }
}
