//! macOS: the content-addressed copy of the daemon executable (see
//! `host_exe.rs`).

use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, Once, OnceLock, PoisonError};

use sha2::{Digest, Sha256};

/// Overrides the copy root (tests).
const ROOT_ENV: &str = "CMUX_TUI_HOST_EXE_DIR";
/// The copy's file name: the multi-call binary dispatches on it.
const EXE_NAME: &str = "cmux-tui";
/// The slim host binary beside the daemon, and its copy's file name.
const SIBLING_NAME: &str = "cmux-tui-host";
const LOCK_NAME: &str = "in-use.lock";
/// The newest copies besides the current one that collection never
/// deletes, used or not.
const KEEP_UNUSED: usize = 2;
/// `clonefile(2)`: clone a symlink itself instead of its target (sys/clonefile.h).
const CLONE_NOFOLLOW: u32 = 0x0001;

/// The identity of a file whose SHA-256 was verified.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileKey {
    dev: u64,
    ino: u64,
    size: u64,
    mtime: (i64, i64),
    ctime: (i64, i64),
    mode: u32,
    uid: u32,
    nlink: u64,
}

#[derive(Debug, Clone)]
struct Installed {
    path: PathBuf,
    sha: String,
    key: FileKey,
}

static INSTALLED: Mutex<Option<Installed>> = Mutex::new(None);
/// An install failed: this daemon uses its own executable from then on
/// instead of hashing and copying again for every host.
static FAILED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// Copy directories this process already holds a shared lock on.
static LOCKED: Mutex<Vec<PathBuf>> = Mutex::new(Vec::new());
/// The build identity the slim sibling must report (`use_sibling_host`).
static SIBLING_IDENTITY: OnceLock<&'static str> = OnceLock::new();
/// The sibling failed (install or identity): this daemon does not try it
/// again and copies its own executable instead.
static SIBLING_REFUSED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// The holder's verified copy (`holder_copy`), checked again before each use.
static HOLDER: Mutex<Option<Installed>> = Mutex::new(None);

/// The verified copy of the standalone holder `source` under the host-exe
/// root, installed when missing; the source itself when there is no root.
/// `None` when the copy cannot be made or its `--version` is refused.
pub(super) fn holder_copy(source: &Path, accepts: &dyn Fn(&str) -> bool) -> Option<PathBuf> {
    let Some(root) = root() else {
        return super::holder_answers(source, accepts).then(|| source.to_path_buf());
    };
    let mut holder = HOLDER.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some(copy) = holder.as_ref()
        && file_key(&copy.path).ok() == Some(copy.key)
    {
        return Some(copy.path.clone());
    }
    *holder = None;
    let copy = match install(&root, source, super::HOLDER_NAME) {
        Ok(copy) => copy,
        Err(error) => {
            eprintln!(
                "cmux-tui: the terminal holder copy at {} is not usable: {error}",
                root.display()
            );
            return None;
        }
    };
    if !super::holder_answers(&copy.path, accepts) {
        eprintln!(
            "cmux-tui: {} does not answer as a terminal holder this daemon speaks",
            copy.path.display()
        );
        return None;
    }
    let path = copy.path.clone();
    *holder = Some(copy);
    Some(path)
}

pub(super) fn use_sibling_host(identity: &'static str) {
    let _ = SIBLING_IDENTITY.set(identity);
}

pub(super) fn terminal_host_executable() -> io::Result<PathBuf> {
    let source = crate::platform::self_exe_for_spawn()?;
    let Some(root) = root() else { return Ok(source) };
    if FAILED.load(Ordering::Acquire) {
        return Ok(source);
    }
    match verified_copy(&root, &source) {
        Ok(path) => Ok(path),
        Err(error) => {
            FAILED.store(true, Ordering::Release);
            static REPORTED: Once = Once::new();
            REPORTED.call_once(|| {
                eprintln!(
                    "cmux-tui: terminal hosts run from the app bundle; their copy at {} is not \
                     usable: {error}",
                    root.display()
                );
            });
            Ok(source)
        }
    }
}

pub(super) fn prepare_in_background() {
    static STARTED: Once = Once::new();
    STARTED.call_once(|| {
        let warm = || {
            let Ok(path) = terminal_host_executable() else { return };
            // The slim host's copy already ran once (its identity check).
            if crate::platform::self_exe_for_spawn().is_ok_and(|own| own == path)
                || path.file_name().is_some_and(|name| name == SIBLING_NAME)
            {
                return;
            }
            // A new file's first exec checks its code signature; a host
            // started after this one does not wait for that check.
            let _ = cmux_process::Command::new(&path)
                .arg0(EXE_NAME)
                .arg("--version")
                .stdin(cmux_process::Stdio::null())
                .stdout(cmux_process::Stdio::null())
                .stderr(cmux_process::Stdio::null())
                .status();
        };
        let _ = std::thread::Builder::new().name("cmux-host-exe".into()).spawn(warm);
    });
}

/// A spawn of `path` failed: stop using the copy for this daemon.
pub(super) fn copy_failed(path: &Path) {
    let mut installed = INSTALLED.lock().unwrap_or_else(PoisonError::into_inner);
    if installed.as_ref().is_some_and(|copy| copy.path == path) {
        *installed = None;
        FAILED.store(true, Ordering::Release);
    }
}

pub(super) fn hold_in_use_lock() {
    let (Some(root), Ok(exe)) = (root(), std::env::current_exe()) else { return };
    let Some(dir) = exe.parent() else { return };
    let runs_a_copy = exe.file_name().is_some_and(|name| name == EXE_NAME || name == SIBLING_NAME)
        && dir.parent().and_then(|parent| fs::canonicalize(parent).ok())
            == fs::canonicalize(&root).ok();
    if runs_a_copy {
        let _ = hold_shared_lock(dir);
    }
}

fn root() -> Option<PathBuf> {
    if let Some(root) = std::env::var_os(ROOT_ENV).filter(|value| !value.is_empty()) {
        return Some(PathBuf::from(root));
    }
    crate::platform::home_dir()
        .map(|home| home.join("Library/Application Support/cmux-tui/host-exe"))
}

/// The verified copy of `source` under `root`, installing it when needed.
fn verified_copy(root: &Path, source: &Path) -> io::Result<PathBuf> {
    let mut installed = INSTALLED.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some(current) = installed.as_mut() {
        let key = file_key(&current.path);
        if key.as_ref().ok() == Some(&current.key) {
            return Ok(current.path.clone());
        }
        if key.is_ok() && sha256_file(&current.path)? == current.sha {
            current.key = file_key(&current.path)?;
            return Ok(current.path.clone());
        }
        eprintln!(
            "cmux-tui: the terminal-host copy {} changed after it was verified; not using it",
            current.path.display()
        );
        *installed = None;
    }
    let fresh = match sibling_host(source) {
        Some((sibling, identity)) => {
            match install(root, &sibling, SIBLING_NAME)
                .and_then(|copy| check_identity(&copy.path, identity).map(|()| copy))
            {
                Ok(copy) => copy,
                Err(error) => {
                    SIBLING_REFUSED.store(true, Ordering::Release);
                    static REPORTED: Once = Once::new();
                    REPORTED.call_once(|| {
                        eprintln!(
                            "cmux-tui: terminal hosts run from a copy of cmux-tui, not {}: {error}",
                            sibling.display()
                        );
                    });
                    install(root, source, EXE_NAME)?
                }
            }
        }
        None => install(root, source, EXE_NAME)?,
    };
    let path = fresh.path.clone();
    *installed = Some(fresh);
    Ok(path)
}

/// The slim host beside `own` (the daemon's executable, symlinks resolved)
/// and the identity it must report, when the daemon enabled it, it was not
/// refused before, and it is a regular file.
fn sibling_host(own: &Path) -> Option<(PathBuf, &'static str)> {
    let identity = *SIBLING_IDENTITY.get()?;
    if SIBLING_REFUSED.load(Ordering::Acquire) {
        return None;
    }
    let sibling = fs::canonicalize(own).ok()?.parent()?.join(SIBLING_NAME);
    fs::symlink_metadata(&sibling)
        .is_ok_and(|meta| meta.file_type().is_file())
        .then_some((sibling, identity))
}

/// Run the slim host's verified copy with `--version`: it must be this
/// daemon's build. That first exec also pays its code-signature check before
/// a terminal waits on it.
fn check_identity(copy: &Path, identity: &str) -> io::Result<()> {
    let output = cmux_process::Command::new(copy)
        .arg0(SIBLING_NAME)
        .arg("--version")
        .stdin(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .output()?;
    let answer = String::from_utf8_lossy(&output.stdout);
    let expected = format!("{SIBLING_NAME} {identity}");
    if !output.status.success() || answer.trim_end() != expected {
        return Err(io::Error::other(format!(
            "it reports {:?}, not this daemon's build {expected:?}",
            answer.trim_end()
        )));
    }
    Ok(())
}

fn install(root: &Path, source: &Path, name: &str) -> io::Result<Installed> {
    let source = fs::canonicalize(source)?;
    create_root(root, crate::platform::home_dir().as_deref())?;
    ensure_private_dir(root)?;
    let sha = sha256_file(&source)?;
    // Not recursive: a root removed during the hash stays removed.
    let dir = root.join(&sha);
    ensure_private_dir(&dir)?;
    // Held for this daemon's life before the copy is checked, so a
    // concurrent collection never removes it under us.
    hold_shared_lock(&dir)?;
    let path = dir.join(name);
    let usable = fs::symlink_metadata(&path)
        .is_ok_and(|meta| meta.file_type().is_file() && meta.uid() == effective_uid());
    if !usable || sha256_file(&path)? != sha {
        // The rename replaces a wrong file; a missing one may be another
        // daemon's copy landing now, which the rename also tolerates.
        write_copy(&source, &dir, &path, name, &sha)?;
    }
    let key = file_key(&path)?;
    collect_unused(root, &sha);
    Ok(Installed { path, sha, key })
}

/// Clone (or copy) `source` to a private temporary file in `dir`, check its
/// hash, then rename it to `path`.
fn write_copy(source: &Path, dir: &Path, path: &Path, name: &str, sha: &str) -> io::Result<()> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let temporary = dir.join(format!(
        ".{name}.tmp-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let result = (|| {
        if clone_file(source, &temporary).is_err() {
            let mut from = File::open(source)?;
            let mut to = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o700)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&temporary)?;
            io::copy(&mut from, &mut to)?;
        }
        // A clone keeps the bundle's extended attributes. A quarantined copy
        // outside its approved bundle would stop at Gatekeeper on exec.
        drop_quarantine(&temporary);
        fs::set_permissions(&temporary, fs::Permissions::from_mode(0o500))?;
        File::open(&temporary)?.sync_all()?;
        if sha256_file(&temporary)? != sha {
            return Err(io::Error::other("the copied terminal-host executable has another hash"));
        }
        fs::rename(&temporary, path)?;
        // Directory sync is best effort (some network homes reject it).
        let _ = File::open(dir).and_then(|dir| dir.sync_all());
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

fn drop_quarantine(path: &Path) {
    let (Ok(path), Ok(name)) =
        (CString::new(path.as_os_str().as_bytes()), CString::new("com.apple.quarantine"))
    else {
        return;
    };
    // SAFETY: both arguments are NUL-terminated strings that outlive the call;
    // a missing attribute is not an error worth reporting.
    unsafe { libc::removexattr(path.as_ptr(), name.as_ptr(), libc::XATTR_NOFOLLOW) };
}

fn clone_file(source: &Path, destination: &Path) -> io::Result<()> {
    let source = CString::new(source.as_os_str().as_bytes())?;
    let destination = CString::new(destination.as_os_str().as_bytes())?;
    // SAFETY: both arguments are NUL-terminated paths that outlive the call.
    if unsafe { libc::clonefile(source.as_ptr(), destination.as_ptr(), CLONE_NOFOLLOW) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Make `root`'s missing folders (mode 0700), one `mkdir` at a time, below
/// the folder that must already exist: the user's home for a root inside
/// it, else the root's parent. That folder is never made. The fleet probe's
/// owners had their home under a temporary root that the harness removed
/// while the owner's background install hashed the executable; a recursive
/// `mkdir` made the whole removed tree again and the copy filled it. Now the
/// first `mkdir` under a removed folder fails (ENOENT) and the daemon runs
/// hosts from its own executable.
fn create_root(root: &Path, home: Option<&Path>) -> io::Result<()> {
    let anchor = match home.filter(|home| root.starts_with(home) && root != *home) {
        Some(home) => home,
        None => root.parent().filter(|parent| !parent.as_os_str().is_empty()).ok_or_else(|| {
            io::Error::other(format!("the host-exe root {} has no parent", root.display()))
        })?,
    };
    let below = root.strip_prefix(anchor).map_err(io::Error::other)?;
    let mut dir = anchor.to_path_buf();
    for component in below.components() {
        dir.push(component);
        match fs::DirBuilder::new().mode(0o700).create(&dir) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

/// Create `dir` (mode 0700) when missing, in a parent that must exist;
/// refuse a directory that is a symlink, owned by another user, or open to
/// group or others.
fn ensure_private_dir(dir: &Path) -> io::Result<()> {
    match fs::DirBuilder::new().mode(0o700).create(dir) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error),
    }
    let meta = fs::symlink_metadata(dir)?;
    if !meta.file_type().is_dir() || meta.uid() != effective_uid() || meta.mode() & 0o077 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("{} is not a private directory of this user", dir.display()),
        ));
    }
    Ok(())
}

fn effective_uid() -> u32 {
    // SAFETY: geteuid has no preconditions.
    unsafe { libc::geteuid() }
}

/// Take a shared lock on `dir`'s in-use lock for the rest of this process
/// (once per directory).
fn hold_shared_lock(dir: &Path) -> io::Result<()> {
    let mut locked = LOCKED.lock().unwrap_or_else(PoisonError::into_inner);
    if locked.iter().any(|held| held == dir) {
        return Ok(());
    }
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
        .open(dir.join(LOCK_NAME))?;
    // SAFETY: flock on a descriptor this function owns.
    if unsafe { libc::flock(std::os::fd::AsRawFd::as_raw_fd(&file), libc::LOCK_SH) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // The descriptor, and the lock, stay open until the process ends.
    std::mem::forget(file);
    locked.push(dir.to_path_buf());
    Ok(())
}

/// Delete the copies under `root` that no process uses (their in-use lock
/// is free), except `current` and the newest [`KEEP_UNUSED`].
fn collect_unused(root: &Path, current: &str) {
    let Ok(entries) = fs::read_dir(root) else { return };
    let mut unused = entries
        .filter_map(Result::ok)
        .filter(|entry| {
            let name = entry.file_name();
            name.len() == 64
                && name != current
                && name.to_str().is_some_and(|name| name.bytes().all(|b| b.is_ascii_hexdigit()))
        })
        .filter_map(|entry| {
            let meta = fs::symlink_metadata(entry.path()).ok()?;
            meta.file_type().is_dir().then(|| (meta.mtime(), entry.path()))
        })
        .collect::<Vec<_>>();
    unused.sort_by_key(|entry| std::cmp::Reverse(entry.0));
    for (_, dir) in unused.into_iter().skip(KEEP_UNUSED) {
        let Ok(lock) = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
            .open(dir.join(LOCK_NAME))
        else {
            continue;
        };
        remove_if_unused(&dir, lock);
    }
}

/// Deletes the copy `dir` when its in-use lock, opened as `lock`, is free.
fn remove_if_unused(dir: &Path, lock: File) {
    // SAFETY: flock on a descriptor this function owns.
    let free = unsafe {
        libc::flock(std::os::fd::AsRawFd::as_raw_fd(&lock), libc::LOCK_EX | libc::LOCK_NB)
    } == 0;
    if free {
        let _ = fs::remove_dir_all(dir);
        // Unlocked, not only closed: when the delete failed the lock file stays, and a child
        // another daemon thread started meanwhile keeps a copy of the open file until it execs.
        // SAFETY: flock on a descriptor this function owns.
        unsafe {
            libc::flock(std::os::fd::AsRawFd::as_raw_fd(&lock), libc::LOCK_UN);
        }
    }
}

fn file_key(path: &Path) -> io::Result<FileKey> {
    let meta = fs::symlink_metadata(path)?;
    if !meta.file_type().is_file() {
        return Err(io::Error::other("the terminal-host copy is not a regular file"));
    }
    Ok(FileKey {
        dev: meta.dev(),
        ino: meta.ino(),
        size: meta.size(),
        mtime: (meta.mtime(), meta.mtime_nsec()),
        ctime: (meta.ctime(), meta.ctime_nsec()),
        mode: meta.mode(),
        uid: meta.uid(),
        nlink: meta.nlink(),
    })
}

fn sha256_file(path: &Path) -> io::Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 1 << 20];
    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        if let Some(chunk) = buffer.get(..read) {
            hasher.update(chunk);
        }
    }
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let digest = hasher.finalize();
    let mut out = String::with_capacity(digest.len().saturating_mul(2));
    for byte in digest {
        out.push(HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0') as char);
        out.push(HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0') as char);
    }
    Ok(out)
}

#[cfg(test)]
#[path = "macos_tests.rs"]
mod tests;
