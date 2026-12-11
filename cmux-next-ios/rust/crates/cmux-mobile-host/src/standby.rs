//! Starting cmux from a phone (cmux-next-ios/PROTOCOL.md "Starting cmux from a phone",
//! `mac-standby-v1`; SECURITY.md "Starting cmux from a phone").
//!
//! Two halves share one folder per app bundle id
//! (`~/Library/Application Support/cmux-mobile-standby/<bundle id>/`):
//!
//! - hostd, supervised by the app, owns the setting's state: on `{"type":"standby","enabled":true}`
//!   it makes the **standby key** (P-256, `standby-key`, 0600), registers its public point with the
//!   service (`PUT /v1/devices/:id/standby`) and writes `standby.json` (the service, this Mac's
//!   device id, the app path and the paired phones' identity keys); `enabled:false` unregisters
//!   and deletes both files ([`Setup`]).
//! - The helper, `cmux-mobile-host standby --bundle-id <id>`, a launchd agent of the app, holds
//!   the **standby socket** with that key while `standby.json` exists and answers each **wake**
//!   with [`Judge`]: only a fresh, unused request signed by the identity key of a phone this Mac
//!   paired opens cmux, in the background and never activated (`open -g -j`). It holds no
//!   account credential: no Stack token, no Mac identity key, no phone credential.
//!
//! The helper's socket loop is in `standby_helper.rs`.

use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// What the standby key signs to open the standby socket. `space` is the build space header value
/// (empty for stable and nightly).
pub fn standby_message(mac_device_id: &str, space: &str, issued_at_ms: i64) -> Vec<u8> {
    format!("cmux-mobile standby v1\n{mac_device_id}\n{space}\n{issued_at_ms}").into_bytes()
}

/// What a phone's identity key signs to ask this Mac to start cmux.
pub fn wake_message(mac_device_id: &str, phone_device_id: &str, issued_at_ms: i64, nonce: &str) -> Vec<u8> {
    format!("cmux-mobile wake v1\n{mac_device_id}\n{phone_device_id}\n{issued_at_ms}\n{nonce}").into_bytes()
}

/// How far a wake's `issuedAtMs` may be from this Mac's clock, either way.
pub const WAKE_SKEW_MS: i64 = 120_000;
/// How long a nonce is remembered (longer than the skew window, so a replay is always caught).
pub const NONCE_MEMORY_MS: i64 = 600_000;
/// The shortest time between two wakes from one phone.
pub const PER_PHONE_GAP_MS: i64 = 20_000;
/// At most this many wakes judged `starting` in an hour.
pub const STARTS_PER_HOUR: usize = 12;
/// `wakes.jsonl` keeps this many lines.
pub const WAKE_LOG_LINES: usize = 200;

pub const KEY_FILE: &str = "standby-key";
pub const CONFIG_FILE: &str = "standby.json";
pub const WAKE_LOG_FILE: &str = "wakes.jsonl";

/// `~/Library/Application Support/cmux-mobile-standby/<bundle id>`.
pub fn default_dir(home: &Path, bundle_id: &str) -> PathBuf {
    home.join("Library/Application Support/cmux-mobile-standby").join(bundle_id)
}

/// A bundle id the folder may be named after: a plain reverse-DNS name, nothing that climbs out.
pub fn valid_bundle_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 155
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
        && !id.starts_with('.')
        && !id.contains("..")
}

/// One paired phone, as `standby.json` lists it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StandbyPhone {
    pub id: String,
    #[serde(default)]
    pub name: String,
    pub identity_key: String,
}

/// `standby.json`: what the helper needs, no secret.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StandbyConfig {
    pub version: u32,
    pub base_url: String,
    #[serde(default)]
    pub build_space: Option<String>,
    pub device_id: String,
    /// The `.app` bundle to open.
    pub app: String,
    pub phones: Vec<StandbyPhone>,
}

impl StandbyConfig {
    pub fn read(dir: &Path) -> Option<Self> {
        let text = std::fs::read(dir.join(CONFIG_FILE)).ok()?;
        serde_json::from_slice::<Self>(&text).ok().filter(|config| config.version == 1)
    }

    pub fn write(&self, dir: &Path) -> std::io::Result<()> {
        ensure_dir(dir)?;
        let data = serde_json::to_vec_pretty(self).map_err(std::io::Error::other)?;
        write_private(&dir.join(CONFIG_FILE), &data)
    }

    /// The phones of a `devices` line: phones only (a paired machine never starts cmux here).
    pub fn phones_of(trust: &crate::pairing::DeviceTrust) -> Vec<StandbyPhone> {
        trust
            .devices
            .iter()
            .filter(|device| !device.kind.is_machine() && is_point(&device.identity_key))
            .map(|device| StandbyPhone {
                id: device.id.to_lowercase(),
                name: device.name.chars().filter(|c| !c.is_control()).take(64).collect(),
                identity_key: device.identity_key.to_lowercase(),
            })
            .collect()
    }
}

fn is_point(hex: &str) -> bool {
    hex.len() == 130 && hex.starts_with("04") && hex.bytes().all(|b| b.is_ascii_hexdigit())
}

/// The folder, 0700.
pub fn ensure_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Writes `path` through a 0600 temporary file and a rename.
fn write_private(path: &Path, data: &[u8]) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    let _ = std::fs::remove_file(&tmp);
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(&tmp)?;
    file.write_all(data)?;
    file.sync_all()?;
    std::fs::rename(&tmp, path)
}

/// The standby key: a P-256 key in PKCS#8, made once and kept in `standby-key` (0600).
pub struct StandbyKey {
    pair: ring::signature::EcdsaKeyPair,
}

impl std::fmt::Debug for StandbyKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StandbyKey").field("public", &self.public_hex()).finish_non_exhaustive()
    }
}

impl StandbyKey {
    /// The key in `dir`, made now when there is none (or an unreadable one).
    pub fn load_or_create(dir: &Path) -> std::io::Result<Self> {
        if let Some(key) = Self::load(dir) {
            return Ok(key);
        }
        let rng = ring::rand::SystemRandom::new();
        let pkcs8 = ring::signature::EcdsaKeyPair::generate_pkcs8(
            &ring::signature::ECDSA_P256_SHA256_FIXED_SIGNING,
            &rng,
        )
        .map_err(|_| std::io::Error::other("no randomness for the standby key"))?;
        ensure_dir(dir)?;
        write_private(&dir.join(KEY_FILE), pkcs8.as_ref())?;
        Self::load(dir).ok_or_else(|| std::io::Error::other("the new standby key does not load"))
    }

    /// The key in `dir`, if it holds a usable one.
    pub fn load(dir: &Path) -> Option<Self> {
        let pkcs8 = std::fs::read(dir.join(KEY_FILE)).ok()?;
        let pair = ring::signature::EcdsaKeyPair::from_pkcs8(
            &ring::signature::ECDSA_P256_SHA256_FIXED_SIGNING,
            &pkcs8,
            &ring::rand::SystemRandom::new(),
        )
        .ok()?;
        Some(Self { pair })
    }

    /// The public point, X9.63 uncompressed, lowercase hex.
    pub fn public_hex(&self) -> String {
        use ring::signature::KeyPair;
        crate::seal::hex(self.pair.public_key().as_ref())
    }

    /// Raw `r || s` over `message`, lowercase hex.
    pub fn sign_hex(&self, message: &[u8]) -> Option<String> {
        let signature = self.pair.sign(&ring::rand::SystemRandom::new(), message).ok()?;
        Some(crate::seal::hex(signature.as_ref()))
    }

    /// The `X-Cmux-Standby` header for opening the socket at `issued_at_ms`.
    pub fn header(&self, mac_device_id: &str, space: &str, issued_at_ms: i64) -> Option<String> {
        let signature = self.sign_hex(&standby_message(mac_device_id, space, issued_at_ms))?;
        Some(format!("v1 {issued_at_ms} {signature}"))
    }
}

/// Removes the key and `standby.json` (the setting is off); `wakes.jsonl` stays as the record.
pub fn clear(dir: &Path) {
    let _ = std::fs::remove_file(dir.join(CONFIG_FILE));
    let _ = std::fs::remove_file(dir.join(KEY_FILE));
}

/// A phone's wake request as the service forwards it.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WakeRequest {
    pub phone_device_id: String,
    pub issued_at_ms: i64,
    pub nonce: String,
    pub signature: String,
}

/// What the helper answers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WakeResult {
    Starting,
    Running,
    Refused,
}

/// Why a wake was refused (PROTOCOL.md's table).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Refusal {
    NotPaired,
    BadSignature,
    Stale,
    Replayed,
    RateLimited,
    AppMissing,
    LaunchFailed,
}

/// The verdict on one wake.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// Every check passed: open the app (unless it already runs).
    Open,
    Refused(Refusal),
}

/// The checks a wake passes before anything runs, in PROTOCOL.md's order. Keeps the nonces it saw
/// (10 minutes) and each phone's and the hour's starts in memory: a restarted helper forgets them,
/// which the 120 s freshness window and the service's per-user limit bound.
#[derive(Debug, Default)]
pub struct Judge {
    nonces: HashMap<String, i64>,
    last_by_phone: HashMap<String, i64>,
    starts: VecDeque<i64>,
}

impl Judge {
    pub fn new() -> Self {
        Self::default()
    }

    /// Judges `request` for this Mac at `now_ms`. A request that passes the signature and freshness
    /// checks spends its nonce whatever happens next.
    pub fn judge(&mut self, config: &StandbyConfig, request: &WakeRequest, now_ms: i64) -> Verdict {
        let phone_id = request.phone_device_id.to_lowercase();
        let Some(phone) = config.phones.iter().find(|phone| phone.id.eq_ignore_ascii_case(&phone_id)) else {
            return Verdict::Refused(Refusal::NotPaired);
        };
        let message = wake_message(&config.device_id, &phone_id, request.issued_at_ms, &request.nonce);
        if request.nonce.len() != 32
            || !crate::pairing::verify(&phone.identity_key, &message, &request.signature)
        {
            return Verdict::Refused(Refusal::BadSignature);
        }
        if (now_ms - request.issued_at_ms).abs() > WAKE_SKEW_MS {
            return Verdict::Refused(Refusal::Stale);
        }
        self.nonces.retain(|_, at| now_ms - *at < NONCE_MEMORY_MS);
        if self.nonces.contains_key(&request.nonce) {
            return Verdict::Refused(Refusal::Replayed);
        }
        self.nonces.insert(request.nonce.clone(), now_ms);
        if self.last_by_phone.get(&phone_id).is_some_and(|last| now_ms - last < PER_PHONE_GAP_MS) {
            return Verdict::Refused(Refusal::RateLimited);
        }
        while self.starts.front().is_some_and(|at| now_ms - at >= 3_600_000) {
            self.starts.pop_front();
        }
        if self.starts.len() >= STARTS_PER_HOUR {
            return Verdict::Refused(Refusal::RateLimited);
        }
        self.last_by_phone.insert(phone_id, now_ms);
        Verdict::Open
    }

    /// Counts an actual start against the hour's limit.
    pub fn started(&mut self, now_ms: i64) {
        self.starts.push_back(now_ms);
    }
}

/// One line of `wakes.jsonl`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WakeRecord {
    pub at_ms: i64,
    pub phone_device_id: String,
    pub name: String,
    pub result: WakeResult,
    pub reason: Option<Refusal>,
}

/// Appends `record` to `wakes.jsonl`, keeping the newest [`WAKE_LOG_LINES`].
pub fn append_wake(dir: &Path, record: &WakeRecord) -> std::io::Result<()> {
    ensure_dir(dir)?;
    let path = dir.join(WAKE_LOG_FILE);
    let mut lines: Vec<String> = std::fs::read_to_string(&path)
        .unwrap_or_default()
        .lines()
        .filter(|line| !line.trim().is_empty())
        .map(str::to_owned)
        .collect();
    lines.push(serde_json::to_string(record).map_err(std::io::Error::other)?);
    let keep = lines.len().saturating_sub(WAKE_LOG_LINES);
    let mut text = lines[keep..].join("\n");
    text.push('\n');
    write_private(&path, text.as_bytes())
}

/// The newest line of `wakes.jsonl`.
pub fn last_wake(dir: &Path) -> Option<WakeRecord> {
    let text = std::fs::read_to_string(dir.join(WAKE_LOG_FILE)).ok()?;
    text.lines().rev().find_map(|line| serde_json::from_str(line).ok())
}

/// The command that opens `app` in the background: hidden and never activated, as `open -g -j`.
pub fn open_command(app: &Path) -> (String, Vec<String>) {
    ("/usr/bin/open".to_owned(), vec!["-g".into(), "-j".into(), app.to_string_lossy().into_owned()])
}

/// The executable folder of `app` (`<app>/Contents/MacOS/`): a process whose path starts with it
/// runs this app.
pub fn executable_dir(app: &Path) -> PathBuf {
    app.join("Contents/MacOS")
}

/// Whether some process runs an executable inside `app` (its `Contents/MacOS/`, resolved: the OS
/// reports a process's path with links resolved).
pub fn app_running(app: &Path) -> bool {
    let dir = executable_dir(app);
    let dir = std::fs::canonicalize(&dir).unwrap_or(dir);
    process_paths().iter().any(|path| path.starts_with(&dir))
}

#[cfg(target_os = "macos")]
fn process_paths() -> Vec<PathBuf> {
    unsafe extern "C" {
        fn proc_listallpids(buffer: *mut libc::c_void, buffersize: libc::c_int) -> libc::c_int;
        fn proc_pidpath(pid: libc::c_int, buffer: *mut libc::c_void, buffersize: u32) -> libc::c_int;
    }
    let mut pids = vec![0 as libc::c_int; 8192];
    let bytes =
        libc::c_int::try_from(pids.len() * std::mem::size_of::<libc::c_int>()).unwrap_or(libc::c_int::MAX);
    // SAFETY: the buffer holds `bytes` bytes; the call writes at most that many and returns the count of pids.
    let count = unsafe { proc_listallpids(pids.as_mut_ptr().cast(), bytes) };
    let count = usize::try_from(count).unwrap_or(0).min(pids.len());
    let mut paths = Vec::with_capacity(count);
    let mut buffer = vec![0u8; 4096];
    for &pid in &pids[..count] {
        if pid <= 0 {
            continue;
        }
        // SAFETY: the buffer holds 4096 bytes (PROC_PIDPATHINFO_MAXSIZE); the call NUL-terminates within it.
        let len = unsafe { proc_pidpath(pid, buffer.as_mut_ptr().cast(), 4096) };
        if let Ok(len) = usize::try_from(len)
            && len > 0
        {
            use std::os::unix::ffi::OsStrExt;
            paths.push(PathBuf::from(std::ffi::OsStr::from_bytes(&buffer[..len.min(buffer.len())])));
        }
    }
    paths
}

#[cfg(not(target_os = "macos"))]
fn process_paths() -> Vec<PathBuf> {
    // `/proc/<pid>/exe` (tests on Linux); nothing elsewhere.
    let Ok(entries) = std::fs::read_dir("/proc") else { return Vec::new() };
    entries
        .filter_map(Result::ok)
        .filter(|entry| entry.file_name().to_string_lossy().bytes().all(|b| b.is_ascii_digit()))
        .filter_map(|entry| std::fs::read_link(entry.path().join("exe")).ok())
        .collect()
}

#[cfg(test)]
#[path = "standby_tests.rs"]
mod tests;
