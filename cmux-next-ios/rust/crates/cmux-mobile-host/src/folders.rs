//! `folders` (`folders-v1`): a paired iPhone browses the folders this Mac's
//! cmux app can read (T14, Aziz 2026-12-04: "the ios app can access all folders
//! the mac can access but we should ask them for permission with a native
//! alert the first time the folder information is needed").
//!
//! The phone tells the person the first time ("“cmux” can see folders on “<Mac>”"); this
//! module is the Mac's half. A paired phone has the Mac's own reach (T45, Aziz, 2026-12-06:
//! "remove every single thing that blocks the phone from doing something on the mac.
//! Everything should be allowed by default."):
//!
//! - **The person's switch on this Mac.** Settings > Mobile > Let iPhones
//!   Browse Folders (`mobile.phoneFolderAccess`) reaches hostd as
//!   `{"type":"folder_access","enabled":bool}`. It is on until the app says
//!   otherwise; only the person turning it off on the Mac refuses an op (`off`).
//!   Turning it off forgets every phone's record of the alert ([`set_enabled`]),
//!   so each phone tells its person again once it is back on. Machines (a Mac or
//!   Linux peer) are never offered the service (`peer::need_for`).
//! - **The phone's alert, recorded here.** `grant` records that the person saw the
//!   phone's alert for this Mac (`folder-grants.json` in hostd's state folder, mode
//!   0600); `status` says whether this phone has, so it tells its person only once.
//!   A listing does not wait for it.
//! - **Never more than the Mac app can read.** hostd runs as the app's child
//!   (same user, the app as its macOS responsible process), so the system's
//!   own checks stand; a read the system refuses is `unreadable`.
//! - **Never fewer rights than the Mac app, never a prompt from a phone**
//!   (LAUNCH-NO-TCC-PROMPTS; Aziz, 2026-12-19: "the iOS app should have the same full access the
//!   Mac app has"). A folder macOS guards (`acpmux/data/protected-folders.json`: Desktop,
//!   Documents, Downloads, Pictures, Music, Movies, iCloud Drive, cloud storage, app data, other
//!   and network volumes) opens for a phone exactly when it opens for the app without asking:
//!   the app holds Full Disk Access (checked as the app's Agent permissions page does: the TCC
//!   database opens only with it) or that folder's own grant (Files & Folders: Desktop,
//!   Documents, Downloads, network volumes, and `/Volumes` with removable and network volumes
//!   both, as a share mounts there too; asked with `TCCAccessPreflight`, which never prompts,
//!   [`tcc`]). Pictures, Music, Movies, other apps' data, iCloud Drive and cloud storage (File
//!   Provider grants are per provider, which a preflight cannot name) wait for Full Disk Access.
//!   A `privacy` refusal's message names the folder and the grant. Any other protected
//!   folder lists as locked (`privacy`, with its `locked_kind` and `locked_service`) and is never
//!   touched, whatever shares it (a tab's or Chat Folder too): every path is checked a component
//!   at a time before hostd looks at it, and a stat of the protected folder itself raises no
//!   prompt. `status` and `list` say which kinds are open (`grants`) next to `full_disk`.
//! - **No escape.** A path is absolute (or `~`), has no `..`, and resolves one
//!   component at a time: each prefix and each symlink target is checked
//!   (case-insensitively, as APFS compares names) before hostd stats it, at
//!   most 40 links. The folder is opened `O_NOFOLLOW` and read from that
//!   descriptor, after its real path (`F_GETPATH`, the stored spelling) is
//!   checked again, so a component swapped for a symlink in between cannot
//!   escape.
//! - **Names, not contents.** `list` returns names, kinds, sizes and dates of
//!   one folder (at most [`MAX_ENTRIES`]; hidden items when the phone asks). A
//!   file's bytes come through `file` and `file-preview` ([`confine_file`]).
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

use crate::services::Refusal;

/// The app's per-folder privacy grants, asked without a prompt.
#[path = "tcc.rs"]
pub mod tcc;

/// The service name.
pub const SERVICE: &str = "folders";
/// The `version` capability while the person's switch is on (or not reported yet): the Mac
/// serves `folders`.
pub const CAPABILITY: &str = "folders-v1";
/// The `version` capability once the app reported the switch, on or off: without
/// [`CAPABILITY`] beside it, the switch is off on this Mac (not an older Mac).
pub const SWITCH_CAPABILITY: &str = "folders-switch-v1";
/// The longest trigger a grant records (the phone's alert, `allowed_on_iphone` or
/// `allowed_up_front`).
const MAX_TRIGGER_CHARS: usize = 64;
/// The most entries one `list` returns (folders first, then by name): one answer stays well
/// inside the 8 MiB the phone reads of it, at about 200 bytes an entry. Beyond it the listing
/// says `truncated`.
pub const MAX_ENTRIES: usize = 20_000;
/// The most entries one `list` reads from a folder before it stops (`truncated`): bounds
/// hostd's memory and time on a folder of millions of files.
const MAX_SCAN: usize = 100_000;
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

/// Whether phones may browse this Mac's folders: unless the person turned Let iPhones Browse
/// Folders off on this Mac. Before the app reports the switch it is on (T45: an approved
/// phone's switches default to on; a value the person set on the Mac is respected).
pub fn enabled() -> bool {
    switch_on(reported(), ENABLED.load(Ordering::SeqCst))
}

/// The switch as hostd reads it: on until the app reports it, then as the app says.
pub fn switch_on(reported: bool, on: bool) -> bool {
    !reported || on
}

/// Whether the app reported the switch, on or off, since hostd started.
pub fn reported() -> bool {
    REPORTED.load(Ordering::SeqCst)
}

/// The app's `folder_access` line. Off forgets every phone's record of its alert, so each
/// phone tells its person again once it is back on.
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
    capabilities_for(enabled(), crate::control::enabled())
}

/// Nothing unsupervised; [`CAPABILITY`] and [`SWITCH_CAPABILITY`] while phones may browse
/// (before the app's first `folder_access` line too); [`SWITCH_CAPABILITY`] alone once the
/// person turned it off.
pub fn capabilities_for(enabled: bool, supervised: bool) -> &'static [&'static str] {
    if !supervised {
        &[]
    } else if enabled {
        &[CAPABILITY, SWITCH_CAPABILITY]
    } else {
        &[SWITCH_CAPABILITY]
    }
}

// MARK: - Grants

/// One phone whose person saw its alert for this Mac's folders.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Grant {
    /// The phone's link device id, lowercase.
    pub phone: String,
    /// SHA-256 of the phone's identity key (hex): a re-keyed phone asks again.
    pub key: String,
    /// The phone's name as it gave it, for the person reading the record.
    #[serde(default)]
    pub name: String,
    /// What the phone said led to it (its alert, or the person's Allow up front).
    #[serde(default)]
    pub trigger: String,
    pub granted_at_ms: i64,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct GrantFile {
    v: u32,
    grants: Vec<Grant>,
}

/// The record of which phones told their person they see this Mac's folders, in one JSON
/// file. An unreadable or corrupt file records nothing (each phone tells its person again).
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
        let short = |text: &str, chars: usize| -> String {
            text.chars().filter(|c| !c.is_control()).take(chars).collect::<String>().trim().to_owned()
        };
        let (name, trigger) = (short(name, MAX_NAME_CHARS), short(trigger, MAX_TRIGGER_CHARS));
        self.with(|grants| {
            let mut next: Vec<Grant> = grants.iter().filter(|g| g.phone != phone).cloned().collect();
            next.push(Grant {
                phone: phone.clone(),
                key: key_digest(identity_key),
                name,
                trigger,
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

/// Why a path is closed to a phone: macOS guards it with a privacy prompt, and the app holds
/// neither Full Disk Access nor that folder's own grant (no prompt from a phone). Nothing else
/// closes a path (T45).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Closed {
    /// A folder macOS guards, of this kind (`documents`, `desktop`, ...).
    Privacy(&'static str),
}

impl Closed {
    /// The `privacy` refusal: the message names the folder and the exact grant (the phone knows
    /// the path it asked for).
    pub fn refusal(self) -> Refusal {
        Refusal::new("privacy", self.lock().message())
    }

    fn word(self) -> &'static str {
        "privacy"
    }

    /// The folder's kind and TCC service.
    pub fn lock(self) -> tcc::Lock {
        let Closed::Privacy(kind) = self;
        tcc::Lock::of(kind)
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

/// The guarded locations; `None` when the embedded list is invalid (a unit test parses it),
/// and then every path is closed without Full Disk Access, as hostd cannot tell which would
/// prompt.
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

/// Every kind of protected folder, once each, in the list's order.
pub fn protected_kinds() -> Vec<&'static str> {
    let mut kinds: Vec<&'static str> = Vec::new();
    for (_, kind, _) in protected().unwrap_or_default() {
        if !kinds.contains(kind) {
            kinds.push(*kind);
        }
    }
    kinds
}

/// What a phone may reach on this Mac now: the home folder (stored spelling), whether the app
/// has Full Disk Access, and which protected kinds' own grants it holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Scope {
    pub home: PathBuf,
    pub full_disk: bool,
    /// The protected kinds (`documents`, ...) whose own grants the app holds, every one of
    /// [`tcc::services`].
    pub granted: std::collections::BTreeSet<&'static str>,
    /// The account's own home folder when `HOME` names another one. macOS guards the account's
    /// Desktop, Documents and Downloads wherever `HOME` points, so those stay closed too.
    pub account_home: Option<PathBuf>,
}

/// Whether the app (hostd's responsible process) has Full Disk Access: the TCC
/// database opens only with it, and macOS never asks for it (no prompt).
fn probe_full_disk(home: &Path) -> bool {
    std::fs::File::open(home.join("Library/Application Support/com.apple.TCC/TCC.db")).is_ok()
}

/// The signed-in account's home folder from the user database, not `HOME`.
fn account_home() -> Option<PathBuf> {
    use std::ffi::CStr;
    use std::os::unix::ffi::OsStrExt;
    let mut buf = vec![0_u8; 4096];
    let mut pwd = std::mem::MaybeUninit::<libc::passwd>::uninit();
    let mut out: *mut libc::passwd = std::ptr::null_mut();
    // SAFETY: getpwuid_r writes only into `pwd` and `buf` (sized as given) and sets `out` to
    // `pwd` or null; `pw_dir` points into `buf`, read before `buf` drops.
    let rc = unsafe {
        libc::getpwuid_r(libc::getuid(), pwd.as_mut_ptr(), buf.as_mut_ptr().cast(), buf.len(), &mut out)
    };
    if rc != 0 || out.is_null() {
        return None;
    }
    // SAFETY: `out` is non-null, so `pwd` was filled; `pw_dir` is null or a C string in `buf`.
    let dir = unsafe { (*out).pw_dir };
    if dir.is_null() {
        return None;
    }
    // SAFETY: as above.
    let bytes = unsafe { CStr::from_ptr(dir) }.to_bytes();
    (!bytes.is_empty()).then(|| PathBuf::from(std::ffi::OsStr::from_bytes(bytes)))
}

impl Scope {
    /// The scope of `home`, each TCC service asked of `granted` once: [`tcc::granted`] on this
    /// Mac, a fake in tests. A kind is granted when it has services and holds all of them.
    pub fn probe(home: PathBuf, full_disk: bool, granted: impl Fn(&'static str) -> bool) -> Scope {
        let mut asked = std::collections::BTreeMap::<&'static str, bool>::new();
        let mut holds = |service: &'static str| *asked.entry(service).or_insert_with(|| granted(service));
        let granted = protected_kinds()
            .into_iter()
            .filter(|kind| {
                let services = tcc::services(kind);
                !services.is_empty() && services.iter().all(|service| holds(service))
            })
            .collect();
        Scope { home, full_disk, granted, account_home: None }
    }

    /// The same scope, the account's own home folder guarded too when it is not `home`.
    pub fn with_account_home(mut self, account: Option<PathBuf>) -> Scope {
        self.account_home = account.filter(|account| fold(account) != fold(&self.home));
        self
    }

    /// Whether a protected folder of `kind` opens now: Full Disk Access or its own grant.
    pub fn opens(&self, kind: &str) -> bool {
        self.full_disk || self.granted.contains(kind)
    }

    /// Every protected kind and whether it opens now ([`Scope::opens`]): the `grants` of
    /// `status` and `list`.
    pub fn grants(&self) -> std::collections::BTreeMap<&'static str, bool> {
        protected_kinds().into_iter().map(|kind| (kind, self.opens(kind))).collect()
    }

    /// [`Scope::current`] on the blocking pool: its probes (TCC, the TCC database) block, so an
    /// async caller never runs them on a runtime worker.
    pub async fn current_async() -> Result<Scope, Refusal> {
        tokio::task::spawn_blocking(Scope::current)
            .await
            .map_err(|_| Refusal::new("unavailable", "the folder check stopped"))?
    }

    /// This Mac's scope, the Full Disk Access and per-folder grant probes cached for 30 s.
    /// Blocking: async callers use [`Scope::current_async`].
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
        let account = account_home().and_then(|home| crate::services::stored_spelling(&home));
        let full_disk = probe_full_disk(&home) || account.as_deref().is_some_and(probe_full_disk);
        let scope = Scope::probe(home, full_disk, tcc::granted).with_account_home(account);
        *cache = Some((Instant::now(), scope.clone()));
        Ok(scope)
    }

    /// Whether `path` (absolute, normalized, no `..`) is closed to a phone: inside a protected
    /// folder whose kind does not open ([`Scope::opens`]).
    pub fn closed(&self, path: &Path) -> Option<Closed> {
        let folded = fold(path);
        // The data volume's firmlinked spelling of the same folders (`/System/Volumes/Data/Users/…`
        // is `/Users/…`): judged as the folder it is.
        let path = match folded.strip_prefix(DATA_VOLUME) {
            Some("") => "/".to_owned(),
            Some(rest) if rest.starts_with('/') => rest.to_owned(),
            _ => folded,
        };
        if self.full_disk {
            return None;
        }
        let homes: Vec<String> =
            std::iter::once(&self.home).chain(self.account_home.as_ref()).map(|h| fold(h)).collect();
        let Some(list) = protected() else { return Some(Closed::Privacy("folders macOS protects")) };
        list.iter().find_map(|(entry, kind, in_home)| {
            if self.granted.contains(kind) {
                return None;
            }
            let closed = if *in_home {
                homes.iter().any(|home| under(&path, &format!("{home}/{entry}")))
            } else {
                under(&path, entry)
            };
            closed.then_some(Closed::Privacy(kind))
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
    /// link into a protected folder is refused without hostd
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
    /// `privacy` (see [`Closed`]): shown, never opened.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locked: Option<&'static str>,
    /// A locked folder's protected kind (`documents`, ...).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locked_kind: Option<&'static str>,
    /// The TCC service whose grant opens a locked folder; absent: only Full Disk Access does.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locked_service: Option<&'static str>,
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
    /// Every protected kind and whether it opens now ([`Scope::grants`]).
    pub grants: std::collections::BTreeMap<&'static str, bool>,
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
        let closed = scope.closed(&child);
        entries.push(Entry {
            name: name.to_owned(),
            kind,
            size: (kind == "file").then(|| u64::try_from(stat.st_size).unwrap_or(0)),
            modified_ms: Some(modified_seconds(&stat).saturating_mul(1000)),
            hidden: hidden_item,
            locked: closed.map(Closed::word),
            locked_kind: closed.map(|c| c.lock().kind),
            locked_service: closed.and_then(|c| c.lock().service),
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
        grants: scope.grants(),
        entries,
        truncated,
    })
}

// MARK: - Files

/// A file of this Mac a phone reads (`file`, `file-preview`) outside the folders the Mac
/// shares with it anyway: any file the app can read, dotfiles too (T45), except inside a
/// folder macOS guards that the app may not open without asking ([`Scope::closed`]).
pub fn confine_file(scope: &Scope, requested: &str) -> Result<PathBuf, Refusal> {
    if !requested.starts_with('/') {
        return Err(Refusal::new("bad_request", "path must be absolute"));
    }
    let lexical = scope.requested(requested)?;
    scope.resolve(&lexical)
}

/// A phone's `file` path, before anything shares it: `privacy` when it names a file inside a
/// protected folder that does not open, even a tab's or a Chat Folder's (opening it would ask
/// the person on the Mac, and the phone would wait for that click). A path that is not absolute
/// passes here; the caller refuses it.
pub fn phone_may_open(scope: &Scope, requested: &str) -> Result<(), Refusal> {
    match scope.requested(requested) {
        Ok(lexical) => match scope.closed(&lexical) {
            Some(closed) => Err(closed.refusal()),
            None => Ok(()),
        },
        Err(_) => Ok(()),
    }
}

/// [`phone_may_open`] on a resolved path (its links followed).
pub fn phone_may_open_resolved(scope: &Scope, resolved: &Path) -> Result<(), Refusal> {
    match scope.closed(resolved) {
        Some(closed) => Err(closed.refusal()),
        None => Ok(()),
    }
}

/// [`confine_file`]'s check again on the opened file's real path.
pub fn confirm_opened(scope: &Scope, file: &tokio::fs::File) -> Result<(), Refusal> {
    use std::os::fd::AsRawFd;
    let real = descriptor_path(file.as_raw_fd())
        .ok_or_else(|| Refusal::new("forbidden", "cannot check the opened file"))?;
    match scope.closed(&real) {
        Some(closed) => Err(closed.refusal()),
        None => Ok(()),
    }
}

// MARK: - The service

/// Who asks: the link's phone and the identity key it proved (`auth`).
pub struct Asker<'a> {
    pub phone: &'a str,
    /// `None`: the link has no proved key (an unsupervised hostd pairs nobody).
    pub identity_key: Option<&'a str>,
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
        return Err(Refusal::new("off", "Let iPhones Browse Folders is turned off on the Mac"));
    }
    let Some(identity_key) = asker.identity_key else {
        return Err(Refusal::new("unpaired", "pair this iPhone with the Mac first"));
    };
    let op = arg(args, "op").unwrap_or("status");
    match op {
        "status" => {
            let scope = scope()?;
            Ok(json!({"v": 1, "granted": grants.holds(asker.phone, identity_key),
                      "home": scope.home.to_string_lossy(), "full_disk": scope.full_disk,
                      "grants": scope.grants()}))
        }
        "grant" => {
            let trigger = arg(args, "trigger").unwrap_or_default();
            grants.grant(
                asker.phone,
                identity_key,
                arg(args, "name").unwrap_or_default(),
                trigger,
                now_ms,
            )?;
            tracing::info!(phone = asker.phone, "a phone recorded its folder alert");
            let scope = scope()?;
            Ok(json!({"v": 1, "granted": true, "home": scope.home.to_string_lossy(),
                      "full_disk": scope.full_disk, "grants": scope.grants()}))
        }
        "revoke" => {
            let held = grants.revoke(asker.phone)?;
            tracing::info!(phone = asker.phone, held, "folder access revoked by the phone");
            Ok(json!({"v": 1, "granted": false}))
        }
        "list" => {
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
