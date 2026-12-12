//! Keeps every Antigravity (`agy`) on this machine on one Google account: `antigravityAccount`
//! in config.json (Lawrence, 2026-12-08: "my acpmux antigravity keeps switching away from
//! aifirehose@gmail.com account").
//!
//! Every `agy`, a terminal one or an `agy acp` this daemon starts, shares one sign-in: the
//! file `~/.gemini/antigravity-cli/antigravity-oauth-token` (`{token, auth_method,
//! id_token_email}`) and the same JSON in the login keychain (service `gemini`, account
//! `antigravity`, which agy writes through `/usr/bin/security`). A running agy keeps the
//! account it started with and writes it back at each hourly token refresh, so an agy left on
//! another account moves every agy started after it onto that account, quota and all.
//!
//! The guard watches the file. A write that names the account it chose is saved as that
//! account's copy (in `<acpmux home>/agy-accounts/`, owner-only). A write that names any other
//! account (another agy's refresh, or a sign-in that picked another browser account) is undone:
//! the chosen account's copy goes back into the file and the keychain, so the next agy starts on
//! it (a running one keeps its own until it is restarted). The chosen account is the pinned one
//! unless `agy usage` says its Gemini quota is used up; then the first saved account with quota
//! left, until the pinned one resets. An account with no quota left is never chosen: when every
//! known account is out, the guard leaves the sign-in alone and a new Antigravity session is
//! refused with when the quota comes back ([`check_start`]). A running agy keeps its sign-in in
//! memory, so each Antigravity session this daemon runs whose agent started on another account
//! than the chosen one restarts once quiet and resumes its conversation
//! (`hub/agy_account_follow.rs`); a terminal `agy` is not the daemon's to restart. The guard reads
//! the quota again every [`QUOTA_TTL`], so an account that runs out moves its sessions with no
//! write. Never logs or prints a token.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

/// config.json key: the Google account every agy here should run as. Absent: the guard is off.
pub const CONFIG_KEY: &str = "antigravityAccount";
/// The shared sign-in under the home.
pub const TOKEN_FILE: &str = ".gemini/antigravity-cli/antigravity-oauth-token";
/// How long a quota reading with quota left stays good.
const QUOTA_TTL: Duration = Duration::from_secs(600);

/// What the guard does with one write of the shared sign-in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    /// Nothing: no sign-in (a sign-out), or the guard is off.
    Keep,
    /// The write names the chosen account: keep it as that account's copy.
    Save,
    /// The write names another account: put this account's copy back.
    Restore(String),
    /// Every known account is out of quota: leave it, refuse new sessions.
    Refuse,
}

/// The account to run as: `pinned` unless it is out of quota, else the first of `known` with
/// quota left (`known` holds the accounts with a saved copy and the one just written).
pub fn choose<'a>(
    pinned: &'a str,
    known: &'a [String],
    out_of_quota: &mut dyn FnMut(&str) -> bool,
) -> Option<&'a str> {
    std::iter::once(pinned)
        .chain(known.iter().map(String::as_str).filter(|a| *a != pinned))
        .find(|a| !out_of_quota(a))
}

/// [`Action`] for a write naming `written`, with copies saved for `saved`.
pub fn decide(
    written: Option<&str>,
    pinned: &str,
    saved: &[String],
    out_of_quota: &mut dyn FnMut(&str) -> bool,
) -> Action {
    let Some(written) = written else { return Action::Keep };
    let mut known = saved.to_vec();
    if !known.iter().any(|k| k == written) {
        known.push(written.to_owned());
    }
    match choose(pinned, &known, out_of_quota) {
        Some(c) if c == written => Action::Save,
        // A pinned account with no copy yet (never signed in here): nothing to put back.
        Some(c) if !saved.iter().any(|s| s == c) => Action::Keep,
        Some(c) => Action::Restore(c.to_owned()),
        None => Action::Refuse,
    }
}

/// When the Gemini quota in `agy usage --output-format json` comes back, if some bucket of a
/// Gemini group has none left; None when it has quota left (or says nothing about it).
pub fn exhausted_until(usage: &serde_json::Value) -> Option<SystemTime> {
    let groups = usage.pointer("/command/data/groups")?.as_array()?;
    groups
        .iter()
        .filter(|g| g.get("name").and_then(|n| n.as_str()).is_some_and(|n| n.contains("Gemini")))
        .flat_map(|g| g.get("buckets").and_then(|b| b.as_array()).into_iter().flatten())
        .filter(|b| b.get("remaining_fraction").and_then(|f| f.as_f64()).is_some_and(|f| f <= 0.0))
        .map(|b| {
            b.get("reset_time")
                .and_then(|t| t.as_str())
                .and_then(|t| chrono::DateTime::parse_from_rfc3339(t).ok())
                .map(|t| SystemTime::from(t.with_timezone(&chrono::Utc)))
                .unwrap_or_else(|| SystemTime::now() + QUOTA_TTL)
        })
        .max()
}

/// The account a sign-in file's bytes name.
pub fn email_of(bytes: &[u8]) -> Option<String> {
    let v: serde_json::Value = serde_json::from_slice(bytes).ok()?;
    let email = v.get("id_token_email")?.as_str()?.trim();
    (email.contains('@') && !email.contains('/')).then(|| email.to_owned())
}

/// Reads one account's quota: `Some(until)` when used up.
pub trait QuotaProbe: Send {
    fn probe(&mut self, sign_in: &[u8]) -> Option<SystemTime>;
}

/// Writes the keychain copy of the sign-in (macOS); a no-op elsewhere.
pub trait Keychain: Send {
    fn write(&mut self, sign_in: &[u8]);
}

/// The guard's state across writes.
pub struct Guard {
    pub home: PathBuf,
    pub saved_dir: PathBuf,
    pub config: PathBuf,
    pub probe: Box<dyn QuotaProbe>,
    pub keychain: Box<dyn Keychain>,
    /// Per account: used up until, or None (quota left), and when that reading goes stale.
    quota: HashMap<String, (Option<SystemTime>, SystemTime)>,
}

/// Why a new Antigravity session is refused now, if it is.
static REFUSAL: Mutex<Option<String>> = Mutex::new(None);
/// The account each live Antigravity session's agent started on, by session id.
static STARTED: Mutex<Option<HashMap<String, String>>> = Mutex::new(None);
/// The account the guard last chose: the daemon restarts every session started on another.
static CHOSEN: std::sync::OnceLock<tokio::sync::watch::Sender<Option<String>>> =
    std::sync::OnceLock::new();

fn chosen_sender() -> &'static tokio::sync::watch::Sender<Option<String>> {
    CHOSEN.get_or_init(|| tokio::sync::watch::channel(None).0)
}

/// Follows the account the guard chooses (None until it chooses one).
pub fn chosen() -> tokio::sync::watch::Receiver<Option<String>> {
    chosen_sender().subscribe()
}

fn publish(account: &str) {
    chosen_sender().send_if_modified(|now| {
        let changed = now.as_deref() != Some(account);
        if changed {
            *now = Some(account.to_owned());
        }
        changed
    });
}

/// An agent of `meta`'s session starts now: an Antigravity one signs in with the shared sign-in
/// as it is.
pub fn note_start(meta: &crate::store::SessionMeta, profile: &crate::config::HarnessProfile) {
    if crate::config::derive_family(&meta.harness, profile) != "antigravity" {
        return;
    }
    let session = meta.id.as_str();
    let home = dirs::home_dir().unwrap_or_default();
    let account = std::fs::read(home.join(TOKEN_FILE)).ok().as_deref().and_then(email_of);
    let mut started = STARTED.lock().unwrap_or_else(|e| e.into_inner());
    let map = started.get_or_insert_with(HashMap::new);
    match account {
        Some(a) => map.insert(session.to_owned(), a),
        None => map.remove(session),
    };
}

/// Whether `session`'s agent started on another account than `account` (and so keeps it in its
/// memory, refreshing it, until it restarts).
pub fn started_elsewhere(session: &str, account: &str) -> bool {
    let started = STARTED.lock().unwrap_or_else(|e| e.into_inner());
    started.as_ref().and_then(|m| m.get(session)).is_some_and(|a| a != account)
}

/// Refuses a new Antigravity session while every known account is out of quota.
pub fn check_start(
    meta: &crate::store::SessionMeta,
    profile: &crate::config::HarnessProfile,
) -> Result<(), String> {
    refused(&crate::config::derive_family(&meta.harness, profile))
}

/// [`check_start`] for a session of `family`.
pub fn refused(family: &str) -> Result<(), String> {
    if family != "antigravity" {
        return Ok(());
    }
    match REFUSAL.lock().unwrap_or_else(|e| e.into_inner()).clone() {
        Some(why) => Err(why),
        None => Ok(()),
    }
}

fn set_refusal(why: Option<String>) {
    *REFUSAL.lock().unwrap_or_else(|e| e.into_inner()) = why;
}

impl Guard {
    pub fn new(home: PathBuf, acpmux_home: &Path) -> Self {
        Self {
            home,
            saved_dir: acpmux_home.join("agy-accounts"),
            config: acpmux_home.join("config.json"),
            probe: Box::new(UsageProbe),
            keychain: Box::new(SystemKeychain),
            quota: HashMap::new(),
        }
    }

    pub fn token_file(&self) -> PathBuf {
        self.home.join(TOKEN_FILE)
    }

    fn pinned(&self) -> Option<String> {
        let text = std::fs::read(&self.config).ok()?;
        let v: serde_json::Value = serde_json::from_slice(&text).ok()?;
        let pinned = v.get(CONFIG_KEY)?.as_str()?.trim();
        (!pinned.is_empty()).then(|| pinned.to_owned())
    }

    fn saved(&self) -> Vec<String> {
        let mut out: Vec<String> = std::fs::read_dir(&self.saved_dir)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|e| e.file_name().to_str()?.strip_suffix(".json").map(str::to_owned))
            .filter(|a| a.contains('@'))
            .collect();
        out.sort();
        out
    }

    fn copy_path(&self, account: &str) -> PathBuf {
        self.saved_dir.join(format!("{account}.json"))
    }

    fn out_of_quota(&mut self, account: &str, written: &(String, Vec<u8>)) -> bool {
        let now = SystemTime::now();
        if let Some((until, stale)) = self.quota.get(account)
            && now < *stale
        {
            return until.is_some_and(|u| now < u);
        }
        let bytes = if account == written.0 {
            Some(written.1.clone())
        } else {
            std::fs::read(self.copy_path(account)).ok()
        };
        let until = bytes.and_then(|b| self.probe.probe(&b)).filter(|u| now < *u);
        self.quota.insert(account.to_owned(), (until, until.unwrap_or(now + QUOTA_TTL)));
        until.is_some()
    }

    /// One pass over the shared sign-in as it is now.
    pub fn reconcile(&mut self) -> Action {
        let Some(pinned) = self.pinned() else {
            set_refusal(None);
            return Action::Keep;
        };
        let bytes = std::fs::read(self.token_file()).ok();
        let written = bytes.as_deref().and_then(email_of);
        let saved = self.saved();
        let current = (written.clone().unwrap_or_default(), bytes.clone().unwrap_or_default());
        let action =
            decide(written.as_deref(), &pinned, &saved, &mut |a| self.out_of_quota(a, &current));
        match &action {
            Action::Save => {
                let _ = crate::agent_login::private_dir(&self.saved_dir);
                if let Err(e) =
                    crate::agent_login::write_private(&self.copy_path(&current.0), &current.1)
                {
                    tracing::warn!(
                        "agy account guard: could not keep {}'s sign-in: {e}",
                        current.0
                    );
                }
                publish(&current.0);
                set_refusal(None);
            }
            Action::Restore(account) => match std::fs::read(self.copy_path(account)) {
                Ok(copy) => {
                    if let Err(e) = crate::agent_login::write_private(&self.token_file(), &copy) {
                        tracing::warn!("agy account guard: could not put {account} back: {e}");
                    } else {
                        self.keychain.write(&copy);
                        publish(account);
                        tracing::info!(
                            from = %current.0,
                            to = %account,
                            "agy account guard: a write moved the shared sign-in off {account}; put it back"
                        );
                    }
                    set_refusal(None);
                }
                Err(e) => tracing::warn!("agy account guard: no copy of {account}: {e}"),
            },
            Action::Refuse => {
                let back = self.quota.values().filter_map(|(u, _)| *u).min();
                let when = back
                    .map(|t| chrono::DateTime::<chrono::Utc>::from(t).to_rfc3339())
                    .unwrap_or_else(|| "later".to_owned());
                let why = format!(
                    "every Antigravity account on this machine is out of Gemini quota (pinned {pinned}); it comes back at {when}. Sign in another account with `agy` to use it."
                );
                tracing::warn!("{why}");
                set_refusal(Some(why));
            }
            Action::Keep => {}
        }
        action
    }
}

/// `agy usage --output-format json` on a copy of the sign-in, in a scratch home, so it never
/// touches the shared one. File storage only (`AGY_CLI_FORCE_FILE_TOKEN_STORAGE`).
pub struct UsageProbe;

impl QuotaProbe for UsageProbe {
    fn probe(&mut self, sign_in: &[u8]) -> Option<SystemTime> {
        let scratch = tempfile::tempdir().ok()?;
        let file = scratch.path().join(TOKEN_FILE);
        crate::agent_login::private_dir(file.parent()?).ok()?;
        crate::agent_login::write_private(&file, sign_in).ok()?;
        // bounded: `output_within` ends the child's group past 60 s.
        let out = cmux_process::Command::new("agy")
            .args(["usage", "--output-format", "json"])
            .current_dir(scratch.path())
            .env("HOME", scratch.path())
            .env("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "1")
            .stderr(cmux_process::Stdio::null())
            .output_within(Duration::from_secs(60))
            .ok()?
            .stdout;
        exhausted_until(&serde_json::from_slice(&out).ok()?)
    }
}

/// The login keychain item agy reads first (macOS): written through `/usr/bin/security`, as agy
/// writes it, with the command on stdin so the sign-in is never in an argument list.
pub struct SystemKeychain;

impl Keychain for SystemKeychain {
    #[cfg(target_os = "macos")]
    fn write(&mut self, sign_in: &[u8]) {
        use base64::Engine as _;
        let value = base64::engine::general_purpose::STANDARD.encode(sign_in);
        let line = zeroize::Zeroizing::new(format!(
            "add-generic-password -U -s gemini -a antigravity -w go-keyring-base64:{value}\n"
        ));
        let child = cmux_process::Command::new("/usr/bin/security")
            .arg("-i")
            .stdin(cmux_process::Stdio::piped())
            .stdout(cmux_process::Stdio::null())
            .stderr(cmux_process::Stdio::null())
            .spawn();
        let Ok(mut child) = child else { return };
        if let Some(mut stdin) = child.stdin.take() {
            use std::io::Write as _;
            let _ = stdin.write_all(line.as_bytes());
        }
        // bounded: `security -i` exits at the end of its stdin (closed above); past 30 s the
        // dropped `Child` ends it.
        let _ = child.wait_timeout(Duration::from_secs(30));
    }

    #[cfg(not(target_os = "macos"))]
    fn write(&mut self, _sign_in: &[u8]) {}
}

/// Runs the guard for the daemon's life: once at start, then at each change of the shared
/// sign-in's folder.
pub async fn run(acpmux_home: PathBuf) {
    let Some(home) = dirs::home_dir() else { return };
    let mut guard = Guard::new(home, &acpmux_home);
    let dir = guard.token_file().parent().map(Path::to_path_buf).unwrap_or_default();
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let name = std::ffi::OsString::from("antigravity-oauth-token");
    let watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        if let Ok(e) = event
            && !e.kind.is_access()
            && e.paths.iter().any(|p| p.file_name() == Some(name.as_os_str()))
        {
            let _ = tx.send(());
        }
    });
    let Ok(mut watcher) = watcher else { return };
    use notify::Watcher as _;
    if watcher.watch(&dir, notify::RecursiveMode::NonRecursive).is_err() {
        return;
    }
    loop {
        guard = match tokio::task::spawn_blocking(move || {
            guard.reconcile();
            guard
        })
        .await
        {
            Ok(g) => g,
            Err(_) => return,
        };
        // A write, or the quota reading going stale: an account can run out (or reset) with no
        // write at all, and the sessions on it then fail until the guard moves them.
        tokio::select! {
            got = rx.recv() => if got.is_none() { return },
            () = tokio::time::sleep(QUOTA_TTL) => {}
        }
        while rx.try_recv().is_ok() {}
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "agy_pin_tests.rs"]
mod tests;
