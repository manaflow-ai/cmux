//! Tools few people use, downloaded on first use (CMUX-570, app size). A NIGHTLY's signed app
//! ships `Contents/Resources/bin/cmux-mobile-host` (the iPhone host, which runs only while Allow
//! iPhone Connections is on) as a link to `cmux`, and the pin `Contents/Resources/tool-packs.json`
//! (scripts/cmux-next/tool-packs.py split):
//!
//! ```json
//! {"version": 1, "tools": {"cmux-mobile-host": {
//!   "url": "https://files-next.cmux.com/tool-packs/<sha>/cmux-mobile-host.tar.zst",
//!   "sha256": "<the pack's>", "size": 3757692,
//!   "file_sha256": "<the tool's own>", "file_size": 10698624}}}
//! ```
//!
//! `cmux` run under a pinned tool's name ([`run_as`], from main's folded hosts) puts the tool in
//! the user's cache once, at `<cache>/<pack sha256>/<name>`, and runs it as its child with the
//! same arguments and standard streams, passing on SIGTERM and SIGHUP and exiting with its status,
//! so every caller (the app's `IPhoneHostService`, scripts) runs `bin/<name>` as before. The first run downloads the pack with the language packs' installer
//! ([`crate::language_packs::install`]: `files-next.cmux.com` only, no redirect, 120 s, exactly
//! the pinned size and SHA-256, unpacked into a private folder and renamed into place), then checks
//! the tool's own size and SHA-256 against the pin before it marks it executable. The tool keeps
//! the Developer ID signature it was signed with inside the app (the split runs after the inner
//! code is signed); the pin it is checked against is sealed by the app's signature.
//!
//! An app without the pin, or a pin without the name, has the tool in `bin/` itself: nothing here
//! runs. The daemon admits a peer as the bundled iPhone host by its path
//! ([`verified`], `server/origin_gate.rs`), so the cached copy must still hash to the pin.

use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use serde::Deserialize;

use crate::language_packs::{self, Code};

/// The pin's file name in `Contents/Resources`.
pub const PIN_NAME: &str = "tool-packs.json";
/// The tools a pin may name: the names `cmux` answers to (main's `run_folded_host`).
/// `cmux-cloud-v2-bridge` (cloud-ts/apps/cmux-bridge, a `bun build --compile` executable) is about
/// 85 MB installed, 86 of them Bun's own runtime, and 29 MB packed: the app downloads it the first
/// time Cloud starts (CMUX-570).
pub const TOOLS: [&str; 2] = ["cmux-mobile-host", CLOUD_V2_BRIDGE];
/// The Cloud v2 bridge's name (acpmux `config::discover::CLOUD_V2_BRIDGE_BIN`).
pub const CLOUD_V2_BRIDGE: &str = "cmux-cloud-v2-bridge";
/// The `cmux` the Cloud v2 bridge runs (`cloud-ts` `cmuxCli`). It looks beside its own executable,
/// which is the cache folder once it comes from a pack, so the app's `bin/cmux` is named for it.
const CMUX_CLI_ENV: &str = "CMUX_CLI";
/// Overrides the cache folder (tests, and a person who wants it elsewhere); absolute.
pub const CACHE_ENV: &str = "CMUX_TOOL_PACKS_CACHE";
/// The only pin version this build reads.
const PIN_VERSION: u32 = 1;
/// The largest pin read; the real one is a few hundred bytes per tool.
const PIN_READ_LIMIT: u64 = 64 * 1024;
/// The largest tool a pin may name.
const TOOL_SIZE_LIMIT: u64 = 512 * 1024 * 1024;
/// A pack folder no run of any app used for this long is removed when another tool is put in
/// place: each NIGHTLY whose tool changed leaves one, and the cache must not grow with every update.
const UNUSED: Duration = Duration::from_secs(24 * 60 * 60);
/// Touched on every run of a pack's tool (its mtime is the last use).
const USED: &str = ".used";
/// The installer's unfinished folders and downloads (`language_packs::install`).
const PARTIAL: &str = ".partial-";
/// A `.partial-*` this old is no live run's.
const STALE_PARTIAL: Duration = Duration::from_secs(60 * 60);
/// The exit status when the tool cannot be had (sysexits `EX_UNAVAILABLE`).
pub const UNAVAILABLE: i32 = 69;

/// The pin the build writes into the signed app.
#[derive(Debug, Clone, Deserialize)]
struct Pin {
    version: u32,
    #[serde(default)]
    tools: BTreeMap<String, Tool>,
}

/// One tool's pinned pack.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Tool {
    pub url: String,
    pub sha256: String,
    pub size: u64,
    pub file_sha256: String,
    pub file_size: u64,
}

impl Tool {
    /// The language packs' installer's view of this pack (strings only, no Chromium pak).
    fn pack(&self) -> language_packs::Pack {
        language_packs::Pack {
            url: self.url.clone(),
            sha256: self.sha256.clone(),
            size: self.size,
            chromium: None,
            strings: true,
        }
    }

    fn well_formed(&self) -> bool {
        language_packs::is_sha256(&self.sha256)
            && language_packs::is_sha256(&self.file_sha256)
            && self.size > 0
            && self.size <= TOOL_SIZE_LIMIT
            && self.file_size > 0
            && self.file_size <= TOOL_SIZE_LIMIT
            && language_packs::allowed_url(&self.url)
    }
}

/// Why a tool cannot be had, with the sentence a person reads (it names no path).
pub fn message(code: Code) -> &'static str {
    match code {
        Code::Offline => {
            "cmux could not download this part of the app and will try again next time."
        }
        Code::Verify => "The downloaded part of the app did not match what this cmux expects.",
        Code::BadManifest => "This version of cmux lists a part of the app it cannot use.",
        Code::Io => "cmux could not save this part of the app on this Mac.",
    }
}

/// The pin's tool `name` in `bytes`: `Ok(None)` when the pin does not name it, an error when the
/// pin is not one this build reads or the tool is not well formed.
fn parse(bytes: &[u8], name: &str) -> Result<Option<Tool>, Code> {
    let pin: Pin = serde_json::from_slice(bytes).map_err(|_| Code::BadManifest)?;
    if pin.version != PIN_VERSION {
        return Err(Code::BadManifest);
    }
    let Some(tool) = pin.tools.get(name) else { return Ok(None) };
    if !TOOLS.contains(&name) || !tool.well_formed() {
        return Err(Code::BadManifest);
    }
    Ok(Some(tool.clone()))
}

/// The pin beside `bin_dir` (`Contents/Resources/bin` -> `Contents/Resources/tool-packs.json`):
/// its tool `name`, `Ok(None)` when there is no pin or it does not name the tool.
pub fn pinned(bin_dir: &Path, name: &str) -> Result<Option<Tool>, Code> {
    let Some(resources) = bin_dir.parent() else { return Ok(None) };
    let file = match std::fs::File::open(resources.join(PIN_NAME)) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(Code::Io),
    };
    let mut bytes = Vec::with_capacity(
        file.metadata()
            .ok()
            .and_then(|meta| usize::try_from(meta.len().min(PIN_READ_LIMIT)).ok())
            .unwrap_or(512),
    );
    file.take(PIN_READ_LIMIT.saturating_add(1)).read_to_end(&mut bytes).map_err(|_| Code::Io)?;
    if bytes.len() as u64 > PIN_READ_LIMIT {
        return Err(Code::BadManifest);
    }
    parse(&bytes, name)
}

/// The tool packs' cache: `CMUX_TOOL_PACKS_CACHE` when absolute, else `~/Library/Caches/cmux-next/
/// tool-packs` on macOS and `${XDG_CACHE_HOME:-~/.cache}/cmux/tool-packs` elsewhere.
pub fn cache_dir() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os(CACHE_ENV).map(PathBuf::from).filter(|p| p.is_absolute()) {
        return Some(path);
    }
    let home = std::env::var_os("HOME").map(PathBuf::from).filter(|p| p.is_absolute())?;
    let base = if cfg!(target_os = "macos") {
        home.join("Library").join("Caches")
    } else {
        std::env::var_os("XDG_CACHE_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .unwrap_or_else(|| home.join(".cache"))
    };
    Some(base.join(cmux_config::NEXT_DIR).join("tool-packs"))
}

/// Where `tool` named `name` is once it is in `cache`.
pub fn tool_path(cache: &Path, tool: &Tool, name: &str) -> PathBuf {
    cache.join(&tool.sha256).join(name)
}

const HASH_BUF_BYTES: usize = 512 * 1024;

std::thread_local! {
    static HASH_BUF: std::cell::RefCell<Vec<u8>> = const { std::cell::RefCell::new(Vec::new()) };
}

fn digest_matches_hex(digest: &[u8], expected_hex: &str) -> bool {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let expected = expected_hex.as_bytes();
    if expected.len() != digest.len().saturating_mul(2) {
        return false;
    }
    for (index, &byte) in digest.iter().enumerate() {
        let hi = HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
        let lo = HEX.get(usize::from(byte & 0x0F)).copied().unwrap_or(b'0');
        let pos = index.saturating_mul(2);
        if expected.get(pos) != Some(&hi) || expected.get(pos.saturating_add(1)) != Some(&lo) {
            return false;
        }
    }
    true
}

fn open_pin_file(path: &Path, expected_size: u64) -> std::io::Result<std::fs::File> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        let _ = expected_size;
        std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(path)
    }
    #[cfg(not(unix))]
    {
        let meta = std::fs::symlink_metadata(path)?;
        if !meta.is_file() || meta.len() != expected_size {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "size mismatch"));
        }
        std::fs::File::open(path)
    }
}

/// Whether the file at `path` is the pinned tool: a regular file of the pinned size whose SHA-256
/// is the pinned one.
pub fn matches_pin(path: &Path, tool: &Tool) -> bool {
    use sha2::{Digest as _, Sha256};
    let Ok(mut file) = open_pin_file(path, tool.file_size) else {
        return false;
    };
    let Ok(meta) = file.metadata() else { return false };
    if !meta.is_file() || meta.len() != tool.file_size {
        return false;
    }
    let mut hasher = Sha256::new();
    let ok = HASH_BUF.with(|cell| {
        let mut guard = cell.borrow_mut();
        if guard.len() < HASH_BUF_BYTES {
            guard.resize(HASH_BUF_BYTES, 0);
        }
        let buffer = guard.as_mut_slice();
        let mut total = 0u64;
        loop {
            match file.read(buffer) {
                Ok(0) => break total == tool.file_size,
                Ok(read) => {
                    total = total.saturating_add(read as u64);
                    if total > tool.file_size {
                        break false;
                    }
                    hasher.update(buffer.get(..read).unwrap_or_default());
                }
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                Err(_) => break false,
            }
        }
    });
    ok && digest_matches_hex(&hasher.finalize(), &tool.file_sha256)
}

/// The tool `name` in `cache`, put there first when it is not: downloaded, checked against the
/// pin and marked executable (0755). A folder already marked complete is answered without a
/// network or a hash (the installer checked it; the daemon checks again before it trusts it).
pub fn ensure(cache: &Path, tool: &Tool, name: &str) -> Result<PathBuf, Code> {
    let root = cache.join(&tool.sha256);
    let path = root.join(name);
    let complete = language_packs::is_complete(&root);
    let existing_meta = if complete {
        std::fs::symlink_metadata(&path).ok().filter(std::fs::Metadata::is_file)
    } else {
        None
    };
    if let Some(meta) = existing_meta {
        set_executable_from_meta(&path, &meta)?;
    } else {
        if complete {
            // A whole folder whose tool is gone or changed type: made again.
            let _ = std::fs::remove_dir_all(&root);
        }
        let installed = language_packs::install(cache, &tool.pack())?;
        let installed_path = installed.join(name);
        if !matches_pin(&installed_path, tool) {
            let _ = std::fs::remove_dir_all(&installed);
            return Err(Code::Verify);
        }
        prune(cache, &tool.sha256, SystemTime::now());
        set_executable(&path)?;
    }
    // The last use, for prune; a failure only makes the folder look older.
    touch_used(&root.join(USED));
    Ok(path)
}

fn touch_used(used_path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt as _;
        if let Ok(c_path) = std::ffi::CString::new(used_path.as_os_str().as_bytes()) {
            // SAFETY: `c_path` is a valid NUL-terminated path and a NULL timespec sets mtime/atime to now.
            if unsafe { libc::utimensat(libc::AT_FDCWD, c_path.as_ptr(), std::ptr::null(), 0) } == 0
            {
                return;
            }
        }
    }
    let _ = std::fs::File::create(used_path);
}

fn set_executable(path: &Path) -> Result<(), Code> {
    let meta = std::fs::metadata(path).map_err(|_| Code::Io)?;
    set_executable_from_meta(path, &meta)
}

fn set_executable_from_meta(path: &Path, meta: &std::fs::Metadata) -> Result<(), Code> {
    use std::os::unix::fs::PermissionsExt as _;
    if meta.permissions().mode() & 0o777 == 0o755 {
        return Ok(());
    }
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).map_err(|_| Code::Io)
}

/// Removes from `cache` each pack folder but `keep` that no run used within [`UNUSED`] at `now`
/// (its `.used`, else the folder's own mtime). Links are never followed; a failure is left for
/// the next install. A `.partial-*` an installer left (a run killed mid-download) goes after an hour.
pub fn prune(cache: &Path, keep: &str, now: SystemTime) {
    let Ok(entries) = std::fs::read_dir(cache) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        if name.starts_with(PARTIAL) {
            let stale = entry
                .metadata()
                .and_then(|meta| meta.modified())
                .ok()
                .and_then(|modified| now.duration_since(modified).ok())
                .is_some_and(|age| age > STALE_PARTIAL);
            if stale {
                let path = entry.path();
                let _ = std::fs::remove_dir_all(&path).or_else(|_| std::fs::remove_file(&path));
            }
            continue;
        }
        if name == keep || !language_packs::is_sha256(name) {
            continue;
        }
        if !entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            continue;
        }
        let path = entry.path();
        let used = std::fs::metadata(path.join(USED))
            .or_else(|_| std::fs::symlink_metadata(&path))
            .and_then(|meta| meta.modified())
            .ok();
        let unused =
            used.and_then(|used| now.duration_since(used).ok()).is_some_and(|age| age > UNUSED);
        if unused {
            let _ = std::fs::remove_dir_all(&path);
        }
    }
}

/// A checked tool file: its real path, device, inode, size, mtime and ctime.
type Key = (PathBuf, u64, u64, u64, i64, i64, i64, i64);

/// The pinned tool `name` of the app whose `bin` folder is `bin_dir`, by real path, when it is in
/// the cache and its bytes hash to the pin: what the daemon admits as that tool
/// (`server/origin_gate.rs`). Nothing is downloaded. The hash is read again whenever the file's
/// device, inode, size, mtime or ctime changed since the last check; any failure is `None`.
pub fn verified(bin_dir: &Path, name: &str) -> Option<PathBuf> {
    use std::sync::Mutex;
    static CHECKED: Mutex<Option<Key>> = Mutex::new(None);
    verified_in(&cache_dir()?, bin_dir, name, &CHECKED)
}

/// [`verified`] with the cache and the last check given.
fn verified_in(
    cache: &Path,
    bin_dir: &Path,
    name: &str,
    checked: &std::sync::Mutex<Option<Key>>,
) -> Option<PathBuf> {
    use std::os::unix::fs::MetadataExt as _;
    let tool = pinned(bin_dir, name).ok()??;
    let path = std::fs::canonicalize(tool_path(cache, &tool, name)).ok()?;
    let meta = std::fs::symlink_metadata(&path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let key: Key = (
        path.clone(),
        meta.dev(),
        meta.ino(),
        meta.size(),
        meta.mtime(),
        meta.mtime_nsec(),
        meta.ctime(),
        meta.ctime_nsec(),
    );
    let mut checked = checked.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if checked.as_ref() == Some(&key) {
        return Some(path);
    }
    if !matches_pin(&path, &tool) {
        return None;
    }
    *checked = Some(key);
    Some(path)
}

/// `cmux` run as `bin/<name>`: `None` when `name` is no tool `cmux` answers to (the caller goes
/// on as `cmux`), else the tool's exit status (128 + the signal that ended it), or
/// [`UNAVAILABLE`] when it could not be had. The tool runs as this process's child with the same
/// arguments, environment and standard streams; a SIGTERM or SIGHUP sent to this process is passed
/// on to it. (A child, not an exec: a cmux crate starts processes through `cmux_process` only,
/// scripts/cmux-next/check-no-raw-spawn.py.)
pub fn run_as(name: &str, exe: &Path) -> Option<i32> {
    if !TOOLS.contains(&name) {
        return None;
    }
    let bin_dir = exe.parent()?;
    let failed = |code: Code| {
        eprintln!("{name}: {} ({})", message(code), code.wire_name());
        Some(UNAVAILABLE)
    };
    let tool = match pinned(bin_dir, name) {
        Ok(Some(tool)) => tool,
        // A link to cmux with no pin for it: nothing to run.
        Ok(None) => return failed(Code::BadManifest),
        Err(code) => return failed(code),
    };
    let Some(cache) = cache_dir() else { return failed(Code::Io) };
    let path = match ensure(&cache, &tool, name) {
        Ok(path) => path,
        Err(code) => return failed(code),
    };
    let mut args = std::env::args_os();
    let argv0 = args.next().unwrap_or_else(|| name.into());
    let mut command = cmux_process::Command::new(&path);
    command.arg0(argv0).args(args);
    if name == CLOUD_V2_BRIDGE && std::env::var_os(CMUX_CLI_ENV).is_none() {
        command.env(CMUX_CLI_ENV, bin_dir.join("cmux"));
    }
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(error) => {
            eprintln!("{name}: could not start the downloaded tool: {error}");
            return Some(UNAVAILABLE);
        }
    };
    forward_signals(child.id());
    match child.wait() {
        Ok(status) => {
            use std::os::unix::process::ExitStatusExt as _;
            Some(
                status
                    .code()
                    .or_else(|| status.signal().map(|signal| 128_i32.saturating_add(signal)))
                    .unwrap_or(1),
            )
        }
        Err(error) => {
            eprintln!("{name}: lost the downloaded tool: {error}");
            Some(UNAVAILABLE)
        }
    }
}

/// The child [`forward`] passes signals to (0: none yet).
static CHILD: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(0);

/// Passes SIGTERM and SIGHUP on to the child `pid` (the app stops its iPhone host with SIGTERM).
fn forward_signals(pid: u32) {
    let Ok(pid) = i32::try_from(pid) else { return };
    CHILD.store(pid, std::sync::atomic::Ordering::SeqCst);
    for signal in [libc::SIGTERM, libc::SIGHUP] {
        // SAFETY: `forward` is async-signal-safe (an atomic load and kill(2)); the action is
        // zeroed and then filled in, as sigaction(2) asks.
        unsafe {
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = forward as *const () as libc::sighandler_t;
            action.sa_flags = libc::SA_RESTART;
            libc::sigemptyset(&raw mut action.sa_mask);
            libc::sigaction(signal, &raw const action, std::ptr::null_mut());
        }
    }
}

extern "C" fn forward(signal: libc::c_int) {
    let pid = CHILD.load(std::sync::atomic::Ordering::SeqCst);
    if pid > 0 {
        // SAFETY: kill(2) is async-signal-safe.
        unsafe {
            libc::kill(pid, signal);
        }
    }
}

#[cfg(test)]
#[path = "tool_packs/tests.rs"]
mod tests;
