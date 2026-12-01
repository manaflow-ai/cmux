//! Configuration: `$ACPMUX_HOME/config.json`, agent registry, store mode.

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::io::Read;
use std::path::{Path, PathBuf};

static HOME_OVERRIDE: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

pub const V2_SURFACES: [&str; 5] = ["books", "list", "chat", "peers", "start"];

/// Opt-in v2 surfaces; older daemons ignore unknown names.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(transparent)]
pub struct V2Surfaces(pub Vec<String>);

impl V2Surfaces {
    pub fn enabled(&self) -> BTreeSet<&str> {
        let mut known = BTreeSet::new();
        for name in &self.0 {
            if V2_SURFACES.contains(&name.as_str()) {
                known.insert(name.as_str());
            } else {
                log_unknown_surface(name);
            }
        }
        if known.contains("chat") || known.contains("start") {
            known.insert("books");
        }
        known
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

fn log_unknown_surface(name: &str) {
    static SEEN: std::sync::OnceLock<std::sync::Mutex<HashSet<String>>> =
        std::sync::OnceLock::new();
    let seen = SEEN.get_or_init(|| std::sync::Mutex::new(HashSet::new()));
    if let Ok(mut names) = seen.lock()
        && names.insert(name.to_owned())
    {
        tracing::warn!(surface = name, "ignoring unknown acpmux.v2 surface");
    }
}

/// State dir below `ACPMUX_HOME`, for a `CMUX_TAG` build's own daemon. Set before `home()`.
pub fn set_home_override(path: PathBuf) {
    let _ = HOME_OVERRIDE.set(path);
}

pub fn home() -> PathBuf {
    if let Ok(v) = std::env::var("ACPMUX_HOME") {
        return PathBuf::from(v);
    }
    if let Some(path) = HOME_OVERRIDE.get() {
        return path.clone();
    }
    default_home()
}

/// Task panics left two `daemon.log` lines (2026-10-14 sort panic); cmux-next ships these to Sentry.
pub fn panic_log_path() -> std::path::PathBuf {
    home().join("panics.jsonl")
}

/// No ACPMUX_HOME or override: the person's own home (hands run their own).
pub fn default_home() -> PathBuf {
    resolve_supervised_home(&dirs::home_dir().unwrap_or_else(|| PathBuf::from(".")))
}

/// `<account_home>/.acpmux`, resolved when it links to the person's supervised home
/// (`.acpmux-supervised/<name>`): O_NOFOLLOW and the consent check need the real path.
/// Other links stay unresolved and refused.
pub fn resolve_supervised_home(account_home: &Path) -> PathBuf {
    let link = default_home_in(account_home);
    let is_link = |p: &Path| std::fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_symlink());
    if !is_link(&link) {
        return link;
    }
    let supervised = account_home.join(".acpmux-supervised");
    if is_link(&supervised) {
        return link;
    }
    let (Ok(real), Ok(account)) =
        (std::fs::canonicalize(&link), std::fs::canonicalize(account_home))
    else {
        return link;
    };
    if real.parent() == Some(account.join(".acpmux-supervised").as_path()) && real.is_dir() {
        real
    } else {
        link
    }
}

/// [`default_home`] for the OS account whose home folder is `account_home`.
pub fn default_home_in(account_home: &Path) -> PathBuf {
    account_home.join(".acpmux")
}

/// `None` if a command may start a daemon in `home`, else why not. Lock and socket
/// always come from one home:
/// - A missing home is made only if default or this build's ([`set_home_override`]);
///   else it's likely a removed test folder, and remaking it ran a second daemon
///   (cosmic-gray, 2026-10-29).
/// - `ACPMUX_SOCKET` pairs only with explicit `ACPMUX_HOME` (`AcpmuxEnvironment.swift`)
///   or `own_socket`; another socket is another home's daemon, whose lock we'd wait on.
pub(crate) fn autostart_refusal(
    home: &Path,
    explicit_home: bool,
    configured_socket: Option<&Path>,
    own_socket: &Path,
) -> Option<String> {
    let built_in =
        home == default_home() || HOME_OVERRIDE.get().is_some_and(|own| own.as_path() == home);
    if !built_in && std::fs::symlink_metadata(home).is_err() {
        return Some(format!(
            "the acpmux home {} does not exist, and acpmux never creates a missing ACPMUX_HOME to start a daemon there (a removed test folder looks the same); create it, or unset ACPMUX_HOME",
            home.display()
        ));
    }
    match configured_socket {
        Some(socket) if !explicit_home && socket != own_socket => Some(format!(
            "no acpmux daemon answers at {} (ACPMUX_SOCKET), and it is not the socket of this command's home {} ({}): acpmux starts a daemon only where its lock and socket share one home; set ACPMUX_HOME to that daemon's home, or unset ACPMUX_SOCKET",
            socket.display(),
            home.display(),
            own_socket.display()
        )),
        _ => None,
    }
}

/// Set once this daemon's home is gone (`daemon/home_watch.rs`); never cleared.
// 0 present, 1 home/lock lost, 2 socket only: writes fenced, but shutdown may end unadopted hosts.
static HOME_LOST: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);

/// Home removed/replaced: never write under the path again; it may be another daemon's.
pub(crate) fn mark_home_lost() {
    HOME_LOST.store(1, std::sync::atomic::Ordering::SeqCst);
}

/// Socket-only loss: writes fenced, but shutdown may clean unadopted hosts.
pub(crate) fn mark_socket_lost() {
    let _ = HOME_LOST.compare_exchange(
        0,
        2,
        std::sync::atomic::Ordering::SeqCst,
        std::sync::atomic::Ordering::SeqCst,
    );
}

/// Any loss, incl. a pending identity change.
pub(crate) fn home_lost() -> bool {
    HOME_LOST.load(std::sync::atomic::Ordering::SeqCst) != 0
}

/// Home or lock lost; a socket-only loss still allows host cleanup.
pub(crate) fn home_path_lost() -> bool {
    HOME_LOST.load(std::sync::atomic::Ordering::SeqCst) == 1
}

/// Locked home's dev/inode (`daemon.rs`).
static HELD_HOME: std::sync::OnceLock<(u64, u64)> = std::sync::OnceLock::new();

/// The device and inode of `path` itself (never a link's target).
#[cfg(unix)]
fn folder_identity(path: &Path) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    std::fs::symlink_metadata(path).ok().map(|m| (m.dev(), m.ino()))
}

/// Windows: volume + file index, unfollowed.
#[cfg(windows)]
fn folder_identity(path: &Path) -> Option<(u64, u64)> {
    crate::owner_only::file_id(path).ok()
}

#[cfg(not(any(unix, windows)))]
fn folder_identity(_path: &Path) -> Option<(u64, u64)> {
    None
}

/// Records the locked [`home`]. CLI commands skip it: no identity check.
pub fn hold_home() {
    let home = home();
    if let Some(identity) = folder_identity(&home) {
        let _ = HELD_HOME.set(identity);
    }
    if let Ok(Some(dir)) = crate::artifacts_fs::Dir::open(&home, Path::new("")) {
        let _ = HELD_HOME_DIR.set(dir);
    }
}

/// The held home ([`hold_home`]) as the open folder, not its path.
static HELD_HOME_DIR: std::sync::OnceLock<crate::artifacts_fs::Dir> = std::sync::OnceLock::new();

/// Held home's folder and `path` under it: writes via it ([`crate::artifacts_fs::Dir::write`])
/// close [`refuse_lost_home`]'s by-path race. `None` (CLI, path outside): by path.
pub(crate) fn held_home_dir(path: &Path) -> Option<(&'static crate::artifacts_fs::Dir, PathBuf)> {
    let dir = HELD_HOME_DIR.get()?;
    let relative = path.strip_prefix(home()).ok()?;
    Some((dir, relative.to_path_buf()))
}

/// Held home gone or replaced, read from the folder, not the home watch.
fn held_home_replaced(home: &Path) -> bool {
    HELD_HOME.get().is_some_and(|held| folder_identity(home) != Some(*held))
}

/// Refuses a lost home: marked, or no longer the held folder (then marked).
/// All home writes pass here: none lands in a replacement or remakes a removed home.
/// A swap after the check remains (POSIX has no write-if-same-folder).
pub(crate) fn refuse_lost_home(path: &Path) -> Result<()> {
    let home = home();
    if !path.starts_with(&home) {
        return Ok(());
    }
    if !home_path_lost() && held_home_replaced(&home) {
        mark_home_lost();
    }
    let checked = if home_lost() {
        Err(anyhow::anyhow!(
            "the acpmux home {} is gone; {} is not written",
            home.display(),
            path.display()
        ))
    } else {
        Ok(())
    };
    #[cfg(test)]
    seams::checked(path, checked.is_ok());
    checked
}

/// Test seams for `lost_home_race_tests.rs`: each pauses a writer at one point so the test, not
/// the clock, orders the race. Hooks are `thread_local!`, set by an `on_*` guard: never cross tests.
#[cfg(test)]
pub(crate) mod seams {
    use std::cell::RefCell;
    use std::path::Path;
    use std::rc::Rc;

    type Checked = Rc<dyn Fn(&Path, bool)>;
    type BeforeRename = Rc<dyn Fn(&Path)>;
    type MidWrite = Rc<dyn Fn(&Path) -> std::io::Result<()>>;

    thread_local! {
        static CHECKED: RefCell<Option<Checked>> = const { RefCell::new(None) };
        static BEFORE_RENAME: RefCell<Option<BeforeRename>> = const { RefCell::new(None) };
        static MID_WRITE: RefCell<Option<MidWrite>> = const { RefCell::new(None) };
    }

    /// `hook(path, passed)` runs on this thread after each home check, before its write.
    pub(crate) fn on_checked(hook: impl Fn(&Path, bool) + 'static) -> Guard {
        CHECKED.with(|slot| *slot.borrow_mut() = Some(Rc::new(hook)));
        Guard(Which::Checked)
    }

    /// `hook(path)` runs on this thread after the temp copy syncs, before rename.
    pub(crate) fn on_before_rename(hook: impl Fn(&Path) + 'static) -> Guard {
        BEFORE_RENAME.with(|slot| *slot.borrow_mut() = Some(Rc::new(hook)));
        Guard(Which::BeforeRename)
    }

    /// `hook(path)` runs mid-`home_fs` write; its error fails the write like a full disk.
    pub(crate) fn on_mid_write(hook: impl Fn(&Path) -> std::io::Result<()> + 'static) -> Guard {
        MID_WRITE.with(|slot| *slot.borrow_mut() = Some(Rc::new(hook)));
        Guard(Which::MidWrite)
    }

    pub(crate) fn mid_write(path: &Path) -> std::io::Result<()> {
        match MID_WRITE.with(|slot| slot.borrow().clone()) {
            Some(hook) => hook(path),
            None => Ok(()),
        }
    }

    pub(crate) fn checked(path: &Path, passed: bool) {
        // Cloned out first: the hook may block, or check again, with the slot free.
        if let Some(hook) = CHECKED.with(|slot| slot.borrow().clone()) {
            hook(path, passed);
        }
    }

    pub(crate) fn before_rename(path: &Path) {
        if let Some(hook) = BEFORE_RENAME.with(|slot| slot.borrow().clone()) {
            hook(path);
        }
    }

    enum Which {
        Checked,
        BeforeRename,
        MidWrite,
    }

    /// Takes its hook off this thread when dropped.
    #[must_use = "the hook is taken off when the guard drops"]
    pub(crate) struct Guard(Which);

    impl Drop for Guard {
        fn drop(&mut self) {
            match self.0 {
                Which::Checked => drop(CHECKED.with(|slot| slot.borrow_mut().take())),
                Which::BeforeRename => drop(BEFORE_RENAME.with(|slot| slot.borrow_mut().take())),
                Which::MidWrite => drop(MID_WRITE.with(|slot| slot.borrow_mut().take())),
            }
        }
    }
}

/// Makes a state dir owner-only (old builds' too), refusing links and others' dirs first.
#[cfg(unix)]
pub(crate) fn private_state_dir(dir: &Path) -> Result<()> {
    use std::os::unix::fs::MetadataExt;

    refuse_lost_home(dir)?;
    validate_private_state_ancestors(dir)?;
    // Via the held folder (`home_fs`), not by path.
    crate::home_fs::create_dir_all(dir, 0o700)?;
    validate_private_state_ancestors(dir)?;
    let opened = crate::home_fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(dir)
        .with_context(|| format!("open private state directory {}", dir.display()))?;
    validate_private_state_dir(&opened, dir)?;
    let metadata = opened.metadata()?;
    let reopened = crate::home_fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(dir)
        .with_context(|| format!("reopen private state directory {}", dir.display()))?;
    let again = reopened.metadata()?;
    anyhow::ensure!(
        metadata.dev() == again.dev() && metadata.ino() == again.ino(),
        "{} changed while its private permissions were checked",
        dir.display()
    );
    Ok(())
}

/// Checks the open folder, so no ancestor re-walk per child.
#[cfg(unix)]
pub(crate) fn validate_private_state_dir(opened: &std::fs::File, dir: &Path) -> Result<()> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    let metadata = opened.metadata()?;
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    anyhow::ensure!(
        metadata.is_dir() && metadata.uid() == uid,
        "{} is not a state directory owned by this user",
        dir.display()
    );
    anyhow::ensure!(
        metadata.mode() & 0o022 == 0,
        "{}",
        writable_refusal(dir, metadata.mode(), "700")
    );
    refuse_extended_acl(opened, dir)?;
    if metadata.mode() & 0o077 != 0 {
        opened
            .set_permissions(std::fs::Permissions::from_mode(0o700))
            .with_context(|| format!("make {} owner-only", dir.display()))?;
    }
    Ok(())
}

/// Refusal + `chmod` fix (`owner_only`) for a path others may write. Not narrowed: it may
/// be tampered with; acpmux never makes one (a umask-002 `mkdir` did).
#[cfg(unix)]
fn writable_refusal(path: &Path, mode: u32, owner_only: &str) -> String {
    let text = path.display().to_string();
    let plain = !text.is_empty()
        && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"/._-+,:@%".contains(&b));
    let word = if plain { text } else { format!("'{}'", text.replace('\'', r"'\''")) };
    format!(
        "{} is writable by another user (mode {:o}): check that nothing in it was changed, then make it owner-only with `chmod {owner_only} {word}`",
        path.display(),
        mode & 0o777
    )
}

/// Every namespace owner above an acpmux state directory must be this user or root
/// ([`state_ancestor`]), and no other account may replace a child. A root/current-user
/// sticky temporary directory is safe: another account cannot rename this user's entry.
#[cfg(unix)]
pub(crate) fn validate_private_state_ancestors(dir: &Path) -> Result<()> {
    use std::os::unix::fs::MetadataExt;

    #[cfg(test)]
    startup_seams::ancestor_check(dir);
    let uid = unsafe { libc::getuid() };
    let check = |path: &Path, metadata: &std::fs::Metadata| -> Result<()> {
        anyhow::ensure!(
            state_ancestor::owner_trusted(uid, metadata.uid(), metadata.mode()),
            "{} is a state path ancestor owned by another user",
            path.display()
        );
        if metadata.file_type().is_dir() && metadata.mode() & 0o022 != 0 {
            anyhow::ensure!(
                metadata.mode() & 0o1000 != 0,
                "{} is a non-sticky writable ancestor of the state directory",
                path.display()
            );
        }
        if metadata.file_type().is_dir() {
            use std::os::unix::fs::OpenOptionsExt;
            let opened = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
                .open(path)?;
            refuse_writable_extended_acl(&opened, path)?;
        }
        Ok(())
    };

    let mut existing = dir.parent().unwrap_or_else(|| Path::new("/"));
    while std::fs::symlink_metadata(existing).is_err() {
        let Some(parent) = existing.parent() else { break };
        existing = parent;
    }
    for path in existing.ancestors() {
        check(path, &std::fs::symlink_metadata(path)?)?;
    }
    let canonical = std::fs::canonicalize(existing)
        .with_context(|| format!("resolve state path ancestor {}", existing.display()))?;
    for path in canonical.ancestors() {
        check(path, &std::fs::symlink_metadata(path)?)?;
    }
    Ok(())
}

/// Opens without final-link follow, checks owner/type, narrows to 0600.
#[cfg(unix)]
pub(crate) fn private_state_file(path: &Path) -> Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;

    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))?;
    validate_private_state_file(&file, path)?;
    Ok(file)
}

#[cfg(unix)]
pub(crate) fn validate_private_state_file(file: &std::fs::File, path: &Path) -> Result<()> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    let metadata = file.metadata()?;
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    anyhow::ensure!(
        metadata.is_file() && metadata.uid() == uid,
        "{} is not a state file owned by this user",
        path.display()
    );
    anyhow::ensure!(
        metadata.mode() & 0o022 == 0,
        "{}",
        writable_refusal(path, metadata.mode(), "600")
    );
    if !acl_checked(&metadata) {
        refuse_extended_acl(file, path)?;
        if metadata.mode() & 0o077 == 0 {
            remember_acl_checked(&metadata);
        }
    }
    if metadata.mode() & 0o077 != 0 {
        file.set_permissions(std::fs::Permissions::from_mode(0o600))
            .with_context(|| format!("make {} owner-only", path.display()))?;
    }
    Ok(())
}

/// ACL-checked files by (file, `ctime`): a reread is checked once; ACL/mode/owner moves `ctime`.
/// Owner and mode still check each open. 2026-11-18, Leo's daemon: a tenth of an attach's
/// reads were `acl_get_fd_np` (`store/segment_starts.rs`).
#[cfg(unix)]
type AclKey = (u64, u64);

#[cfg(unix)]
static ACL_CHECKED: std::sync::Mutex<Option<std::collections::HashMap<AclKey, (i64, i64)>>> =
    std::sync::Mutex::new(None);

/// The most files remembered; past it the memo starts over.
#[cfg(unix)]
const ACL_CHECKED_MAX: usize = 65_536;

#[cfg(unix)]
fn acl_checked(metadata: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    let memo = ACL_CHECKED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    memo.as_ref()
        .and_then(|memo| memo.get(&(metadata.dev(), metadata.ino())))
        .is_some_and(|&changed| changed == (metadata.ctime(), metadata.ctime_nsec()))
}

#[cfg(unix)]
fn remember_acl_checked(metadata: &std::fs::Metadata) {
    use std::os::unix::fs::MetadataExt;
    let mut memo = ACL_CHECKED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let memo = memo.get_or_insert_with(Default::default);
    if memo.len() >= ACL_CHECKED_MAX {
        memo.clear();
    }
    memo.insert((metadata.dev(), metadata.ino()), (metadata.ctime(), metadata.ctime_nsec()));
}

/// Owner-only rw, final link unfollowed (daemon.lock).
#[cfg(unix)]
pub(crate) fn private_state_rw(path: &Path) -> Result<std::fs::File> {
    refuse_lost_home(path)?;

    let file = crate::home_fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))?;
    validate_private_state_file(&file, path)?;
    Ok(file)
}

/// Creates only (`AlreadyExists` marks an existing incident archive); owner-only, no link follow.
#[cfg(unix)]
pub(crate) fn private_state_create_new(path: &Path) -> Result<std::fs::File> {
    refuse_lost_home(path)?;

    let file = crate::home_fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("create private state file {}", path.display()))?;
    validate_private_state_file(&file, path)?;
    Ok(file)
}

/// Owner-only append, final link unfollowed (daemon.log).
#[cfg(unix)]
pub(crate) fn private_state_append(path: &Path) -> Result<std::fs::File> {
    refuse_lost_home(path)?;

    let file = crate::home_fs::OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open private state file {}", path.display()))?;
    validate_private_state_file(&file, path)?;
    Ok(file)
}

/// macOS chmod keeps ACLs; refuse, not delete, them: another account may have changed the bytes.
#[cfg(target_os = "macos")]
fn refuse_extended_acl(file: &std::fs::File, path: &Path) -> Result<()> {
    use std::os::fd::AsRawFd;

    type Acl = *mut core::ffi::c_void;
    const ACL_TYPE_EXTENDED: libc::c_int = 0x0000_0100;
    unsafe extern "C" {
        fn acl_get_fd_np(fd: libc::c_int, acl_type: libc::c_int) -> Acl;
        fn acl_free(object: *mut core::ffi::c_void) -> libc::c_int;
    }

    // SAFETY: the descriptor is live; the returned ACL is released below.
    let acl = unsafe { acl_get_fd_np(file.as_raw_fd(), ACL_TYPE_EXTENDED) };
    if acl.is_null() {
        let error = std::io::Error::last_os_error();
        // macOS reports ENOENT when the object has no extended ACL.
        return if error.raw_os_error() == Some(libc::ENOENT) { Ok(()) } else { Err(error.into()) };
    }
    // SAFETY: `acl` came from acl_get_fd_np and is released exactly once.
    unsafe { acl_free(acl) };
    anyhow::bail!("{} has an extended ACL", path.display())
}

#[cfg(target_os = "macos")]
fn refuse_writable_extended_acl(file: &std::fs::File, path: &Path) -> Result<()> {
    use std::ffi::CStr;
    use std::os::fd::AsRawFd;

    type Acl = *mut core::ffi::c_void;
    const ACL_TYPE_EXTENDED: libc::c_int = 0x0000_0100;
    unsafe extern "C" {
        fn acl_get_fd_np(fd: libc::c_int, acl_type: libc::c_int) -> Acl;
        fn acl_to_text(acl: Acl, len: *mut libc::ssize_t) -> *mut libc::c_char;
        fn acl_free(object: *mut core::ffi::c_void) -> libc::c_int;
    }

    let acl = unsafe { acl_get_fd_np(file.as_raw_fd(), ACL_TYPE_EXTENDED) };
    if acl.is_null() {
        let error = std::io::Error::last_os_error();
        return if error.raw_os_error() == Some(libc::ENOENT) { Ok(()) } else { Err(error.into()) };
    }
    let mut len = 0;
    let text = unsafe { acl_to_text(acl, &mut len) };
    if text.is_null() {
        unsafe { acl_free(acl) };
        return Err(std::io::Error::last_os_error().into());
    }
    let rendered = unsafe { CStr::from_ptr(text) }.to_string_lossy().to_ascii_lowercase();
    unsafe {
        acl_free(text.cast());
        acl_free(acl);
    }
    let token = |line: &str, wanted: &str| {
        line.split(|c: char| c == ':' || c == ',' || c.is_ascii_whitespace())
            .any(|part| part == wanted)
    };
    let change = [
        "write",
        "append",
        "add_file",
        "add_subdirectory",
        "delete",
        "delete_child",
        "writeattr",
        "writeextattr",
        "writesecurity",
        "chown",
    ];
    let writable = rendered
        .lines()
        .any(|line| token(line, "allow") && change.iter().any(|right| token(line, right)));
    anyhow::ensure!(!writable, "{} has a writable extended ACL", path.display());
    Ok(())
}

#[cfg(all(unix, not(target_os = "macos")))]
fn refuse_writable_extended_acl(_file: &std::fs::File, _path: &Path) -> Result<()> {
    Ok(())
}

#[cfg(all(unix, not(target_os = "macos")))]
fn refuse_extended_acl(_file: &std::fs::File, _path: &Path) -> Result<()> {
    Ok(())
}

/// Windows: owner-only DACL on dir and children, old ones too.
#[cfg(windows)]
pub(crate) fn private_state_dir(dir: &Path) -> Result<()> {
    crate::owner_only::private_dir(dir)?;
    Ok(())
}

#[cfg(windows)]
pub(crate) fn private_state_file(path: &Path) -> Result<std::fs::File> {
    Ok(crate::owner_only::open_read(path)?)
}

#[cfg(windows)]
pub(crate) fn private_state_rw(path: &Path) -> Result<std::fs::File> {
    Ok(crate::owner_only::open_rw(path)?)
}

#[cfg(windows)]
pub(crate) fn private_state_create_new(path: &Path) -> Result<std::fs::File> {
    Ok(crate::owner_only::create_new(path)?)
}

#[cfg(windows)]
pub(crate) fn private_state_append(path: &Path) -> Result<std::fs::File> {
    Ok(crate::owner_only::open_append(path)?)
}

/// Shared rule (cmux-agent-pane-policy `environment::socket_path`): `ACPMUX_SOCKET`, else
/// `<home>/acpmux.sock`; past the socket limit, a short derived path in a private /tmp dir.
#[cfg(unix)]
pub fn socket_path() -> PathBuf {
    let configured = std::env::var("ACPMUX_SOCKET").ok().filter(|v| !v.is_empty());
    socket_path_for(&home(), configured.as_deref())
}

/// [`socket_path`] for a managed unit's home and configured path.
#[cfg(unix)]
pub(crate) fn socket_path_for(home: &Path, configured: Option<&str>) -> PathBuf {
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    let cwd = std::env::current_dir().ok();
    let (configured, home) = socket_inputs(configured, home, cwd.as_deref());
    let resolved = PathBuf::from(cmux_agent_pane_policy::environment::socket_path(
        configured.as_deref(),
        &home,
        uid,
    ));
    // Untrusted shared dir: bind the long path and fail clearly.
    let dir = PathBuf::from(format!("/tmp/acpmux-{uid}"));
    if resolved.parent() == Some(dir.as_path()) && !private_dir(&dir, uid) {
        return absolute(configured.map(PathBuf::from).unwrap_or_else(|| home.join("acpmux.sock")));
    }
    absolute(resolved)
}

/// The configured socket and the home [`socket_path`] derives the socket from.
#[cfg(unix)]
fn socket_inputs(
    configured: Option<&str>,
    home: &Path,
    cwd: Option<&Path>,
) -> (Option<String>, PathBuf) {
    // Absolute, as `daemon/login_placement.rs` `daemon_env` sends: same alias.
    let absolute = |p: &Path| match cwd {
        Some(cwd) if p.is_relative() => cwd.join(p),
        _ => p.to_path_buf(),
    };
    let configured = configured.map(|c| absolute(Path::new(c)).to_string_lossy().into_owned());
    (configured, absolute(home))
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod autostart_pair_tests {
    use super::*;

    /// Only the default home is remade.
    #[test]
    fn only_the_default_home_is_created_for_a_start() {
        let dir = tempfile::tempdir().unwrap();
        let gone = dir.path().join("removed-test-home");
        let own = gone.join("acpmux.sock");
        let why = autostart_refusal(&gone, true, None, &own).expect("a missing home is refused");
        assert!(why.contains("does not exist"), "{why}");
        assert!(!gone.exists());
        let default = default_home();
        let own = default.join("acpmux.sock");
        assert_eq!(autostart_refusal(&default, false, None, &own), None);
        assert_eq!(autostart_refusal(dir.path(), true, None, &dir.path().join("s.sock")), None);
    }

    /// Chief's socket without a home must not take `~/.acpmux`'s lock.
    #[test]
    fn a_socket_pairs_only_with_an_explicit_home_or_its_own() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        let own = home.join("acpmux.sock");
        // Another home's socket, as the Chief's would be.
        let elsewhere = tempfile::tempdir().unwrap();
        let chief_socket = elsewhere.path().join("acpmux.sock");
        let chief = chief_socket.as_path();
        let why = autostart_refusal(home, false, Some(chief), &own).expect("unpaired");
        assert!(why.contains(&chief.display().to_string()), "{why}");
        assert!(why.contains(&own.display().to_string()), "{why}");
        assert_eq!(autostart_refusal(home, true, Some(chief), &own), None);
        assert_eq!(autostart_refusal(home, false, Some(&own), &own), None);
        assert_eq!(autostart_refusal(home, false, None, &own), None);
    }
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod socket_input_tests {
    use super::*;

    /// Daemons get absolute paths (`daemon_env`); relative ones must yield the same alias or the command waits.
    #[test]
    fn a_long_relative_home_or_socket_uses_the_same_socket_alias() {
        let cwd = Path::new("/work/a-folder-long-enough-that-its-socket-needs-a-short-alias");
        let long = "x".repeat(80);
        let alias = |configured: Option<&str>, home: &Path, cwd: &Path| {
            let (configured, home) = socket_inputs(configured, home, Some(cwd));
            cmux_agent_pane_policy::environment::socket_path(configured.as_deref(), &home, 501)
        };
        let elsewhere = Path::new("/elsewhere");
        assert_eq!(alias(None, Path::new(&long), cwd), alias(None, &cwd.join(&long), elsewhere));
        let sock = format!("{long}/a.sock");
        let abs_sock = cwd.join(&sock).to_string_lossy().into_owned();
        assert_eq!(
            alias(Some(&sock), Path::new("/h"), cwd),
            alias(Some(&abs_sock), Path::new("/h"), elsewhere)
        );
    }
}

/// Harnesses run in project folders (`hub/person.rs` `caller_env`): relative paths break.
fn absolute(path: PathBuf) -> PathBuf {
    if path.is_relative() {
        std::env::current_dir().map(|d| d.join(&path)).unwrap_or(path)
    } else {
        path
    }
}

/// Windows: `ACPMUX_SOCKET`, else `<home>\\acpmux.sock`; past 108 bytes, a home-derived path in an owner-only temp folder.
#[cfg(windows)]
pub fn socket_path() -> PathBuf {
    if let Some(v) = std::env::var("ACPMUX_SOCKET").ok().filter(|v| !v.is_empty()) {
        return absolute(PathBuf::from(v));
    }
    let preferred = home().join("acpmux.sock");
    if preferred.as_os_str().len() < 96 {
        return preferred;
    }
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for b in home().to_string_lossy().bytes() {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    let dir = std::env::temp_dir().join("acpmux");
    let path = dir.join(format!("{hash:016x}.sock"));
    if path.as_os_str().len() < 96 && cmux::local_socket::private_directory(&dir).is_ok() {
        return path;
    }
    preferred
}

/// mkdir 0700; true if a real, private dir owned by `uid`.
#[cfg(unix)]
fn private_dir(dir: &Path, uid: u32) -> bool {
    // SAFETY: getuid has no preconditions.
    uid == unsafe { libc::getuid() } && private_state_dir(dir).is_ok()
}

/// How acpmux talks to the agent process.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum HarnessKind {
    /// Agent Client Protocol over stdio (default).
    #[default]
    Acp,
    /// Claude Code's own `-p --input-format stream-json` protocol.
    ClaudeStdio,
    /// Non-ACP (`protocol = "terminal"`): a terminal tab, `cmux harness run`.
    Terminal,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HarnessProfile {
    #[serde(default, skip_serializing_if = "is_default_kind")]
    pub kind: HarnessKind,
    pub argv: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Profile to switch to on a mid-turn usage limit; user-set only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback: Option<String>,
    /// `claude`, `codex`, `opencode`, `pi`, `gemini`; else derived. `defaults` and `-u FAMILY` match it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family: Option<String>,
    /// Models when ACP reports none or too many; listed first. A string or `{id, name}`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<DeclaredModel>,
    /// Like a `defaults` entry named after it, kept inline.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<PermissionPolicy>,
}

/// A model in a profile's `models` list: `"id"` or `{"id": …, "name": …}`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum DeclaredModel {
    Id(String),
    Full {
        id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
}

impl DeclaredModel {
    pub fn id(&self) -> &str {
        match self {
            DeclaredModel::Id(s) => s,
            DeclaredModel::Full { id, .. } => id,
        }
    }
    pub fn name(&self) -> &str {
        match self {
            DeclaredModel::Id(s) => s,
            DeclaredModel::Full { id, name } => name.as_deref().unwrap_or(id),
        }
    }
}

impl HarnessProfile {
    /// SHA-256 hex of argv and env only. Stored as `SessionMeta::launch_digest`; a reload changing
    /// it respawns at turn end (`hub/profile_respawn.rs`). Hashed so env values aren't kept.
    pub fn launch_digest(&self) -> String {
        // A list and a BTreeMap of strings: the JSON is stable.
        let launch = serde_json::json!({"argv": self.argv, "env": self.env});
        crate::sha256::sha256_hex(launch.to_string().as_bytes())
    }
}

/// `defaults` entries. At `session/new`: request, profile entry, family entry, daemon defaults.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct SessionDefaults {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<PermissionPolicy>,
    /// In order: `["claude-cr", "claude"]` tries CodeRouter first. Absent: sole profile,
    /// namesake, or refuse.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub prefer: Vec<String>,
    /// Family-wide env (API URL, router key); profile `env` wins.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    /// Over `defaultPermissionMode` (`hub/start_mode.rs`): `fullAccess` (`yolo`), `standard`, `ask`.
    #[serde(default, alias = "permission_mode", skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
}

impl SessionDefaults {
    pub fn overlay(&mut self, top: &SessionDefaults) {
        if top.model.is_some() {
            self.model = top.model.clone();
        }
        if top.effort.is_some() {
            self.effort = top.effort.clone();
        }
        if top.policy.is_some() {
            self.policy = top.policy;
        }
        if !top.prefer.is_empty() {
            self.prefer = top.prefer.clone();
        }
        for (k, v) in &top.env {
            self.env.insert(k.clone(), v.clone());
        }
        if top.permission_mode.is_some() {
            self.permission_mode = top.permission_mode.clone();
        }
    }
    pub fn is_empty(&self) -> bool {
        *self == SessionDefaults::default()
    }
}

/// `family`, else from kind and argv basenames, else name's first word (`claude-sr` → `claude`).
pub fn derive_family(name: &str, profile: &HarnessProfile) -> String {
    if let Some(f) = &profile.family {
        return f.clone();
    }
    if profile.kind == HarnessKind::ClaudeStdio {
        return "claude".into();
    }
    let words: Vec<String> = profile
        .argv
        .iter()
        .map(|a| {
            Path::new(a).file_name().map(|f| f.to_string_lossy().to_lowercase()).unwrap_or_default()
        })
        .collect();
    // A fork is its own family (omp, prime): `-m pi` never lands on one.
    for (needle, family) in [
        ("codex", "codex"),
        ("opencode", "opencode"),
        ("gemini", "gemini"),
        ("pi-acp", "pi"),
        ("omp", "omp"),
        ("prime-agent", "prime"),
        ("claude", "claude"),
    ] {
        if words.iter().any(|w| w.contains(needle)) {
            return family.into();
        }
    }
    name.split(['-', '_', '.']).next().unwrap_or(name).to_lowercase()
}

/// The harness store a profile's conversations live in, which adopt reads (`adopt::find`):
/// its family when that names one, else `claude` for any Claude Code profile (`claude-sr2`,
/// a router's), whatever family it declares. All of those run Claude Code on one store layout.
pub fn store_family(name: &str, profile: &HarnessProfile) -> String {
    let family = derive_family(name, profile);
    if !matches!(family.as_str(), "claude" | "codex" | "opencode")
        && profile.kind == HarnessKind::ClaudeStdio
    {
        return "claude".into();
    }
    family
}

/// Which agent store a fork through an earlier turn copies (`hub/fork_at.rs`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnCut {
    /// Claude Code's transcript (`claude -p`, Claude Code's own protocol).
    Claude,
    /// Codex's rollout (codex-acp, which forks a thread only at its end).
    Codex,
}

/// None: forks only at a chat's end.
pub fn turn_cut(name: &str, profile: &HarnessProfile) -> Option<TurnCut> {
    match profile.kind {
        HarnessKind::ClaudeStdio => Some(TurnCut::Claude),
        HarnessKind::Acp if derive_family(name, profile) == "codex" => Some(TurnCut::Codex),
        _ => None,
    }
}

/// Policy when no client answers. An unknown value (rollback) reads as `ask` via `FromStr`;
/// failing stopped the daemon.
#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum PermissionPolicy {
    /// Ask attached clients; wait without limit when none is attached.
    #[default]
    Ask,
    ApproveAll,
    ApproveReads,
    /// Reads, edits auto-approved; shell/delete/move ask.
    ApproveEdits,
    DenyAll,
    /// Read-only reviewer: approve-reads' calls (`hub/shell_readonly.rs`: `git log`, `rg`, ...) run;
    /// all else is denied, so it never waits.
    Review,
}

impl std::str::FromStr for PermissionPolicy {
    type Err = String;
    fn from_str(s: &str) -> std::result::Result<Self, Self::Err> {
        match s {
            "ask" => Ok(Self::Ask),
            "approve-all" | "yolo" => Ok(Self::ApproveAll),
            "approve-reads" => Ok(Self::ApproveReads),
            "approve-edits" | "accept-edits" => Ok(Self::ApproveEdits),
            "deny-all" => Ok(Self::DenyAll),
            "review" => Ok(Self::Review),
            other => Err(format!("unknown permission policy: {other}")),
        }
    }
}

impl<'de> Deserialize<'de> for PermissionPolicy {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        let text = String::deserialize(d)?;
        Ok(text.parse().unwrap_or_else(|_| {
            tracing::warn!("permission policy {text:?} is not one this build knows; using ask");
            Self::Ask
        }))
    }
}

impl std::fmt::Display for PermissionPolicy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let s = match self {
            Self::Ask => "ask",
            Self::ApproveAll => "approve-all",
            Self::ApproveReads => "approve-reads",
            Self::ApproveEdits => "approve-edits",
            Self::DenyAll => "deny-all",
            Self::Review => "review",
        };
        f.write_str(s)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct WebSocketConfig {
    pub listen: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    /// Extra browser origins (a dev server); never `null`.
    #[serde(default, alias = "allowed_origins", skip_serializing_if = "Vec::is_empty")]
    pub allowed_origins: Vec<String>,
    /// Extra `Host` names (a proxy's, a non-loopback `listen`'s). Both lists apply
    /// from the next connection after `_acpmux/reload_config`.
    #[serde(default, alias = "allowed_hosts", skip_serializing_if = "Vec::is_empty")]
    pub allowed_hosts: Vec<String>,
    /// `tokenRotated`: set once the saved token was replaced at the first start of
    /// a build that stops sending it to remote origins (older builds did, in
    /// `_acpmux/status`). Never rotates again.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub token_rotated: u32,
    /// `allowInsecureNetwork`: allow a non-loopback `listen`. Plain ws://
    /// sends the token in clear; unset, such an address stops the daemon
    /// (`server/ws_auth.rs`). `--insecure-network-listen`: one run.
    #[serde(default, alias = "allow_insecure_network", skip_serializing_if = "is_false")]
    pub allow_insecure_network: bool,
}

fn is_zero(n: &u32) -> bool {
    *n == 0
}

fn is_false(b: &bool) -> bool {
    !*b
}

fn default_palette_prefix() -> String {
    "/".into()
}
fn default_skill_prefix() -> String {
    "$".into()
}
fn default_leader() -> String {
    "ctrl+x".into()
}
fn default_leader_timeout_ms() -> u64 {
    2000
}

/// TUI settings, kept in acpmux's config so future clients share them.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct TuiConfig {
    /// Prefix that opens the command palette/command line (`/` by default).
    #[serde(default = "default_palette_prefix")]
    pub palette_prefix: String,
    /// Additional accepted command prefixes, for example `[":"]`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub palette_aliases: Vec<String>,
    /// Prefix for inline skills (`$` by default).
    #[serde(default = "default_skill_prefix")]
    pub skill_prefix: String,
    /// Sequential leader key, such as `ctrl+x`, `ctrl+space`, or `none`.
    #[serde(default = "default_leader")]
    pub leader: String,
    #[serde(default = "default_leader_timeout_ms")]
    pub leader_timeout_ms: u64,
    /// Action -> key(s); arrays or comma-separated alternatives.
    #[serde(default)]
    pub keybinds: BTreeMap<String, serde_json::Value>,
    /// Extra skill roots, relative to the selected project or absolute.
    #[serde(default)]
    pub skill_paths: Vec<String>,
}

impl Default for TuiConfig {
    fn default() -> Self {
        Self {
            palette_prefix: default_palette_prefix(),
            palette_aliases: vec![],
            skill_prefix: default_skill_prefix(),
            leader: default_leader(),
            leader_timeout_ms: default_leader_timeout_ms(),
            keybinds: BTreeMap::new(),
            skill_paths: vec![],
        }
    }
}

/// Artifact tools config (`acpmux_mcp_artifacts.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactsConfig {
    /// `false` hides the artifact tools; else offered with a cmux sign-in
    /// (`meshRelay.tokenCommand`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    /// Platform origin; only https `*.debussy.workers.dev` or loopback http,
    /// so the sign-in goes nowhere else.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_url: Option<String>,
}

impl ArtifactsConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// `titles` in the config: how a chat its harness never titles gets one.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct TitlesConfig {
    /// Title from the first user message (default on); a thin one may
    /// refresh once after turn one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub generate: Option<bool>,
    /// Argv: request on stdin, title out. `ACPMUX_TITLE_COMMAND` wins. Unset:
    /// the chat's Claude Code profile with `model`; other harnesses keep the
    /// first-prompt title.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<Vec<String>>,
    /// Default command's model. Unset: `agents.titles.model`
    /// (`model_settings.rs`), else `haiku`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

/// Host-wide Linux session scope limits and macOS harness CPU class.
/// Daemon settings, so a CLI can set them past the app-only spawn-env gate.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct SessionResourceConfig {
    /// Per-session memory ceiling in MiB. Unset uses half of host memory.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub memory_mb: Option<u64>,
    /// Per-session swap ceiling in MiB. Unset uses one quarter of host swap.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub swap_mb: Option<u64>,
    /// Per-scope process+thread cap; 0 none. Beats
    /// `ACPMUX_SESSION_TASKS_MAX`; else 4096.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tasks_max: Option<u64>,
    /// All-sessions process+thread cap (`acpmuxsessions.slice`); 0 none.
    /// Beats `ACPMUX_SESSIONS_TASKS_MAX`; else `threads-max`/4, 16384..262144.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sessions_tasks_max: Option<u64>,
    /// `lanes`: the host's lane cap each session's default memory ceiling is sized from
    /// (RAM / lanes x 2, `session_budget.rs`). Unset: `ACPMUX_HOST_LANES`, else this host's
    /// fleet-registry.json `lanes.max_lanes`, else none (half the RAM). 0 is unset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lanes: Option<u64>,
    /// Per-session disk MiB (`hub/session_budget_watch.rs`); 0 off. Unset:
    /// `ACPMUX_SESSION_DISK_MB`, `lanes.disk_per_lane_gb`, else home fs/10 (2-64 GiB).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disk_mb: Option<u64>,
    /// macOS harness CPU class after start (normal at start): `dynamic`,
    /// `background`, `normal` (`cpu_class.rs`). Env `ACPMUX_SESSION_CPU_CLASS`,
    /// then profile env, override. Unset: `normal` (`cpu_class::default_for`).
    /// `dynamic` yields only under measured contention.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cpu_class: Option<crate::cpu_class::CpuClass>,
}

impl SessionResourceConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// Loopback services beside `remoteDaemon` reachable over the hub carrier
/// (`_acpmux/remote.pipe`, `cmux_tui_service.rs`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RemotePipeConfig {
    /// `remotePipe.ssh`: a circuit may also reach this machine's sshd on loopback port 22, so
    /// ssh rides the carrier as a ProxyCommand (leo-workspace `tools/carrier-pipe`) with no
    /// inbound port. `remoteDaemon` keeps its own port. Off by default; sshd still checks every
    /// login, and a joined machine still needs its "control" consent. Set with
    /// `acpmux config --set remote_pipe.ssh=true`.
    #[serde(default)]
    pub ssh: bool,
}

impl RemotePipeConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// Experimental opt-in transports; normal peer route unchanged.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TransportConfig {
    /// Userspace WireGuard; off binds no UDP socket.
    #[serde(default)]
    pub wireguard: bool,
    /// Static Labs mesh interface; ignored while wireguard is disabled.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wireguard_static: Option<crate::wireguard::StaticConfig>,
}

impl TitlesConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// Opt-in memory/artifact sync with cmux-platform; needs `enabled: true`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactsSyncConfig {
    #[serde(default)]
    pub enabled: bool,
    /// cmux-platform origin. Defaults to the development Worker.
    #[serde(default = "default_artifacts_base_url")]
    pub base_url: String,
    /// Sync loop cadence only; loops still need a stop condition.
    #[serde(default = "default_artifacts_poll_interval_ms")]
    pub poll_interval_ms: u64,
}

fn default_artifacts_base_url() -> String {
    "https://cmux-platform-development.debussy.workers.dev".into()
}

fn default_artifacts_poll_interval_ms() -> u64 {
    30_000
}

impl Default for ArtifactsSyncConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            base_url: default_artifacts_base_url(),
            poll_interval_ms: default_artifacts_poll_interval_ms(),
        }
    }
}

impl ArtifactsSyncConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// Fleet memory mount (`memory_mount.rs`): `~/.cmux/memory/{private,team}`
/// synced with cmux-platform. On when joined to cmux Cloud ("autocloud
/// default on"); `"memory": {"sync": false}` off.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct MemorySyncConfig {
    /// `false`: no daemon sync (`acpmux memory sync` still works).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sync: Option<bool>,
    /// The mount's root, `~/.cmux/memory` when unset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dir: Option<PathBuf>,
}

impl MemorySyncConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// User-added prompt overrides from the Context viewer: `user` for every
/// new session, projects keyed by canonical cwd. No harness prompts.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ContextOverrides {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub projects: BTreeMap<String, String>,
    /// Overrides of a verified preset prompt, kept separate for each preset name.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub preset_prompts: BTreeMap<String, ContextPromptOverrides>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ContextPromptOverrides {
    pub user: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub projects: BTreeMap<String, String>,
}

impl ContextPromptOverrides {
    pub fn for_project(&self, cwd: &Path) -> Option<&str> {
        self.projects
            .get(&ContextOverrides::project_key(cwd))
            .map(String::as_str)
            .or(self.user.as_deref())
    }
}

impl ContextOverrides {
    pub fn is_empty(&self) -> bool {
        self.user.is_none() && self.projects.is_empty() && self.preset_prompts.is_empty()
    }

    pub fn project_key(cwd: &Path) -> String {
        std::fs::canonicalize(cwd).unwrap_or_else(|_| cwd.to_owned()).to_string_lossy().into_owned()
    }

    pub fn for_project(&self, cwd: &Path) -> Option<(&str, &str)> {
        let key = Self::project_key(cwd);
        self.projects
            .get(&key)
            .map(|text| ("project", text.as_str()))
            .or_else(|| self.user.as_deref().map(|text| ("user", text)))
    }

    pub fn set(
        &mut self,
        scope: &str,
        cwd: Option<&Path>,
        text: Option<String>,
    ) -> Result<(), String> {
        match scope {
            "user" => self.user = text,
            "project" => {
                let cwd = cwd.ok_or("cwd is required for a project override")?;
                let key = Self::project_key(cwd);
                if let Some(text) = text {
                    self.projects.insert(key, text);
                } else {
                    self.projects.remove(&key);
                }
            }
            _ => return Err("scope must be user or project".into()),
        }
        Ok(())
    }

    pub fn set_preset(
        &mut self,
        preset: &str,
        scope: &str,
        cwd: Option<&Path>,
        text: Option<String>,
    ) -> Result<(), String> {
        if scope != "user" && scope != "project" {
            return Err("scope must be user or project".into());
        }
        if scope == "project" && cwd.is_none() {
            return Err("cwd is required for a project override".into());
        }
        let values = self.preset_prompts.entry(preset.into()).or_default();
        match scope {
            "user" => values.user = text,
            "project" => {
                let key = Self::project_key(cwd.ok_or("cwd is required for a project override")?);
                if let Some(text) = text {
                    values.projects.insert(key, text);
                } else {
                    values.projects.remove(&key);
                }
            }
            _ => return Err("scope must be user or project".into()),
        }
        if values.user.is_none() && values.projects.is_empty() {
            self.preset_prompts.remove(preset);
        }
        Ok(())
    }
}

/// `personHold` (`hub/person_hold.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct PersonHoldConfig {
    /// The chats, by name, whose person's prompts wait.
    #[serde(default)]
    pub sessions: Vec<String>,
    /// Ms from first prompt arrival; default 30000, 0 off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ms: Option<u64>,
}

/// `pageRule` (`hub/inbox_page_rule.rs`): agent messages to these chats
/// start a turn only if a page (session block/question, first-seen FIRE or
/// program block, from/tagged for the person); else wait ≤ `inbox.rs` `FLUSH_MS`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct PageRuleConfig {
    /// The chats, by name (`NAME`, or `HOST/NAME` as fleet-registry.json `coordinators` writes
    /// them), that only a page wakes.
    #[serde(default)]
    pub sessions: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct Config {
    /// Opt-in v2 surfaces (`books`, `list`, `chat`, `peers`, `start`).
    #[serde(rename = "acpmux.v2", default, skip_serializing_if = "V2Surfaces::is_empty")]
    pub acpmux_v2: V2Surfaces,
    #[serde(default)]
    #[serde(alias = "agents")]
    pub harnesses: BTreeMap<String, HarnessProfile>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub peers: BTreeMap<String, PeerConfig>,
    /// Optional platform artifact and memory synchronization.
    #[serde(default, skip_serializing_if = "ArtifactsSyncConfig::is_default")]
    pub artifacts_sync: ArtifactsSyncConfig,
    #[serde(default, skip_serializing_if = "MemorySyncConfig::is_default")]
    pub memory: MemorySyncConfig,
    /// Opt-in cmux-platform wake-on-message; absent changes nothing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_wake: Option<MachineWakeConfig>,
    /// `peerWake`: `{"argv": [...]}` run once, peer name appended, when a
    /// message finds the peer's link down (`Peer::wake`): resumes its paused or
    /// stopped VM. Unset: only the ProxyCommand sees the mark (`peer_wanted.rs` WAKE_ENV).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_wake: Option<PeerWake>,
    /// Paused-machine replica and journal (`crate::write_journal`); needs
    /// `writeJournal.enabled`.
    #[serde(default, skip_serializing_if = "WriteJournalConfig::is_default")]
    pub write_journal: WriteJournalConfig,
    #[serde(default, alias = "defaultAgent")]
    pub default_harness: Option<String>,
    /// Context viewer overrides captured by new sessions.
    #[serde(default, skip_serializing_if = "ContextOverrides::is_empty")]
    pub context_overrides: ContextOverrides,
    /// Extra login-shell vars past `login_env::allowed`: names or `PREFIX_*`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub login_env_allow: Vec<String>,
    /// Defaults by family/profile: `{"claude": {"model": "claude-opus-5",
    /// "effort": "high", "policy": "approve-edits", "prefer": ["claude-cr", "claude"]}}`.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub defaults: BTreeMap<String, SessionDefaults>,
    /// Host-wide resource limits for new Linux session scopes.
    #[serde(default, skip_serializing_if = "SessionResourceConfig::is_default")]
    pub session: SessionResourceConfig,
    /// `-p NAME` bundles: `{"deepseek": {"harness": "opencode",
    /// "model": "opencode-go/deepseek-v4-pro", "effort": "low"}}`.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub presets: BTreeMap<String, Preset>,
    #[serde(default)]
    pub store: StoreConfig,
    #[serde(default)]
    pub permission_policy: PermissionPolicy,
    /// New chat mode (`hub/start_mode.rs`): `fullAccess`, `standard`, `ask`.
    /// Absent: `agents.defaultPermissionMode`, else `fullAccess`. For appless
    /// acpmux and tests. Old `lastPermissionMode` dropped on save.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_permission_mode: Option<String>,
    /// On: agent-started chats (`acpmux new|run`, `cmux agents chat new`, local
    /// `_acpmux/dispatch`) without mode/policy inherit the starter's limits
    /// (`hub/start_mode.rs`). Off (default, user 2026-11-03): person's defaults;
    /// full-access starters still pass it on; sub-sessions always held to parent.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub hold_agent_starts_to_starter: bool,
    /// TUI composer max rows before scroll; `ACPMUX_COMPOSER_ROWS` overrides. 12.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub composer_max_rows: Option<u16>,
    /// Run on permission/turn end with nobody attached; env ACPMUX_EVENT,
    /// ACPMUX_SESSION_ID, ACPMUX_SESSION_NAME, ACPMUX_TEXT.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_command: Option<String>,
    /// Delete `_acpmux/file_put` uploads after N days (`hub/file_uploads.rs`);
    /// 30, 0 keeps.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub uploads_max_age_days: Option<u64>,
    /// Max agent start (spawn/adopt, `initialize`, load/new, config replay);
    /// past it `deadline_exceeded` and the agent ends. 90000.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_start_timeout_ms: Option<u64>,
    /// `disk.low` threshold (`recovery.rs`); 1 GiB.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disk_low_bytes: Option<u64>,
    /// Default true: agent sends go to the inbox, never a turn/steer
    /// (`hub/inbox.rs`). false: old queue, a no-build rollback.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_inbox: Option<bool>,
    /// Chats batching the person's prompts unless the small model sees
    /// urgency (`hub/person_hold.rs`). Unset: none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub person_hold: Option<PersonHoldConfig>,
    /// Coordinators only a page wakes (`hub/inbox_page_rule.rs`); unset: none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub page_rule: Option<PageRuleConfig>,
    /// Machine MCP store shared by every Chief (cmux-mcp-connect `shared`).
    /// Unset: `$CMUX_MCP_HOME`, else `$ACPMUX_HOME/mcp`.
    #[serde(rename = "mcpStore", default, skip_serializing_if = "Option::is_none")]
    pub mcp_store: Option<std::path::PathBuf>,
    /// No model activity (message, thought, tool call, plan, request, harness
    /// line; not bookkeeping) before logging `turn_silent`
    /// (`hub/silent_turn.rs`). 90000; 0 off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub silent_turn_ms: Option<u64>,
    /// No tool in flight and no model activity before `lane.stalledSince`
    /// (`hub/views.rs`); long tool calls never stall. 600000; 0 off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stalled_turn_ms: Option<u64>,
    /// No model activity (as `silentTurnMs`, across restarts) before failing
    /// the turn `detail` `stalled` (`hub/stalled_turn.rs`); 4x in an open tool
    /// call. Only unheld turns: no client, no permission, owner (parent,
    /// `spawnedBy`) gone or idle. 21600000 (6 h); 0 off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stalled_turn_end_ms: Option<u64>,
    /// Max waiting prompts per chat (`hub/queue.rs`); excess refused
    /// `queue.full` before any write, so queue, log and restores stay bounded
    /// (manaflow-ai/cmuxterm-hq#2930). 1000; 0 none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub queue_max_prompts: Option<u64>,
    /// Max waiting prompt bytes (`hub/queue.rs`), else `queue.bytes`. Inline
    /// images count bytes; other uploads count the path (`prompt_uploads.rs`).
    /// 268435456 (256 MiB); 0 none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub queue_max_bytes: Option<u64>,
    /// Waits before auto-continuing a turn cut by connection/capacity errors
    /// (`hub/auto_resume.rs`), one per attempt, across restarts. Default 12
    /// exponential from 10 s capped 20 min (~2 h); `[]` off. Reset hints extend.
    /// Over 12 entries or outside 1 s-1 h: default plus warning.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "crate::hub::auto_resume::delays_from_config"
    )]
    pub auto_resume_delays_ms: Option<Vec<u64>>,
    /// After N capacity attempts (HTTP 529, "overloaded") use a smaller model
    /// of the harness until a turn succeeds (`hub/auto_resume/capacity_failover.rs`).
    /// 0 never. Unset: `agents.autoRetry.capacityFallbackAfter`, default 0.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capacity_fallback_after: Option<u64>,
    /// Free space a disk-full chat awaits (`hub/auto_resume/disk_wait.rs`); 16 MiB.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_resume_disk_free_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub websocket: Option<WebSocketConfig>,
    #[serde(default)]
    pub tui: TuiConfig,
    /// `webAskingModes`: more asking modes per family (`server/remote_guard.rs`).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub web_asking_modes: BTreeMap<String, Vec<String>>,
    /// `webRoots`: folders a Web connection may use (`server/remote_guard.rs`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub web_roots: Vec<String>,
    /// `false` refuses VM boundaries; remote Claude Code runs sandboxed
    /// (`hub/vm_host.rs`, `hub/vm_boundary.rs`). Agents can write this file, so
    /// `true` = absent. `_acpmux/vm_host {on: false}` writes it, `{on: true}` removes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vm_host: Option<bool>,
    /// Last `_acpmux/autocloud_enroll` value (`autocloud_enroll.rs`); absent:
    /// `cloud.autoCloudEnroll`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_cloud_enroll: Option<serde_json::Value>,
    /// Hidden sessions for instant harness switch (`hub/pool/`).
    #[serde(default, skip_serializing_if = "PoolConfig::is_default")]
    pub pool: PoolConfig,
    /// `btw`: side sessions (`hub/btw.rs`): the model they start on, per harness.
    #[serde(default, skip_serializing_if = "BtwConfig::is_default")]
    pub btw: BtwConfig,
    /// Titles for chats harnesses never title (`hub/titles.rs`).
    #[serde(default, skip_serializing_if = "TitlesConfig::is_default")]
    pub titles: TitlesConfig,
    /// Usage warning thresholds (`hub/usage_warnings.rs`).
    #[serde(default, skip_serializing_if = "UsageWarningsConfig::is_default")]
    pub usage_warnings: UsageWarningsConfig,
    /// Idle chats leave while over budget (`hub/auto_evacuate.rs`); opt-in.
    #[serde(default, skip_serializing_if = "AutoEvacuateConfig::is_default")]
    pub auto_evacuate: AutoEvacuateConfig,
    /// Labs `transport.wireguard` (needs `wireguardStatic`); hub carrier needn't.
    #[serde(default)]
    pub transport: TransportConfig,
    /// Loopback `host:port` of `cmux --headless --remote-ws 127.0.0.1:PORT`,
    /// reached via carrier (`cmux remote exec|cp|connect --via-machine`). Unset:
    /// unreachable; joined machines need "control" (`cmux_tui_service.rs`).
    /// `acpmux config --set remote_daemon=127.0.0.1:PORT`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_daemon: Option<String>,
    /// Extra circuit targets (`cmux_tui_service.rs`); off unless set.
    #[serde(default, skip_serializing_if = "RemotePipeConfig::is_default")]
    pub remote_pipe: RemotePipeConfig,
    /// lane-gh broker socket (e.g. `~/.cache/lane-gh-broker/broker.sock`) as a
    /// carrier service, `client-<machine>.sock` each (RFD 0127 cut 2,
    /// `hub_carrier_broker.rs`). Unset: off. `acpmux config --set lane_gh_broker=PATH`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lane_gh_broker: Option<String>,
    /// Owners (address-book names, by preference) whose broker is reached over
    /// carrier, not `ssh -R` (RFD 0060 Weft move 3). Daemon holds the
    /// `acpmux machine broker-forward` socket at
    /// [`crate::cli::host_broker_forward::held_socket_path`] (`~/.cache/lane-gh/carrier.sock`);
    /// new sessions get `LANE_GH_SOCKET` while an owner passed its last check,
    /// else the `ssh -R` default. `--set lane_gh_carrier=OWNER[,OWNER...]`; restart.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lane_gh_carrier: Option<Vec<String>>,
    /// Direct carrier TCP port (Weft move 2, `hub_carrier_direct.rs`): listen,
    /// dial private-address peers (one GCP VPC) first, relay fallback; same
    /// Noise XX/node keys as relay. Unset: no name dials, but own port and
    /// punching (`hub_carrier_punch.rs`), relay meanwhile. 0 (or
    /// `ACPMUX_DIRECT_PUNCH=0`): relay only. `--set direct_port=PORT`; at start.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub direct_port: Option<u16>,
    /// iroh carrier path (`hub_carrier_iroh.rs`) for peers with no private
    /// network: one QUIC endpoint, hole punched; dials upgrade once its circuit
    /// opens, relay first and fallback. Same Noise XX/node keys. Unset: on iff
    /// `directPort` set (lane VMs), `false` off ([`Self::iroh_on`]).
    /// `--set iroh_direct=true|false|none`; at start.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub iroh_direct: Option<bool>,
    /// `sendRelay`: `acpmux send`'s fallback for unknown targets (`cli/send_relay.rs`); unset: refused.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub send_relay: Option<SendRelay>,
    /// `sendHop`: `true` relays a peer's send to a host only this daemon peers (one hop,
    /// `server/send_hop.rs`; `fromRelay` names the sender). Unset: refused.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub send_hop: Option<bool>,
    /// `newRelay`: `acpmux new --machine HOST` fallback when HOST is no peer (`cli/new_relay.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_relay: Option<NewRelay>,
    /// `meshRelay`: team hub for session heartbeats, inbound messages and unresolved sends
    /// (`mesh_http.rs`, `server/mesh_relay.rs`); `teamMessaging` on unless `false`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mesh_relay: Option<crate::mesh_relay_config::MeshRelayConfig>,
    /// Artifact tools (`acpmux_mcp_artifacts.rs`): on if `meshRelay` signed in;
    /// `enabled: false` off; `baseUrl` retargets.
    #[serde(default, skip_serializing_if = "ArtifactsConfig::is_default")]
    pub artifacts: ArtifactsConfig,
    /// Source file; None (tests, `--memory`): never saved.
    #[serde(skip)]
    pub path: Option<PathBuf>,
    /// PATH-discovered profiles; `save` omits them so discovery stays live.
    #[serde(skip)]
    pub discovered: std::collections::BTreeSet<String>,
    /// `(profile, fallback)` set by discovery, stripped on save.
    #[serde(skip)]
    pub auto_fallback: Option<(String, String)>,
    /// `defaultHarness` was filled in at load, not written by the user.
    #[serde(skip)]
    pub auto_default: bool,
    /// No file (`hub/policy_source.rs`).
    #[serde(skip)]
    pub file_missing: bool,
    /// Cloud VM (`cloud_host.rs`); sign-in errors: just the fix.
    #[serde(skip)]
    pub cloud_host: bool,
    /// Discovered `defaults.claude.prefer`, unsaved until edited.
    #[serde(skip)]
    pub auto_prefer: Option<Vec<String>>,
    /// Dashboard bind failed this run; a save still keeps `websocket`.
    #[serde(skip)]
    pub web_unbound: bool,
    /// From `--allow-dev-origin`; unsaved.
    #[serde(skip)]
    pub dev_origins: Vec<String>,
    /// `--token`, for the dashboard link; never saved.
    #[serde(skip)]
    pub web_token_override: Option<String>,
    /// Launcher start-up check failures by profile: kept (history stays), never routed new work.
    #[serde(skip)]
    pub unavailable: BTreeMap<String, String>,
    /// Meta of file/cmux.json profiles by id (`config/profiles.rs`); not in config.json.
    #[serde(skip)]
    pub profile_meta: BTreeMap<String, ProfileMeta>,
    /// Problems in the profile sources, for `harness list`, doctor and Settings.
    #[serde(skip)]
    pub profile_diagnostics: Vec<ProfileDiagnostic>,
    /// config.json entries a profile file replaced; `save` keeps them.
    #[serde(skip)]
    pub shadowed_config: BTreeMap<String, HarnessProfile>,
    /// H4 folder trust records (`config/folder_profiles.rs`); None: none.
    #[serde(skip)]
    pub folder_gate: Option<folder_profiles::FolderGate>,
    /// Profile sources reload and hot-reload reuse.
    #[serde(skip)]
    pub profile_sources: ProfileSources,
    /// Last file state seen; saves write only the diff (`config/save_merge.rs`).
    #[serde(skip)]
    pub saved: save_merge::SavedBase,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MachineWakeConfig {
    #[serde(default)]
    pub enabled: bool,
    pub base_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
}

/// `writeJournal`: new, off by default.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WriteJournalConfig {
    #[serde(default)]
    pub enabled: bool,
    /// RFD 0144 piece 2: paused-machine file reads from replica, no wake. Needs `enabled`.
    #[serde(default)]
    pub serve_paused_reads: bool,
}

impl WriteJournalConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// `peerWake`: the wake command's argv; `Peer::wake` appends the peer's name.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct PeerWake {
    pub argv: Vec<String>,
}

/// Argv + session + `-`; `lsArgv` prints remote live sessions `{"sessions": [...]}`
/// (`cli/send_relay.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct SendRelay {
    pub argv: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ls_argv: Option<Vec<String>>,
}

/// Argv + `--machine HOST` + the other `new` words (`cli/new_relay.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct NewRelay {
    pub argv: Vec<String>,
}

mod config_impl;

fn is_default_kind(k: &HarnessKind) -> bool {
    *k == HarnessKind::Acp
}

pub fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    // Queued older bytes never land after this.
    crate::disk_writer::settle(path);
    write_atomic_now(path, bytes)
}

/// [`write_atomic`] queued on the disk writer (`disk_writer.rs`); newer bytes replace queued
/// ones; errors are only logged. Only for state a later write or rebuild restores.
pub fn write_atomic_later(path: &Path, bytes: Vec<u8>) {
    crate::disk_writer::write_later(path, bytes);
}

/// [`write_atomic`] with no wait for the disk writer: the writer's own write.
pub(crate) fn write_atomic_now(path: &Path, bytes: &[u8]) -> Result<()> {
    refuse_lost_home(path)?;
    write_atomic_synced(path, bytes)
}

/// [`write_atomic`], caller ran [`refuse_lost_home`]: a recheck would refuse a home replaced
/// since; `home_fs` covers it.
pub(crate) fn write_atomic_checked(path: &Path, bytes: &[u8]) -> Result<()> {
    crate::disk_writer::settle(path);
    write_atomic_synced(path, bytes)
}

fn write_atomic_synced(path: &Path, bytes: &[u8]) -> Result<()> {
    // Sync before rename so a power loss cannot leave empty chat metadata behind.
    write_atomic_with(path, bytes, |file, tmp| {
        #[cfg(test)]
        startup_seams::sync(tmp);
        // The fault harness's slow disk (`cmux-fault` `disk.rs`) slows these syncs too.
        #[cfg(debug_assertions)]
        crate::store::disk_fault::sync();
        file.sync_all().with_context(|| format!("sync {}", tmp.display()))
    })?;
    // The rename itself is durable once its directory is synced.
    if let Some(dir) = path.parent() {
        #[cfg(test)]
        startup_seams::sync(dir);
        let _ = crate::home_fs::sync_dir(dir);
    }
    Ok(())
}

/// Rebuildable copies only; the rename still hides partial writes.
pub(crate) fn write_atomic_unsynced(path: &Path, bytes: &[u8]) -> Result<()> {
    refuse_lost_home(path)?;
    write_atomic_with(path, bytes, |_, _| Ok(()))
}

/// Shared body, after the `path` check.
fn write_atomic_with(
    path: &Path,
    bytes: &[u8],
    sync: impl FnOnce(&std::fs::File, &Path) -> Result<()>,
) -> Result<()> {
    // Reused temp name: fseventsd keeps each new one (`dead_temps`).
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    let written = {
        let _turn = crate::dead_temps::hold(&tmp);
        let written = write_then_rename(&tmp, path, bytes, sync);
        // Don't leave a partial temp holding disk space.
        if written.is_err() {
            let _ = crate::home_fs::remove_file(&tmp);
        }
        written
    };
    // Clear temps left by a writer killed before its rename.
    crate::dead_temps::remove_beside(path);
    written
}

fn write_then_rename(
    tmp: &Path,
    path: &Path,
    bytes: &[u8],
    sync: impl FnOnce(&std::fs::File, &Path) -> Result<()>,
) -> Result<()> {
    // Owner-only (tokens, session data); via `home_fs`'s held folder, never a home swapped
    // since the check.
    #[cfg(unix)]
    {
        use std::io::Write;
        let mut f = crate::home_fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(tmp)
            .with_context(|| format!("write {}", tmp.display()))?;
        f.write_all(bytes).with_context(|| format!("write {}", tmp.display()))?;
        sync(&f, tmp)?;
        crate::home_fs::before_rename(path);
    }
    // Windows: created with an owner-only access list (`owner_only.rs`).
    #[cfg(windows)]
    {
        use std::io::Write;
        // A file a crashed process left under a reused pid is stale.
        let mut f = match crate::owner_only::create_new(tmp) {
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                crate::home_fs::remove_file(tmp)
                    .with_context(|| format!("remove {}", tmp.display()))?;
                crate::owner_only::create_new(tmp)
            }
            other => other,
        }
        .with_context(|| format!("write {}", tmp.display()))?;
        f.write_all(bytes).with_context(|| format!("write {}", tmp.display()))?;
        sync(&f, tmp)?;
    }
    crate::home_fs::rename(tmp, path).with_context(|| format!("rename to {}", path.display()))?;
    Ok(())
}

mod nested_env;
pub(crate) use nested_env::inherited_caller_scoped_keys;
#[cfg(windows)]
pub(crate) use nested_env::nested_claude_keys;
pub use nested_env::{
    CHIEF_CREDENTIAL_ENV, LAUNCH_CREDENTIAL_ENV, scrub_nested_claude_env,
    scrub_nested_claude_env_for, scrub_nested_claude_env_process, scrub_nested_claude_env_tokio,
    scrub_nested_claude_env_tokio_for,
};
pub use nested_env::{is_caller_scoped_key, is_nested_claude_key};
mod launchers;
pub use launchers::{is_subrouter_proxy, subrouter_route, verify_launchers, verify_launchers_with};
pub(crate) use launchers::{user_program, which, which_in};
mod codex_adapter;
mod discover;
pub use codex_adapter::{CODEX_ACP_PACKAGE, adapter_package_launch, resolve_adapter_package_bin};
pub use discover::{
    CHIEF_FAMILY, CHIEF_PROFILE, UNIICHAT_PROFILE, add_chief, discover_harnesses,
    discover_harnesses_from, discoverable,
};
mod peer;
pub use peer::PeerConfig;
mod save_merge;
mod start_check;
mod state_ancestor;
mod store_config;
pub use store_config::{StoreConfig, StoreMode};
mod pool;
pub use pool::{PoolConfig, spare_personal_enabled, spare_warm_enabled};
mod btw;
pub use btw::BtwConfig;
mod auto_evacuate;
mod usage_warnings;
pub use auto_evacuate::AutoEvacuateConfig;
pub use usage_warnings::{ContextLimit, FALLBACK_CONTEXT_TOKENS, UsageLimits, UsageWarningsConfig};
pub mod folder_profiles;
pub mod harness_icon;
pub mod profiles;
pub use profiles::{
    Diagnostic as ProfileDiagnostic, LoadedProfiles, ProfileMeta, ProfileSource, ProfileSources,
};
pub mod chief_builtins;
mod preset_args;
pub use preset_args::{
    Preset, SYSTEM_PROMPT_FILE, check_preset_args, check_preset_dir_name, checked_system_prompt,
    parse_preset_args, remove_preset_dir, write_system_prompt,
};

/// Stored form of a typed permission mode; exact words only, else `None` (`Ask` too),
/// read as `standard`.
pub fn normalize_permission_mode(value: &str) -> Option<&'static str> {
    match value {
        "fullAccess" | "yolo" | "full-access" | "bypassPermissions" => Some("fullAccess"),
        "standard" => Some("standard"),
        "ask" => Some("ask"),
        _ => None,
    }
}

/// `${cwd}`, `${home}`, `${model}`, `~/`.
pub fn expand_env_value(
    value: &str,
    cwd: &std::path::Path,
    home: &std::path::Path,
    model: &str,
) -> String {
    let mut out = value
        .replace("${cwd}", &cwd.to_string_lossy())
        .replace("${home}", &home.to_string_lossy())
        .replace("${model}", model);
    if let Some(rest) = out.strip_prefix("~/") {
        out = format!("{}/{rest}", home.to_string_lossy());
    }
    out
}

#[cfg(test)]
mod save_merge_tests;
#[cfg(test)]
mod tests;

#[cfg(test)]
pub(crate) mod startup_seams;

/// `remoteDaemon`; circuits stay on loopback.
pub fn loopback_daemon_address(value: &str) -> Result<std::net::SocketAddr> {
    let address: std::net::SocketAddr = value
        .trim()
        .parse()
        .with_context(|| format!("remote_daemon must be a loopback host:port, not `{value}`"))?;
    anyhow::ensure!(
        address.ip().is_loopback() && address.port() != 0,
        "remote_daemon must be a loopback host:port with a port (127.0.0.1:PORT or [::1]:PORT)"
    );
    Ok(address)
}

/// `web_url` opening one session: `?session=<id>` before the fragment.
pub fn web_url_for_session(url: &str, session: &str) -> String {
    let (base, fragment) = url.split_once('#').map_or((url, None), |(b, f)| (b, Some(f)));
    let joiner = if base.contains('?') { '&' } else { '?' };
    match fragment {
        Some(f) => format!("{base}{joiner}session={session}#{f}"),
        None => format!("{base}{joiner}session={session}"),
    }
}

#[cfg(test)]
#[path = "config_web_url_tests.rs"]
mod web_url_tests;
