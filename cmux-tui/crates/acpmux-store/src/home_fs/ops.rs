use super::*;

/// `std::fs::create_dir(dir)`, made 0700 at most (`mode` as `DirBuilder::mode`, narrowed to the
/// owner's bits): one folder, its parent there already; an existing one is `AlreadyExists`.
pub fn create_dir(dir: impl AsRef<Path>, mode: u32) -> io::Result<()> {
    let dir = dir.as_ref();
    #[cfg(unix)]
    {
        unix::create_dir(dir, mode & 0o700)
    }
    #[cfg(windows)]
    {
        let _ = mode;
        held(dir)?;
        if dir.symlink_metadata().is_ok() {
            return Err(io::Error::from(io::ErrorKind::AlreadyExists));
        }
        crate::owner_only::create_dir_all(dir)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = mode;
        held(dir)?;
        std::fs::create_dir(dir)
    }
}

/// The name beside `path` for this process's temporary copy of it: `.<name>.tmp-<pid>`, the same
/// on every write (`dead_temps`: each new name is one more path fseventsd keeps).
pub(super) fn aside(path: &Path) -> io::Result<std::path::PathBuf> {
    let name = path.file_name().ok_or_else(|| io::Error::from(io::ErrorKind::InvalidInput))?;
    let mut tmp = std::ffi::OsString::from(".");
    tmp.push(name);
    tmp.push(format!(".tmp-{}", std::process::id()));
    Ok(path.with_file_name(tmp))
}

/// Makes `path`, which must not exist (`O_EXCL`), mode 0600 at most, then gives it `mode`
/// (`fchmod` on the open descriptor) before any byte goes in; on Windows owner-only. Removed
/// again if that fails.
fn create_private(path: &Path, mode: u32) -> io::Result<File> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let file = OpenOptions::new().write(true).create_new(true).mode(mode & 0o600).open(path)?;
        if let Err(error) = file.set_permissions(std::fs::Permissions::from_mode(mode)) {
            let _ = remove_file(path);
            return Err(error);
        }
        Ok(file)
    }
    #[cfg(windows)]
    {
        let _ = mode;
        held(path)?;
        crate::owner_only::create_new(path)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = mode;
        OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)
    }
}

/// Writes `bytes` to `file` (made at `path`): the first half, then the rest. A test fails the
/// write in between (`config::seams::on_mid_write`), as a full disk would.
fn fill(file: &mut File, path: &Path, bytes: &[u8]) -> io::Result<()> {
    use std::io::Write as _;
    let (first, rest) = bytes.split_at(bytes.len() / 2);
    file.write_all(first)?;
    #[cfg(test)]
    crate::config::seams::mid_write(path)?;
    let _ = path;
    file.write_all(rest)
}

/// Puts a file in place at `to` whole: made beside it new ([`create_private`], `mode`), filled by
/// `fill`, then renamed over `to`. On any error the temporary copy is removed and `to` is left as
/// it was.
pub(super) fn replace_with<T>(
    to: &Path,
    mode: u32,
    fill: impl FnOnce(&mut File, &Path) -> io::Result<T>,
) -> io::Result<T> {
    let tmp = aside(to)?;
    let done = {
        // This process's writers of the name take turns (`dead_temps::hold`). One a failed
        // removal left is this process's own: start anew.
        let _turn = crate::dead_temps::hold(&tmp);
        let _ = remove_file(&tmp);
        let done = create_private(&tmp, mode).and_then(|mut file| {
            fill(&mut file, &tmp).and_then(|value| {
                drop(file);
                rename(&tmp, to).map(|()| value)
            })
        });
        if done.is_err() {
            let _ = remove_file(&tmp);
        }
        done
    };
    if let (Some(dir), Some(name)) = (to.parent(), to.file_name()) {
        crate::dead_temps::remove(dir, &format!(".{}.tmp-", name.to_string_lossy()));
    }
    done
}

/// The mode a rewritten file keeps: an existing file's, narrowed to the owner's bits; a new
/// file's 0600.
fn rewritten_mode(path: &Path) -> u32 {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        path.symlink_metadata()
            .ok()
            .filter(|meta| meta.is_file())
            .map_or(0o600, |meta| meta.permissions().mode() & 0o700)
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        0o600
    }
}

/// `std::fs::write(path, contents)`, made whole: a new copy beside it (0600, or an existing
/// file's mode narrowed to the owner's bits) filled, then renamed over it. A failed write leaves
/// `path` as it was and no copy behind.
pub fn write(path: impl AsRef<Path>, contents: impl AsRef<[u8]>) -> io::Result<()> {
    let path = path.as_ref();
    replace_with(path, rewritten_mode(path), |file, tmp| fill(file, tmp, contents.as_ref()))
}

/// [`write`], made durable: the copy is synced before its rename and the folder after it. The
/// copy's name is the file's and this process's (`.<name>.tmp-<pid>`), the same on every write,
/// where a random name (`tempfile::NamedTempFile`) is one more path fseventsd keeps per write
/// (`dead_temps`).
pub fn write_durable(path: impl AsRef<Path>, contents: impl AsRef<[u8]>) -> io::Result<()> {
    let path = path.as_ref();
    replace_with(path, rewritten_mode(path), |file, tmp| {
        fill(file, tmp, contents.as_ref())?;
        file.sync_all()
    })?;
    match path.parent() {
        Some(dir) if !dir.as_os_str().is_empty() => sync_dir(dir),
        _ => Ok(()),
    }
}

/// `std::fs::File::create(path)`: made 0600 (an existing file narrowed to the owner's bits on
/// the open descriptor) before it is cut to nothing and handed back to be written.
pub fn create_file(path: impl AsRef<Path>) -> io::Result<File> {
    open_private(path.as_ref(), true)
}

/// Opens `path` to write, made 0600 when new; an existing file is narrowed to the owner's bits
/// (`fchmod` on the open descriptor) before anything is written. `truncate`: cut to nothing,
/// after the narrowing. On Windows a new file is made owner-only.
pub(super) fn open_private(path: &Path, truncate: bool) -> io::Result<File> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let file = OpenOptions::new().write(true).create(true).mode(0o600).open(path)?;
        let mode = file.metadata()?.permissions().mode();
        if mode & 0o077 != 0 {
            file.set_permissions(std::fs::Permissions::from_mode(mode & 0o700))?;
        }
        if truncate {
            file.set_len(0)?;
        }
        Ok(file)
    }
    #[cfg(windows)]
    {
        held(path)?;
        let file = crate::owner_only::open_rw(path)?;
        if truncate {
            file.set_len(0)?;
        }
        Ok(file)
    }
    #[cfg(not(any(unix, windows)))]
    {
        OpenOptions::new().write(true).create(true).truncate(truncate).mode(0o600).open(path)
    }
}

/// `std::fs::copy(from, to)`: `to` replaced whole by a new copy of `from`'s bytes with `from`'s
/// permissions ([`replace_with`]: made 0600 at most, given `from`'s mode before any byte goes
/// in); the bytes copied. A failed copy leaves `to` as it was and no partial copy behind.
pub fn copy(from: impl AsRef<Path>, to: impl AsRef<Path>) -> io::Result<u64> {
    cow::copy(from.as_ref(), to.as_ref())
}

/// `std::fs::set_permissions(path, permissions)`.
pub fn set_permissions(
    path: impl AsRef<Path>,
    permissions: std::fs::Permissions,
) -> io::Result<()> {
    let path = path.as_ref();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        unix::set_mode(path, permissions.mode())
    }
    #[cfg(not(unix))]
    {
        held(path)?;
        std::fs::set_permissions(path, permissions)
    }
}

/// `std::os::unix::fs::symlink(original, link)`: `link` made (`symlinkat`) naming `original` as
/// it is written. A symlink's own mode is never read (opening it reads its target's), so it
/// shows no bytes of its own.
#[cfg(unix)]
pub fn symlink(original: impl AsRef<Path>, link: impl AsRef<Path>) -> io::Result<()> {
    unix::symlink(original.as_ref(), link.as_ref())
}

/// Syncs the folder `dir` itself (a rename in it is durable once it is synced).
pub fn sync_dir(dir: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        OpenOptions::new()
            .read(true)
            .mode(0o600)
            .custom_flags(libc::O_DIRECTORY)
            .open(dir)?
            .sync_all()
    }
    #[cfg(not(unix))]
    {
        let _ = dir;
        Ok(())
    }
}

/// Called once a file's temporary copy is written and synced, before it is renamed over the
/// file: a test may end the process there (`config::seams::on_before_rename`).
pub fn before_rename(path: &Path) {
    #[cfg(test)]
    crate::config::seams::before_rename(path);
    let _ = path;
}

/// Writes `bytes` as `path` (0600) whole: a new temporary copy beside it (`path` with the
/// extension `tmp-<pid>`), synced, then renamed over it, then the folder synced; the folder and
/// any missing parent are made owner-only first ([`private_dir`]). The chat index's own files
/// (`cmux_chat_index::write_json_private` writes the same, by path).
pub fn write_json_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    use std::io::Write as _;
    let dir = path.parent().ok_or_else(|| io::Error::other("no parent folder"))?;
    private_dir(dir)?;
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    // This process's writers of the name take turns, as `config::write_atomic`'s, which names
    // its copy the same (`dead_temps::hold`).
    let turn = crate::dead_temps::hold(&tmp);
    // A file a crashed process left under a reused pid keeps its mode: start anew.
    let _ = remove_file(&tmp);
    let written = (|| {
        let mut file = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        before_rename(path);
        rename(&tmp, path)
    })();
    if written.is_err() {
        let _ = remove_file(&tmp);
    }
    drop(turn);
    crate::dead_temps::remove_beside(path);
    written?;
    let _ = sync_dir(dir);
    Ok(())
}

/// The chat index's own files (its cache, its recorded roots, the chat text): [`write_json_private`]
/// on every platform, a synced temporary copy renamed over the file (off Unix by path, the home
/// checked again before each step).
pub fn write_index_file(path: &Path, bytes: &[u8]) -> io::Result<()> {
    write_json_private(path, bytes)
}
