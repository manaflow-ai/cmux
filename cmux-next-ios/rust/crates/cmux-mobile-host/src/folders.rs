//! `folders` (`folders-v1`): a paired iPhone browses the folders this Mac's
//! cmux app can read (T14, Aziz 2026-12-04: "the ios app can access all folders
//! the mac can access but we should ask them for permission with a native
//! alert the first time the folder information is needed").
//!
//! The phone asks the person ("Allow “cmux” to see folders on “<Mac>”?"); this
//! module is the Mac's half, and it decides on its own what a phone gets:
//!
//! - **The person's switch on this Mac.** Settings > Mobile > Let iPhones
//!   Browse Folders (`mobile.phoneFolderAccess`) reaches hostd as
//!   `{"type":"folder_access","enabled":bool}`. Until that line, and while it is
//!   off, every op is refused `off` and `version` lists only
//!   [`SWITCH_CAPABILITY`] (once the line came) or nothing. Turning it off
//!   forgets every phone's grant ([`set_enabled`]): a kill switch.
//! - **A grant per phone, recorded here.** `list` needs a grant this Mac holds
//!   for that phone's device id and identity key (`folder-grants.json` in
//!   hostd's state folder, mode 0600). The phone sends `grant` only after the
//!   person's Allow (`trigger` `allowed_on_iphone`, or `allowed_up_front` for
//!   their Allow for every Mac in onboarding or Settings); a phone that never
//!   asked, a removed phone (`drop_phone`) and a re-keyed phone are refused
//!   `not_granted`. Machines (a Mac or Linux peer) are never offered the
//!   service (`peer::need_for`).
//! - **Never more than the Mac app can read.** hostd runs as the app's child
//!   (same user, the app as its macOS responsible process), so the system's
//!   own checks stand; a read the system refuses is `unreadable`.
//! - **No macOS privacy prompt from a phone** (LAUNCH-NO-TCC-PROMPTS). The
//!   folders macOS guards (`acpmux/data/protected-folders.json`: Desktop,
//!   Documents, Downloads, Pictures, Music, Movies, iCloud Drive, cloud
//!   storage, app data, other and network volumes) are opened only while the
//!   app has Full Disk Access, which hostd checks the way the app's Agent
//!   permissions page does (opening the TCC database: refused, never asked).
//!   Otherwise they list as locked (`privacy`) and are never touched: every
//!   path is checked a component at a time before hostd looks at it, and a
//!   stat of the protected folder itself raises no prompt.
//! - **Credential and settings trees never** (`.ssh`, `.gnupg`, `.aws`,
//!   `.azure`, `.kube`, `.docker`, `.config`, `.password-store`, `Library`;
//!   `services::SENSITIVE_HOME_TREES`): listed as locked (`private`), never
//!   entered, whatever the switch, the grant or Full Disk Access say.
//! - **No escape.** A path is absolute (or `~`), has no `..`, and resolves one
//!   component at a time: each prefix and each symlink target is checked
//!   (case-insensitively, as APFS compares names) before hostd stats it, at
//!   most 40 links. The folder is opened `O_NOFOLLOW` and read from that
//!   descriptor, after its real path (`F_GETPATH`, the stored spelling) is
//!   checked again, so a component swapped for a symlink in between cannot
//!   escape.
//! - **Names, not contents.** `list` returns names, kinds, sizes and dates of
//!   one folder (at most [`MAX_ENTRIES`]). A file's bytes come only through
//!   `file-preview` ([`confine_file`]), which also refuses any path with a
//!   hidden (dot) component, so `~/.netrc`, `.env` and `.git` stay on the Mac.
//!
//! Values (paths, names) are never logged: only ops, counts and refusal codes.

use std::ffi::{CStr, CString, OsString};
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use bytes::Bytes;
use cmux_mobile_link::link::ChannelSender;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::services::{Refusal, SENSITIVE_HOME_TREES};

/// The service name.
pub const SERVICE: &str = "folders";
/// The `version` capability while the person's switch is on: the Mac serves `folders`.
pub const CAPABILITY: &str = "folders-v1";
/// The `version` capability once the app reported the switch, on or off: without
/// [`CAPABILITY`] beside it, the switch is off on this Mac (not an older Mac).
pub const SWITCH_CAPABILITY: &str = "folders-switch-v1";
/// A grant's trigger: the person's Allow in the phone's alert for this Mac.
pub const ALLOWED_ON_IPHONE: &str = "allowed_on_iphone";
/// A grant's trigger: the person allowed every Mac up front (onboarding, Settings).
pub const ALLOWED_UP_FRONT: &str = "allowed_up_front";
/// The triggers a grant takes; any other is not the person's action.
pub const TRIGGERS: [&str; 2] = [ALLOWED_ON_IPHONE, ALLOWED_UP_FRONT];
/// The most entries one `list` returns (folders first, then by name).
pub const MAX_ENTRIES: usize = 2_000;
/// The most entries one `list` reads from a folder before it stops (`truncated`).
const MAX_SCAN: usize = 20_000;
/// Symlinks one path may follow.
const MAX_LINKS: usize = 40;
/// The longest path a phone may send.
const MAX_PATH_BYTES: usize = 4_096;
/// The longest phone name kept in the record.
const MAX_NAME_CHARS: usize = 64;
/// macOS `UF_HIDDEN` (`sys/stat.h`): Finder hides the item.
#[cfg(target_vendor = "apple")]
const UF_HIDDEN: u32 = 0x0000_8000;

static ENABLED: AtomicBool = AtomicBool::new(false);
static REPORTED: AtomicBool = AtomicBool::new(false);

/// Whether the person's switch is on (the app's `folder_access`).
pub fn enabled() -> bool {
    ENABLED.load(Ordering::SeqCst)
}

/// Whether the app reported the switch, on or off, since hostd started.
pub fn reported() -> bool {
    REPORTED.load(Ordering::SeqCst)
}

/// The app's `folder_access` line. Off forgets every phone's grant: the switch
/// is a kill switch, and each phone asks its person again once it is back on.
pub fn set_enabled(on: bool) {
    ENABLED.store(on, Ordering::SeqCst);
    REPORTED.store(true, Ordering::SeqCst);
    if !on {
        let forgotten = grants().forget_all();
        if forgotten > 0 {
            tracing::info!(forgotten, "folder access off: every phone's grant forgotten");
        }
    }
}

/// What `version` lists for folders now, from this hostd's switch and whether an
/// app supervises it (only a supervised hostd pairs phones).
pub fn capabilities() -> &'static [&'static str] {
    capabilities_for(reported(), enabled(), crate::control::enabled())
}

/// Nothing unsupervised or before the app's first `folder_access` line;
/// [`SWITCH_CAPABILITY`] once it came; [`CAPABILITY`] with it while it is on.
pub fn capabilities_for(reported: bool, enabled: bool, supervised: bool) -> &'static [&'static str] {
    if !supervised {
        &[]
    } else if enabled {
        &[CAPABILITY, SWITCH_CAPABILITY]
    } else if reported {
        &[SWITCH_CAPABILITY]
    } else {
        &[]
    }
}

// MARK: - Grants

/// One phone this Mac lets browse its folders.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Grant {
    /// The phone's link device id, lowercase.
    pub phone: String,
    /// SHA-256 of the phone's identity key (hex): a re-keyed phone asks again.
    pub key: String,
    /// The phone's name as it gave it, for the person reading the record.
    #[serde(default)]
    pub name: String,
    /// Which of the person's actions granted it ([`TRIGGERS`]).
    #[serde(default)]
    pub trigger: String,
    pub granted_at_ms: i64,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct GrantFile {
    v: u32,
    grants: Vec<Grant>,
}

/// The record of which phones may browse this Mac's folders, in one JSON file.
/// An unreadable or corrupt file grants nothing (fail closed).
pub struct Grants {
    path: PathBuf,
    state: Mutex<Option<Vec<Grant>>>,
}

fn key_digest(identity_key: &str) -> String {
    let digest = Sha256::digest(identity_key.trim().to_ascii_lowercase().as_bytes());
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

impl Grants {
    /// The record kept at `path`.
    pub fn at(path: PathBuf) -> Self {
        Self { path, state: Mutex::new(None) }
    }

    fn with<T>(&self, body: impl FnOnce(&mut Vec<Grant>) -> T) -> T {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let grants = state.get_or_insert_with(|| match std::fs::read(&self.path) {
            Ok(data) => {
                serde_json::from_slice::<GrantFile>(&data).map(|file| file.grants).unwrap_or_else(|_| {
                    tracing::warn!("folder-grants.json is unreadable: no phone holds a folder grant");
                    Vec::new()
                })
            }
            Err(_) => Vec::new(),
        });
        body(grants)
    }

    fn persist(&self, grants: &[Grant]) -> Result<(), Refusal> {
        let fail =
            |what: &str| Refusal::new("unavailable", format!("could not {what} this Mac's folder grants"));
        if let Some(parent) = self.path.parent() {
            std::fs::create_dir_all(parent).map_err(|_| fail("create"))?;
        }
        let data =
            serde_json::to_vec(&GrantFile { v: 1, grants: grants.to_vec() }).map_err(|_| fail("encode"))?;
        let tmp = self.path.with_extension("json.tmp");
        {
            use std::io::Write;
            use std::os::unix::fs::OpenOptionsExt;
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&tmp)
                .map_err(|_| fail("write"))?;
            file.write_all(&data).map_err(|_| fail("write"))?;
        }
        std::fs::rename(&tmp, &self.path).map_err(|_| fail("save"))
    }

    /// Whether phone `phone` with `identity_key` holds a grant.
    pub fn holds(&self, phone: &str, identity_key: &str) -> bool {
        let (phone, key) = (phone.to_ascii_lowercase(), key_digest(identity_key));
        self.with(|grants| grants.iter().any(|g| g.phone == phone && g.key == key))
    }

    /// Records the person's grant for this phone (replacing an older one of that phone).
    pub fn grant(
        &self,
        phone: &str,
        identity_key: &str,
        name: &str,
        trigger: &str,
        now_ms: i64,
    ) -> Result<(), Refusal> {
        let phone = phone.to_ascii_lowercase();
        let name: String = name
            .chars()
            .filter(|c| !c.is_control())
            .take(MAX_NAME_CHARS)
            .collect::<String>()
            .trim()
            .to_owned();
        self.with(|grants| {
            let mut next: Vec<Grant> = grants.iter().filter(|g| g.phone != phone).cloned().collect();
            next.push(Grant {
                phone: phone.clone(),
                key: key_digest(identity_key),
                name,
                trigger: trigger.to_owned(),
                granted_at_ms: now_ms,
            });
            self.persist(&next)?;
            *grants = next;
            Ok(())
        })
    }

    /// Forgets this phone's grant; whether it held one.
    pub fn revoke(&self, phone: &str) -> Result<bool, Refusal> {
        let phone = phone.to_ascii_lowercase();
        self.with(|grants| {
            if !grants.iter().any(|g| g.phone == phone) {
                return Ok(false);
            }
            let next: Vec<Grant> = grants.iter().filter(|g| g.phone != phone).cloned().collect();
            self.persist(&next)?;
            *grants = next;
            Ok(true)
        })
    }

    /// Forgets every grant (the switch turned off); how many there were.
    pub fn forget_all(&self) -> usize {
        self.with(|grants| {
            let count = grants.len();
            if count > 0 && self.persist(&[]).is_ok() {
                grants.clear();
            } else if count > 0 {
                // The file could not be emptied: nothing counts in this run either.
                grants.clear();
                let _ = std::fs::remove_file(&self.path);
            }
            count
        })
    }

    /// Every grant, for the person reading the record.
    pub fn list(&self) -> Vec<Grant> {
        self.with(|grants| grants.clone())
    }
}

/// This hostd's record (`<state>/folder-grants.json`).
pub fn grants() -> &'static Grants {
    static GRANTS: OnceLock<Grants> = OnceLock::new();
    GRANTS.get_or_init(|| Grants::at(crate::config::default_state_dir().join("folder-grants.json")))
}

/// The owner removed this phone (`drop_phone`): its folder grant goes with it.
pub fn forget_phone(phone: &str) {
    if let Ok(true) = grants().revoke(phone) {
        tracing::info!("a removed phone's folder grant forgotten");
    }
}

// MARK: - Scope

/// Why a path is closed to a phone.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Closed {
    /// A credential or settings tree of home: never.
    Private,
    /// A folder macOS guards with a privacy prompt, while the app has no Full Disk Access.
    Privacy(&'static str),
}

impl Closed {
    fn refusal(self) -> Refusal {
        match self {
            Closed::Private => Refusal::new("forbidden", "cmux never shows this folder on iPhone"),
            Closed::Privacy(kind) => Refusal::new(
                "privacy",
                format!(
                    "macOS protects this folder ({kind}); give cmux Full Disk Access on this Mac to see it"
                ),
            ),
        }
    }

    fn word(self) -> &'static str {
        match self {
            Closed::Private => "private",
            Closed::Privacy(_) => "privacy",
        }
    }
}

#[derive(Deserialize)]
struct ProtectedEntry {
    path: String,
    kind: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ProtectedList {
    in_home: Vec<ProtectedEntry>,
    roots: Vec<ProtectedEntry>,
}

/// The one protected-folder list of every layer (LAUNCH-NO-TCC-PROMPTS).
const PROTECTED_FOLDERS_JSON: &str =
    include_str!("../../../../../cmux-tui/crates/acpmux/data/protected-folders.json");

/// One guarded location: `(lowercase path relative to home or absolute, kind, in home)`.
type Protected = (String, &'static str, bool);

/// The guarded locations; `None` when the
/// embedded list is invalid (a unit test parses it), and then every path is closed.
fn protected() -> Option<&'static [Protected]> {
    static LIST: OnceLock<Option<Vec<Protected>>> = OnceLock::new();
    LIST.get_or_init(|| {
        let list: ProtectedList = serde_json::from_str(PROTECTED_FOLDERS_JSON).ok()?;
        let leak = |kind: String| -> &'static str { Box::leak(kind.into_boxed_str()) };
        let mut out = Vec::new();
        for entry in list.in_home {
            out.push((entry.path.to_lowercase(), leak(entry.kind), true));
        }
        for entry in list.roots {
            out.push((entry.path.to_lowercase(), leak(entry.kind), false));
        }
        Some(out)
    })
    .as_deref()
}

/// macOS's data volume, where the firmlinked folders (`/Users`, `/Applications`, …) also show.
const DATA_VOLUME: &str = "/system/volumes/data";

/// Lowercase, as APFS compares names (case-insensitive; `to_lowercase` also folds
/// the Kelvin sign and its kin onto ASCII).
fn fold(path: &Path) -> String {
    String::from_utf8_lossy(path.as_os_str().as_bytes()).to_lowercase()
}

fn under(path: &str, root: &str) -> bool {
    path == root || (path.starts_with(root) && path.as_bytes().get(root.len()) == Some(&b'/'))
}

/// What a phone may reach on this Mac now: the home folder (stored spelling) and
/// whether the app has Full Disk Access.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Scope {
    pub home: PathBuf,
    pub full_disk: bool,
}

/// Whether the app (hostd's responsible process) has Full Disk Access: the TCC
/// database opens only with it, and macOS never asks for it (no prompt).
fn probe_full_disk(home: &Path) -> bool {
    std::fs::File::open(home.join("Library/Application Support/com.apple.TCC/TCC.db")).is_ok()
}

impl Scope {
    /// This Mac's scope, the Full Disk Access probe cached for 30 s.
    pub fn current() -> Result<Scope, Refusal> {
        static CACHE: Mutex<Option<(Instant, Scope)>> = Mutex::new(None);
        let mut cache = CACHE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, scope)) = cache.as_ref()
            && at.elapsed() < Duration::from_secs(30)
        {
            return Ok(scope.clone());
        }
        let home = std::env::var_os("HOME")
            .filter(|h| !h.is_empty())
            .map(PathBuf::from)
            .and_then(|home| crate::services::stored_spelling(&home))
            .ok_or_else(|| Refusal::new("unavailable", "this Mac's home folder is unknown"))?;
        let scope = Scope { full_disk: probe_full_disk(&home), home };
        *cache = Some((Instant::now(), scope.clone()));
        Ok(scope)
    }

    /// Whether `path` (absolute, normalized, no `..`) is closed to a phone.
    pub fn closed(&self, path: &Path) -> Option<Closed> {
        let folded = fold(path);
        // The data volume's firmlinked spelling of the same folders (`/System/Volumes/Data/Users/…`
        // is `/Users/…`): judged as the folder it is.
        let path = match folded.strip_prefix(DATA_VOLUME) {
            Some("") => "/".to_owned(),
            Some(rest) if rest.starts_with('/') => rest.to_owned(),
            _ => folded,
        };
        let home = fold(&self.home);
        for tree in SENSITIVE_HOME_TREES {
            if under(&path, &format!("{home}/{}", tree.to_lowercase())) {
                return Some(Closed::Private);
            }
        }
        let Some(list) = protected() else { return Some(Closed::Private) };
        if self.full_disk {
            return None;
        }
        list.iter().find_map(|(entry, kind, in_home)| {
            let root = if *in_home { format!("{home}/{entry}") } else { entry.clone() };
            under(&path, &root).then_some(Closed::Privacy(kind))
        })
    }

    /// The phone's path as a normalized absolute path: `/…`, `~` or `~/…`; no `..`,
    /// no NUL, at most 4 KiB.
    pub fn requested(&self, text: &str) -> Result<PathBuf, Refusal> {
        if text.is_empty() || text.len() > MAX_PATH_BYTES || text.contains('\0') {
            return Err(Refusal::new("bad_request", "a folder path is absolute and short"));
        }
        let raw = if text == "~" {
            self.home.clone()
        } else if let Some(rest) = text.strip_prefix("~/") {
            self.home.join(rest)
        } else if text.starts_with('/') {
            PathBuf::from(text)
        } else {
            return Err(Refusal::new("bad_request", "a folder path starts with / or ~"));
        };
        let mut out = PathBuf::from("/");
        for component in raw.components() {
            match component {
                Component::RootDir | Component::CurDir => {}
                Component::Normal(name) => out.push(name),
                Component::ParentDir => return Err(Refusal::new("bad_request", "a path with .. is refused")),
                Component::Prefix(_) => return Err(Refusal::new("bad_request", "not a path on this Mac")),
            }
        }
        Ok(out)
    }

    /// `path` with its symlinks resolved, one component at a time: each prefix and
    /// each link target is checked ([`Scope::closed`]) before it is looked at, so a
    /// link into a credential tree or a protected folder is refused without hostd
    /// (or macOS on its behalf) ever looking inside.
    pub fn resolve(&self, path: &Path) -> Result<PathBuf, Refusal> {
        enum Step {
            Name(OsString),
            Up,
        }
        let names = |path: &Path| -> Vec<Step> {
            path.components()
                .filter_map(|c| match c {
                    Component::Normal(name) => Some(Step::Name(name.to_os_string())),
                    Component::ParentDir => Some(Step::Up),
                    _ => None,
                })
                .collect()
        };
        let mut pending: Vec<Step> = names(path);
        pending.reverse();
        let mut out = PathBuf::from("/");
        if let Some(closed) = self.closed(&out) {
            return Err(closed.refusal());
        }
        let mut links = 0usize;
        while let Some(step) = pending.pop() {
            let name = match step {
                Step::Up => {
                    out.pop();
                    continue;
                }
                Step::Name(name) => name,
            };
            let next = out.join(&name);
            if let Some(closed) = self.closed(&next) {
                return Err(closed.refusal());
            }
            let metadata = std::fs::symlink_metadata(&next).map_err(io_refusal)?;
            if !metadata.file_type().is_symlink() {
                out = next;
                continue;
            }
            links += 1;
            if links > MAX_LINKS {
                return Err(Refusal::new("bad_request", "too many symbolic links"));
            }
            let target = std::fs::read_link(&next).map_err(io_refusal)?;
            if target.is_absolute() {
                out = PathBuf::from("/");
            }
            let mut steps = names(&target);
            steps.reverse();
            pending.extend(steps);
        }
        Ok(out)
    }
}

fn io_refusal(error: std::io::Error) -> Refusal {
    match error.kind() {
        std::io::ErrorKind::NotFound => Refusal::new("not_found", "no such folder on this Mac"),
        std::io::ErrorKind::PermissionDenied => {
            Refusal::new("unreadable", "cmux on this Mac can't read this folder")
        }
        _ => match error.raw_os_error() {
            Some(libc::ENOTDIR) => Refusal::new("not_a_folder", "not a folder"),
            Some(libc::ELOOP) => Refusal::new("forbidden", "the folder changed while it was opened"),
            Some(libc::EPERM) => Refusal::new("unreadable", "cmux on this Mac can't read this folder"),
            _ => Refusal::new("io", "could not read the folder"),
        },
    }
}

// MARK: - Listing

/// One item of a listed folder.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Entry {
    pub name: String,
    /// `folder`, `file`, `link` (a symlink, not followed) or `other`.
    pub kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modified_ms: Option<i64>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub hidden: bool,
    /// `private` or `privacy` (see [`Closed`]): shown, never opened.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locked: Option<&'static str>,
}

/// One `list` answer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Listing {
    pub v: u32,
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent: Option<String>,
    pub home: String,
    pub full_disk: bool,
    pub entries: Vec<Entry>,
    pub truncated: bool,
}

struct Dir(*mut libc::DIR);

impl Drop for Dir {
    fn drop(&mut self) {
        // SAFETY: the stream came from fdopendir and is closed once, here.
        unsafe { libc::closedir(self.0) };
    }
}

/// The real path of an open descriptor, as the filesystem stores it.
fn descriptor_path(fd: libc::c_int) -> Option<PathBuf> {
    #[cfg(target_vendor = "apple")]
    {
        use std::os::unix::ffi::OsStringExt;
        let mut buffer = vec![0u8; libc::PATH_MAX as usize];
        // SAFETY: F_GETPATH writes at most PATH_MAX bytes into `buffer`, which holds PATH_MAX bytes.
        if unsafe { libc::fcntl(fd, libc::F_GETPATH, buffer.as_mut_ptr()) } == -1 {
            return None;
        }
        let end = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
        buffer.truncate(end);
        Some(PathBuf::from(OsString::from_vec(buffer)))
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        std::fs::read_link(format!("/proc/self/fd/{fd}")).ok()
    }
}

fn modified_seconds(stat: &libc::stat) -> i64 {
    stat.st_mtime
}

fn is_hidden(name: &str, stat: &libc::stat) -> bool {
    #[cfg(target_vendor = "apple")]
    if stat.st_flags & UF_HIDDEN != 0 {
        return true;
    }
    let _ = stat;
    name.starts_with('.')
}

/// Lists folder `resolved` (from [`Scope::resolve`]) as this Mac stores it:
/// opened `O_NOFOLLOW`, its real path checked again, then read from that
/// descriptor. Hidden items only with `hidden`.
pub fn list_folder(scope: &Scope, resolved: &Path, hidden: bool) -> Result<Listing, Refusal> {
    let c_path = CString::new(resolved.as_os_str().as_bytes())
        .map_err(|_| Refusal::new("bad_request", "a folder path has no NUL"))?;
    // SAFETY: a valid NUL-terminated path; the descriptor is owned by `Dir` below.
    let fd = unsafe {
        libc::open(
            c_path.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK,
        )
    };
    if fd < 0 {
        return Err(io_refusal(std::io::Error::last_os_error()));
    }
    let Some(real) = descriptor_path(fd) else {
        // SAFETY: `fd` is open and owned here.
        unsafe { libc::close(fd) };
        return Err(Refusal::new("forbidden", "cannot check the opened folder"));
    };
    if let Some(closed) = scope.closed(&real) {
        // SAFETY: `fd` is open and owned here.
        unsafe { libc::close(fd) };
        return Err(closed.refusal());
    }
    // SAFETY: `fd` is an open directory descriptor; fdopendir takes ownership.
    let stream = unsafe { libc::fdopendir(fd) };
    if stream.is_null() {
        let error = std::io::Error::last_os_error();
        // SAFETY: fdopendir failed, so `fd` is still ours to close.
        unsafe { libc::close(fd) };
        return Err(io_refusal(error));
    }
    let dir = Dir(stream);
    // SAFETY: `dir.0` is an open stream.
    let dir_fd = unsafe { libc::dirfd(dir.0) };
    let mut entries = Vec::new();
    let mut scanned = 0usize;
    let mut truncated = false;
    loop {
        // SAFETY: `dir.0` is an open stream; the entry is read before the next call.
        let entry = unsafe { libc::readdir(dir.0) };
        if entry.is_null() {
            break;
        }
        scanned += 1;
        if scanned > MAX_SCAN {
            truncated = true;
            break;
        }
        // SAFETY: d_name is NUL-terminated within the entry readdir returned.
        let raw = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) };
        let Ok(name) = raw.to_str() else { continue };
        if name == "." || name == ".." {
            continue;
        }
        // SAFETY: a zeroed stat is a valid out-parameter.
        let mut stat: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: `dir_fd` is the stream's descriptor and `raw` a NUL-terminated name in it.
        if unsafe { libc::fstatat(dir_fd, raw.as_ptr(), &mut stat, libc::AT_SYMLINK_NOFOLLOW) } != 0 {
            continue;
        }
        let hidden_item = is_hidden(name, &stat);
        if hidden_item && !hidden {
            continue;
        }
        let format = stat.st_mode & libc::S_IFMT;
        let kind = if format == libc::S_IFDIR {
            "folder"
        } else if format == libc::S_IFREG {
            "file"
        } else if format == libc::S_IFLNK {
            "link"
        } else {
            "other"
        };
        let child = real.join(name);
        entries.push(Entry {
            name: name.to_owned(),
            kind,
            size: (kind == "file").then(|| u64::try_from(stat.st_size).unwrap_or(0)),
            modified_ms: Some(modified_seconds(&stat).saturating_mul(1000)),
            hidden: hidden_item,
            locked: scope.closed(&child).map(Closed::word),
        });
    }
    entries.sort_by(|a, b| {
        (a.kind != "folder", a.name.to_lowercase(), &a.name).cmp(&(
            b.kind != "folder",
            b.name.to_lowercase(),
            &b.name,
        ))
    });
    if entries.len() > MAX_ENTRIES {
        entries.truncate(MAX_ENTRIES);
        truncated = true;
    }
    let text = |path: &Path| String::from_utf8_lossy(path.as_os_str().as_bytes()).into_owned();
    Ok(Listing {
        v: 1,
        parent: real.parent().map(text),
        path: text(&real),
        home: text(&scope.home),
        full_disk: scope.full_disk,
        entries,
        truncated,
    })
}

// MARK: - File previews under the grant

/// A file a phone holding the folder grant may preview, beyond the workspace
/// folders: inside the scope, and with no hidden (dot) component anywhere in its
/// path, so dotfiles (`~/.netrc`, `.env`, `.git`) never leave the Mac this way.
pub fn confine_file(scope: &Scope, requested: &str) -> Result<PathBuf, Refusal> {
    if !requested.starts_with('/') {
        return Err(Refusal::new("bad_request", "path must be absolute"));
    }
    let lexical = scope.requested(requested)?;
    refuse_hidden(&lexical)?;
    let resolved = scope.resolve(&lexical)?;
    refuse_hidden(&resolved)?;
    Ok(resolved)
}

/// [`confine_file`]'s check again on the opened file's real path.
pub fn confirm_opened(scope: &Scope, file: &tokio::fs::File) -> Result<(), Refusal> {
    use std::os::fd::AsRawFd;
    let real = descriptor_path(file.as_raw_fd())
        .ok_or_else(|| Refusal::new("forbidden", "cannot check the opened file"))?;
    if let Some(closed) = scope.closed(&real) {
        return Err(closed.refusal());
    }
    refuse_hidden(&real)
}

fn refuse_hidden(path: &Path) -> Result<(), Refusal> {
    let hidden = path
        .components()
        .any(|c| matches!(c, Component::Normal(name) if name.as_bytes().first() == Some(&b'.')));
    if hidden { Err(Refusal::new("forbidden", "hidden files stay on the Mac")) } else { Ok(()) }
}

// MARK: - The service

/// Who asks: the link's phone and the identity key it proved (`auth`).
pub struct Asker<'a> {
    pub phone: &'a str,
    /// `None`: the link has no proved key (an unsupervised hostd pairs nobody).
    pub identity_key: Option<&'a str>,
}

/// Whether this link's phone may preview a file under its folder grant now.
pub fn phone_holds_grant(asker: &Asker<'_>) -> bool {
    enabled() && asker.identity_key.is_some_and(|key| grants().holds(asker.phone, key))
}

fn arg<'a>(args: &'a Value, name: &str) -> Option<&'a str> {
    args.get(name).and_then(Value::as_str)
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// One op's answer: what goes to the phone as one data frame (then `eof`).
pub fn answer(
    on: bool,
    grants: &Grants,
    scope: impl FnOnce() -> Result<Scope, Refusal>,
    asker: &Asker<'_>,
    args: &Value,
    now_ms: i64,
) -> Result<Value, Refusal> {
    if !on {
        return Err(Refusal::new("off", "Let iPhones Browse Folders is off on this Mac"));
    }
    let Some(identity_key) = asker.identity_key else {
        return Err(Refusal::new("unpaired", "pair this iPhone with the Mac first"));
    };
    let op = arg(args, "op").unwrap_or("status");
    match op {
        "status" => {
            let scope = scope()?;
            Ok(json!({"v": 1, "granted": grants.holds(asker.phone, identity_key),
                      "home": scope.home.to_string_lossy(), "full_disk": scope.full_disk}))
        }
        "grant" => {
            let trigger = arg(args, "trigger").unwrap_or_default();
            let Some(trigger) = TRIGGERS.into_iter().find(|t| *t == trigger) else {
                return Err(Refusal::new("bad_request", "a folder grant is the person's Allow on the phone"));
            };
            grants.grant(
                asker.phone,
                identity_key,
                arg(args, "name").unwrap_or_default(),
                trigger,
                now_ms,
            )?;
            tracing::info!(phone = asker.phone, trigger, "folder access granted to a phone");
            let scope = scope()?;
            Ok(
                json!({"v": 1, "granted": true, "home": scope.home.to_string_lossy(), "full_disk": scope.full_disk}),
            )
        }
        "revoke" => {
            let held = grants.revoke(asker.phone)?;
            tracing::info!(phone = asker.phone, held, "folder access revoked by the phone");
            Ok(json!({"v": 1, "granted": false}))
        }
        "list" => {
            if !grants.holds(asker.phone, identity_key) {
                return Err(Refusal::new(
                    "not_granted",
                    "allow cmux to see folders on this Mac on your iPhone first",
                ));
            }
            let scope = scope()?;
            let requested = scope.requested(arg(args, "path").unwrap_or("~"))?;
            let resolved = scope.resolve(&requested)?;
            let hidden = matches!(arg(args, "hidden"), Some("1" | "true"));
            let listing = list_folder(&scope, &resolved, hidden)?;
            tracing::info!(
                entries = listing.entries.len(),
                truncated = listing.truncated,
                "folder listed for a phone"
            );
            serde_json::to_value(listing).map_err(|_| Refusal::new("unavailable", "could not encode"))
        }
        _ => Err(Refusal::new("bad_request", "folders ops are status, grant, revoke and list")),
    }
}

/// Serves one `folders` channel: one JSON frame, then `eof`.
pub async fn serve(asker: Asker<'_>, args: &Value, sender: &ChannelSender) -> Result<(), Refusal> {
    let phone = asker.phone.to_owned();
    let key = asker.identity_key.map(str::to_owned);
    let args = args.clone();
    let reply = tokio::task::spawn_blocking(move || {
        let asker = Asker { phone: &phone, identity_key: key.as_deref() };
        answer(enabled(), grants(), Scope::current, &asker, &args, now_ms())
    })
    .await
    .map_err(|_| Refusal::new("unavailable", "the folder read stopped"))??;
    let body = serde_json::to_vec(&reply).map_err(|_| Refusal::new("unavailable", "could not encode"))?;
    sender.send(Bytes::from(body)).await.map_err(|_| Refusal::new("closed", "phone channel closed"))
}

#[cfg(test)]
#[path = "folders_tests.rs"]
mod tests;
