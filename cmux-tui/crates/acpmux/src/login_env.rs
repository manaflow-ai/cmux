//! The login shell's environment, as a person's terminal has it.
//!
//! Daemons started by launchd, the app, the Chief or non-login ssh lack
//! `ANTHROPIC_*`, tool PATH and rc exports ("Not logged in"). Each daemon
//! reads it (`ACPMUX_LOGIN_ENV=0` disables) and applies it to spawns only.
//!
//! Precedence: profile/preset/session, daemon, login. PATH is login-first;
//! under `CLAUDECODE`, `config::scrub_nested_claude_env` drops the session's
//! `CLAUDE*`/`ANTHROPIC_*`, so login values win.
//!
//! One shell run per start, off the request path, bounded by `TIMEOUT`.
//! `<ACPMUX_HOME>/login-env.json` (0600) caches it by a (path, size, mtime)
//! fingerprint of startup/tool-manager files, secrets by NAME only. A match
//! needing no secret skips the shell. Edits: `watch.rs` (D26), plus a spawn
//! recheck every 10 s at most.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::io::Read;
use std::path::PathBuf;
use std::sync::RwLock;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

#[cfg(test)]
mod cmux_cli_tests;
mod machine;
#[cfg(test)]
mod read_block_tests;
mod watch;
pub use watch::start as watch_startup_files;

/// The hard limit for one login shell run.
pub const TIMEOUT: Duration = Duration::from_secs(3);
/// Background read limits after a read slower than `TIMEOUT` (`settle`): a
/// once-slow shell still gets cached without a spawn asking. Nothing waits.
const SETTLE_LIMITS: [Duration; 2] = [Duration::from_secs(10), Duration::from_secs(30)];
/// How often an agent spawn may stat the startup files for a change.
const RECHECK: Duration = Duration::from_secs(10);
/// Fingerprint misses sourced files; refresh past this.
const MAX_AGE: Duration = Duration::from_secs(24 * 3600);
/// Skips rc chatter before `env -0`; random suffix per run.
const MARKER: &str = "__ACPMUX_LOGIN_ENV__";

fn run_marker() -> String {
    use sha2::{Digest, Sha256};
    let seed =
        format!("{}:{:?}:{:?}", std::process::id(), std::time::SystemTime::now(), Instant::now());
    let hex: String =
        Sha256::digest(seed.as_bytes()).iter().take(8).map(|b| format!("{b:02x}")).collect();
    format!("{MARKER}{hex}")
}
// v3 lacked `PROVIDER_KEYS`, v4 AZURE_* (Foundry Entra ID); older held
// hook-imported machine declarations.
const CACHE_VERSION: u32 = 5;

#[derive(Debug, Default, Clone)]
struct Imported {
    /// Variables the children get (see the precedence rule above).
    vars: Vec<(String, String)>,
    /// Login PATH first, then the daemon's PATH entries it did not list.
    path: Option<String>,
}

/// For `_acpmux/status` logs and `claude_auth.rs`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// Nothing resolved yet.
    None,
    /// The cache's non-secret part (its fingerprint matched).
    Cached,
    /// A login shell run finished in time.
    Shell,
    /// The shell failed or passed `TIMEOUT`; the cache (if any) stands in.
    Failed,
}

struct State {
    imported: Option<Imported>,
    outcome: Outcome,
    fingerprint: Option<String>,
    /// Names of secret variables the login shell sets (values not cached).
    secret_names: Vec<String>,
    last_check: Option<Instant>,
    /// Machine-env metadata from the last successful shell import.
    applied_machine_stamp: Option<String>,
}

static STATE: RwLock<State> = RwLock::new(State {
    imported: None,
    outcome: Outcome::None,
    fingerprint: None,
    secret_names: Vec::new(),
    last_check: None,
    applied_machine_stamp: None,
});

/// Names from `~/.config/cmux/machine-secrets.env` (`cmux cloud
/// deliver-secrets`) pass the allow-list. Own lock: it runs under `STATE`.
static DELIVERED: RwLock<Vec<String>> = RwLock::new(Vec::new());
static ENABLED: AtomicBool = AtomicBool::new(false);
static REFRESHING: AtomicBool = AtomicBool::new(false);
/// Coalesce concurrent agent starts awaiting a changed machine secret file.
static MACHINE_REFRESH: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

pub fn requested() -> bool {
    std::env::var("ACPMUX_LOGIN_ENV").as_deref() != Ok("0")
}

/// `pending`, `imported`, or `not_requested` (for `_acpmux/status`).
pub fn state(requested: bool) -> &'static str {
    let st = STATE.read().unwrap_or_else(|e| e.into_inner());
    match (&st.imported, requested) {
        (Some(_), _) => "imported",
        (None, true) if st.outcome == Outcome::Failed => "imported",
        (None, true) => "pending",
        (None, false) => "not_requested",
    }
}

/// How the last resolution went.
pub fn outcome() -> Outcome {
    STATE.read().unwrap_or_else(|e| e.into_inner()).outcome
}

/// What `begin` found and what startup should do next.
pub struct Plan {
    /// Run the login shell (in the background or awaited, see `wait`).
    pub run_shell: bool,
    /// Spawns wait (≤ `MAX_ROUNDS` x `TIMEOUT`) if Claude lacks a sign-in
    /// (env, settings, credentials; no keychain) and the cache can't serve.
    pub wait: bool,
}

/// Apply a matching cache now; say if the shell must run. Only stats and
/// file reads, never the keychain.
pub fn begin() -> Plan {
    ENABLED.store(true, Ordering::SeqCst);
    let fingerprint = fingerprint();
    let cache = load_cache().filter(|c| c.fingerprint == fingerprint);
    let mut st = STATE.write().unwrap_or_else(|e| e.into_inner());
    st.fingerprint = Some(fingerprint);
    st.last_check = Some(Instant::now());
    let Some(cache) = cache else {
        // First start, or edited startup files: spawns wait for the shell.
        return Plan { run_shell: true, wait: true };
    };
    let stale = cache.saved_at.is_none_or(|t| now_secs().saturating_sub(t) > MAX_AGE.as_secs());
    // Machine values go only to local spawns.
    let _ = machine::read();
    let machine_names = machine::names();
    let vars = cache
        .vars
        .into_iter()
        .filter(|(k, v)| !machine_names.contains(k) && storable(k, v))
        .collect();
    st.imported = Some(build(for_children(vars), cache.path));
    st.outcome = Outcome::Cached;
    st.secret_names = cache.secret_names.clone();
    drop(st);
    let missing = cache.secret_names.iter().any(|n| !daemon_has(n));
    if !missing {
        // Past MAX_AGE (sourced files): refresh in background.
        return Plan { run_shell: stale, wait: false };
    }
    // Secrets aren't cached: run the shell; wait unless Claude signs in.
    Plan { run_shell: true, wait: !crate::claude_auth::direct_sign_in() }
}

/// Daemon env has `key` for children; nested Claude keys excluded.
fn daemon_has(key: &str) -> bool {
    std::env::var_os(key).is_some()
        && !(std::env::var_os("CLAUDECODE").is_some() && crate::config::is_nested_claude_key(key))
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// No overlap: the last cache written is the newest read.
static IMPORT: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
/// Told when a login shell read ends, done or failed (`await_child_env`).
static READ_ENDED: tokio::sync::Notify = tokio::sync::Notify::const_new();
/// Ended reads; a build spanning one is rebuilt (`build_ready`).
static READS: AtomicU64 = AtomicU64::new(0);
/// One extra read catches an edit made mid-read.
const MAX_ROUNDS: usize = 2;

/// Run the login shell, one read at a time (≤ `MAX_ROUNDS` x `TIMEOUT`),
/// rereading on mid-read edits. True if children's env changed.
pub async fn import() -> bool {
    import_within(TIMEOUT).await
}

/// After a `Failed` read, reread in background with `SETTLE_LIMITS` until
/// one answers; never awaited by a spawn. Else a daemon no agent starts on
/// (image bake, idle restart) keeps no login env or `login-env.json`. True
/// if children's env changed.
pub async fn settle() -> bool {
    let mut changed = false;
    for limit in SETTLE_LIMITS {
        if outcome() != Outcome::Failed {
            break;
        }
        tracing::info!(
            limit_s = limit.as_secs(),
            "login shell env: the last read failed; reading it again in the background"
        );
        changed |= import_within(limit).await;
    }
    changed
}

/// `import`, each shell run bounded by `limit`.
async fn import_within(limit: Duration) -> bool {
    let _one = IMPORT.lock().await;
    let mut changed = false;
    for round in 1..=MAX_ROUNDS {
        // The fingerprint of the files this read sees, taken before it.
        let read = fingerprint();
        STATE.write().unwrap_or_else(|e| e.into_inner()).fingerprint = Some(read.clone());
        changed |= import_once(&read, limit).await;
        if outcome() == Outcome::Failed || fingerprint() == read {
            break;
        }
        if round == MAX_ROUNDS {
            // The shell rewrites its own rc file: accept it, no login-shell loop.
            tracing::info!(
                "shell startup files change on every read; reading them on the next edit"
            );
            STATE.write().unwrap_or_else(|e| e.into_inner()).fingerprint = Some(fingerprint());
        } else {
            tracing::info!("shell startup files changed during the read; reading them again");
        }
    }
    if outcome() == Outcome::Failed {
        // A failed read settled nothing: clear the fingerprint so `settle` and the
        // next spawn's `refresh` reread; kept, every agent lacked the login env
        // until an edit or restart.
        STATE.write().unwrap_or_else(|e| e.into_inner()).fingerprint = None;
    }
    READS.fetch_add(1, Ordering::SeqCst);
    READ_ENDED.notify_waiters();
    changed
}

/// What a child takes from the login env once built. Spawns wait on it
/// (`await_child_env`, `agent::harness_command_ready`), never over unused names.
pub(crate) struct ChildEnv<'a> {
    pub family: &'a str,
    /// Unresolved: `${env:X}` refs, Bedrock/Vertex (`allowed_with`).
    pub profile: Option<&'a BTreeMap<String, String>>,
    /// Remote: login PATH only (`apply_remote_tokio`).
    pub remote: bool,
    /// Built env changes: a set name never comes from login; a removed one may
    /// (scrubbed `ANTHROPIC_BASE_URL` comes back); see `never`. `None` unbuilt.
    pub explicit: Option<Vec<(String, Option<String>)>>,
}

impl ChildEnv<'_> {
    /// Always login-resolved, remote too (`reference_var`).
    fn refs(&self) -> Vec<String> {
        self.profile.map(crate::config::profiles::env_ref_names).unwrap_or_default()
    }

    /// Shell-only login values (`save_cache`) the child takes: refs, or names
    /// `allowed_with` passes that are a multi-provider key or base URL.
    /// Claude/Codex keys: `Plan::wait`.
    fn blocking(&self) -> Vec<String> {
        let refs = self.refs();
        missing_secret_names().into_iter().filter(|n| self.takes(n, &refs)).collect()
    }

    /// Login-received and blocking (`blocking`).
    fn takes(&self, name: &str, refs: &[String]) -> bool {
        if refs.iter().any(|r| r == name) {
            return true;
        }
        let Some(explicit) = &self.explicit else { return false };
        !self.remote
            && !explicit.iter().any(|(k, v)| k == name && v.is_some())
            && !self.never(name)
            && PROVIDER_KEYS.contains(&name)
            && allowed_with(name, "", Some(self.family), self.profile)
            && (PROVIDER_FAMILIES.contains(&self.family) || endpoint(name))
    }

    /// The plan removes `name` (`routes::UNSET_KEY`, `byo_endpoint::clears`);
    /// unlike a scrub, login can't undo it.
    fn never(&self, name: &str) -> bool {
        let Some(env) = self.profile else { return false };
        env.get(crate::routes::UNSET_KEY).is_some_and(|l| l.split(',').any(|k| k == name))
            || crate::byo_endpoint::clears(name, env)
    }

    /// Fatal blockers: base URLs, refs; the harness names missing keys.
    fn refusing(&self) -> Vec<String> {
        let refs = self.refs();
        self.blocking().into_iter().filter(|n| endpoint(n) || refs.contains(n)).collect()
    }
}

/// While `plan` takes a shell-only value, wait for the read until
/// `deadline` (`TIMEOUT` from first build); true: rebuild. A base URL or
/// ref still missing refuses, naming it, never its value.
pub(crate) async fn await_child_env(
    plan: &ChildEnv<'_>,
    deadline: tokio::time::Instant,
) -> Result<bool, String> {
    if !ENABLED.load(Ordering::SeqCst) || plan.blocking().is_empty() {
        return Ok(false);
    }
    wait_until(|| outcome() == Outcome::Cached && !plan.blocking().is_empty(), deadline).await;
    let missing = plan.refusing();
    if missing.is_empty() {
        return Ok(true);
    }
    Err(format!(
        "{} from the login shell is not available: the shell did not answer within {} s \
         (a slow shell profile). Set it in the agent's profile",
        missing.join(", "),
        TIMEOUT.as_secs()
    ))
}

/// `build`, record `explicit`, `await_child_env`; rebuild if it waited or
/// a read ended mid-build. Refusals go to `refuse`.
pub(crate) async fn build_ready<T, E>(
    plan: &mut ChildEnv<'_>,
    mut build: impl FnMut() -> Result<T, E>,
    explicit: impl Fn(&T) -> Vec<(String, Option<String>)>,
    refuse: impl Fn(String) -> E,
) -> Result<T, E> {
    build_ready_async(plan, || std::future::ready(build()), explicit, refuse).await
}

pub(crate) async fn build_ready_async<T, E, F: std::future::Future<Output = Result<T, E>>>(
    plan: &mut ChildEnv<'_>,
    mut build: impl FnMut() -> F,
    explicit: impl Fn(&T) -> Vec<(String, Option<String>)>,
    refuse: impl Fn(String) -> E,
) -> Result<T, E> {
    let deadline = tokio::time::Instant::now() + TIMEOUT;
    // Twice: a missing-ref failure has no plan yet.
    for _ in 0..2 {
        let reads = READS.load(Ordering::SeqCst);
        let built = build().await;
        plan.explicit = built.as_ref().ok().map(&explicit);
        let waited = await_child_env(plan, deadline).await.map_err(&refuse)?;
        if !waited && READS.load(Ordering::SeqCst) == reads {
            return built;
        }
    }
    build().await
}

/// Sync `build_ready` (blocking thread, no runtime), ≤ `TIMEOUT`. Free if
/// nothing waits; else waits on its own thread, never a runtime worker.
pub(crate) fn build_ready_blocking<T: Send, E: Send>(
    plan: &mut ChildEnv<'_>,
    mut build: impl FnMut() -> Result<T, E> + Send,
    explicit: impl Fn(&T) -> Vec<(String, Option<String>)> + Send,
    refuse: impl Fn(String) -> E + Sync,
) -> Result<T, E> {
    let reads = READS.load(Ordering::SeqCst);
    let built = build();
    plan.explicit = built.as_ref().ok().map(&explicit);
    if !ENABLED.load(Ordering::SeqCst)
        || (plan.blocking().is_empty() && READS.load(Ordering::SeqCst) == reads)
    {
        return built;
    }
    let refuse = &refuse;
    std::thread::scope(|scope| {
        scope
            .spawn(move || {
                let runtime =
                    tokio::runtime::Builder::new_current_thread()
                        .enable_time()
                        .build()
                        .map_err(|e| refuse(format!("cannot wait for the login shell: {e}")))?;
                runtime.block_on(build_ready(plan, build, explicit, refuse))
            })
            .join()
            .unwrap_or_else(|_| Err(refuse("the login shell wait stopped".to_owned())))
    })
}

/// Base URLs: non-secret `PROVIDER_KEYS` names.
fn endpoint(name: &str) -> bool {
    PROVIDER_KEYS.contains(&name) && !is_secret(name, "")
}

/// `wait_until` with a `limit` from now.
#[cfg(test)]
async fn wait_while(pending: impl Fn() -> bool, limit: Duration) {
    wait_until(pending, tokio::time::Instant::now() + limit).await;
}

/// While `pending`, wake per ended read.
async fn wait_until(pending: impl Fn() -> bool, deadline: tokio::time::Instant) {
    loop {
        let ended = READ_ENDED.notified();
        tokio::pin!(ended);
        // Registered before the check, so a read that ends between them still wakes it.
        ended.as_mut().enable();
        if !pending() || tokio::time::timeout_at(deadline, ended).await.is_err() {
            return;
        }
    }
}

/// One run; cache `read`, fingerprint pre-run.
async fn import_once(read: &str, limit: Duration) -> bool {
    let shell =
        std::env::var("SHELL").ok().filter(|s| !s.is_empty()).unwrap_or_else(|| "/bin/zsh".into());
    let started = Instant::now();
    let before = pairs();
    let marker = run_marker();
    // Stamp first; `import` retries edits.
    let machine_stamp = machine_files_stamp();
    // Exclude machine declarations seen before or after, even if revoked.
    let _ = machine::read();
    // Names only, read with the stamp: the values still come from the shell.
    let delivered = delivered_names();
    *DELIVERED.write().unwrap_or_else(|e| e.into_inner()) = delivered;
    let output = run_shell(&shell, &marker, limit).await;
    let elapsed = started.elapsed();
    let Some(text) = output else {
        let mut st = STATE.write().unwrap_or_else(|e| e.into_inner());
        st.outcome = Outcome::Failed;
        let cached = st.imported.is_some();
        tracing::warn!(
            shell = %shell,
            ms = elapsed.as_millis() as u64,
            cache = cached,
            "login shell env: no result within {}s; using {}",
            limit.as_secs(),
            if cached { "the cached copy" } else { "the daemon's own environment" }
        );
        return false;
    };
    let (login, login_path) = parse_env0(&text, &marker);
    // Machine declarations: local spawns only, never login APIs or cache.
    let _ = machine::read();
    let machine_names = machine::names();
    let login: Vec<(String, String)> =
        login.into_iter().filter(|(k, v)| !machine_names.contains(k) && storable(k, v)).collect();
    save_cache(read, &login, login_path.as_deref());
    let imported = build(for_children(login), login_path);
    let added = imported.vars.len();
    let mut st = STATE.write().unwrap_or_else(|e| e.into_inner());
    st.imported = Some(imported);
    st.applied_machine_stamp = machine_stamp;
    st.outcome = Outcome::Shell;
    drop(st);
    tracing::info!(shell = %shell, added, ms = elapsed.as_millis() as u64, "imported login shell environment");
    pairs() != before
}

/// Delivered secrets may change after caching: use new values or refuse,
/// never a stale, revoked one. Stats only.
pub async fn machine_env_fresh_before_spawn() -> bool {
    if !ENABLED.load(Ordering::SeqCst) {
        return true;
    }
    let applied = || STATE.read().unwrap_or_else(|e| e.into_inner()).applied_machine_stamp.clone();
    if machine_files_stamp() == applied() {
        return true;
    }
    let _one = MACHINE_REFRESH.lock().await;
    // The watcher or an earlier spawn may already have completed this import.
    if machine_files_stamp() == applied() {
        return true;
    }
    import().await;
    let current = machine_files_stamp();
    let st = STATE.read().unwrap_or_else(|e| e.into_inner());
    st.outcome == Outcome::Shell && st.applied_machine_stamp == current
}

/// Per spawn: background refresh if startup files changed (≤ every
/// `RECHECK`); never waits. Covers what `watch.rs` can't.
pub fn refresh_if_changed() {
    refresh(true);
}

/// `throttled` false (watcher) skips `RECHECK`.
fn refresh(throttled: bool) {
    if !ENABLED.load(Ordering::SeqCst) {
        return;
    }
    {
        let mut st = STATE.write().unwrap_or_else(|e| e.into_inner());
        if throttled && st.last_check.is_some_and(|t| t.elapsed() < RECHECK) {
            return;
        }
        st.last_check = Some(Instant::now());
    }
    let now = fingerprint();
    let changed =
        STATE.read().unwrap_or_else(|e| e.into_inner()).fingerprint.as_deref() != Some(&now);
    // A running refresh rereads changes and rechecks after.
    if !changed || REFRESHING.swap(true, Ordering::SeqCst) {
        return;
    }
    let Ok(rt) = tokio::runtime::Handle::try_current() else {
        REFRESHING.store(false, Ordering::SeqCst);
        return;
    };
    STATE.write().unwrap_or_else(|e| e.into_inner()).fingerprint = Some(now);
    rt.spawn(async {
        tracing::info!("shell startup files changed; reading the login environment again");
        // Failure clears the fingerprint (`import`); `settle` retries longer.
        import().await;
        settle().await;
        let failed = outcome() == Outcome::Failed;
        REFRESHING.store(false, Ordering::SeqCst);
        if !failed {
            // An edit after the read's last check found REFRESHING set.
            refresh(false);
        }
    });
}

/// `$SHELL -l -i -c` printing marker and `env -0`: no tty, stdin null, own
/// process group killed at `limit`; no parent Claude keys passed in.
async fn run_shell(shell: &str, marker: &str, limit: Duration) -> Option<String> {
    let mut cmd = tokio::process::Command::new(shell);
    // Both markers: a whole read; else (exec'd rc, cut-off shell) failed.
    cmd.args([
        "-l",
        "-i",
        "-c",
        &format!("printf '\\n{marker}\\n'; command env -0; printf '\\n{marker}{END_SUFFIX}\\n'"),
    ])
    .stdin(std::process::Stdio::null())
    .stdout(std::process::Stdio::piped())
    .stderr(std::process::Stdio::null())
    .kill_on_drop(true);
    // Only a terminal's login identity; no daemon proxy, PATH or endpoints.
    cmd.env_clear();
    for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] {
        if let Some(v) = std::env::var_os(key) {
            cmd.env(key, v);
        }
    }
    for (key, v) in std::env::vars_os() {
        if key.to_str().is_some_and(|k| k.starts_with("LC_")) {
            cmd.env(key, v);
        }
    }
    cmd.env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .env("SHELL", shell)
        .env("ACPMUX_LOGIN_ENV", "0");
    // New session: no controlling tty; pgid = pid, killed as a group.
    #[cfg(unix)]
    unsafe {
        cmd.pre_exec(|| {
            if libc::setsid() == -1 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            tracing::warn!("login shell env: {shell}: {e}");
            return None;
        }
    };
    let pid = child.id();
    let deadline = tokio::time::Instant::now() + limit;
    let out = match child.stdout.take() {
        Some(stdout) => read_env_block(stdout, marker, deadline).await,
        None => None,
    };
    // rc background jobs survive and may hold the pipe (read stops at the
    // end marker); only a shell alive at the deadline is group-killed.
    if tokio::time::timeout_at(deadline, child.wait()).await.is_err() {
        #[cfg(unix)]
        if let Some(pid) = pid {
            // SAFETY: the shell is not reaped (its wait did not end), so its group id is still
            // the one it made with setsid.
            unsafe {
                libc::killpg(pid as i32, libc::SIGKILL);
            }
        }
    }
    out
}

/// Suffix of the end marker.
const END_SUFFIX: &str = "-end";
/// A login environment larger than this is not one: the read fails.
const MAX_SHELL_OUTPUT: usize = 16 << 20;

/// Output between markers, up to the end marker (not EOF); `None` on EOF,
/// deadline, `MAX_SHELL_OUTPUT` or a missing marker.
async fn read_env_block(
    mut stdout: impl tokio::io::AsyncRead + Unpin,
    marker: &str,
    deadline: tokio::time::Instant,
) -> Option<String> {
    use tokio::io::AsyncReadExt;
    let end = format!("\n{marker}{END_SUFFIX}\n");
    let mut out = Vec::new();
    let mut chunk = vec![0u8; 64 << 10];
    let at = loop {
        let n = match tokio::time::timeout_at(deadline, stdout.read(&mut chunk)).await {
            Ok(Ok(0)) | Ok(Err(_)) | Err(_) => return None,
            Ok(Ok(n)) => n,
        };
        // Only the bytes that can hold an end marker this read completed.
        let from = out.len().saturating_sub(end.len());
        out.extend_from_slice(chunk.get(..n)?);
        if let Some(i) = out.get(from..)?.windows(end.len()).position(|w| w == end.as_bytes()) {
            break from + i;
        }
        if out.len() > MAX_SHELL_OUTPUT {
            return None;
        }
    };
    let text = String::from_utf8_lossy(out.get(..at)?).into_owned();
    text.contains(&format!("\n{marker}\n")).then_some(text)
}

/// Login vars the daemon lacks, plus nested-scrubbed keys.
fn for_children(login: Vec<(String, String)>) -> Vec<(String, String)> {
    let nested = std::env::var_os("CLAUDECODE").is_some();
    login
        .into_iter()
        .filter(|(k, _)| {
            std::env::var_os(k).is_none() || (nested && crate::config::is_nested_claude_key(k))
        })
        .collect()
}

fn build(vars: Vec<(String, String)>, login_path: Option<String>) -> Imported {
    let path = login_path.map(|lp| {
        let current = std::env::var("PATH").unwrap_or_default();
        let mut merged: Vec<String> =
            lp.split(':').filter(|p| !p.is_empty()).map(str::to_owned).collect();
        for p in current.split(':') {
            if !p.is_empty() && !merged.iter().any(|m| m == p) {
                merged.push(p.to_owned());
            }
        }
        merged.join(":")
    });
    let vars = vars.into_iter().filter(|(k, _)| k != "PATH").collect();
    Imported { vars, path }
}

/// The PATH spawned processes see.
pub fn path() -> Option<OsString> {
    let st = STATE.read().unwrap_or_else(|e| e.into_inner());
    if let Some(p) = st.imported.as_ref().and_then(|i| i.path.clone()) {
        return Some(p.into());
    }
    std::env::var_os("PATH")
}

/// [`path`] with `CMUX_BUNDLED_CLI_PATH`'s dir first, so `cmux` is the
/// app's CLI, not the login PATH's (cx-c6xdh).
pub fn agent_path() -> Option<OsString> {
    let path = path();
    let Some(bin) = std::env::var_os(BUNDLED_CLI_ENV)
        .map(std::path::PathBuf::from)
        .and_then(|cli| cli.parent().map(std::path::Path::to_path_buf))
        .filter(|bin| bin.is_absolute())
    else {
        return path;
    };
    let rest = path.iter().flat_map(std::env::split_paths).filter(|entry| *entry != bin);
    let joined = std::env::join_paths(std::iter::once(bin.clone()).chain(rest)).ok();
    joined.or(path)
}

/// `own` PATH, then each unlisted [`agent_path`] dir, once each. A saved
/// PATH (the Chief's subagent preset may take a pre-import or bare launchd
/// one) must not hide login tools: `claude` and its tools resolve here.
///
/// The bundled CLI dir stays first even over `own`: a saved PATH with
/// `/usr/local/bin` or `/opt/homebrew/bin` first made `cmux` cmux classic's
/// CLI next to NEXT (ask-3b6366d31e).
pub fn with_agent_path(own: &str) -> String {
    with_bundled_first(own, agent_path(), bundled_bin_dir())
}

/// [`with_agent_path`] over explicit inputs.
fn with_bundled_first(own: &str, login: Option<OsString>, bundled: Option<String>) -> String {
    let login =
        login.iter().flat_map(std::env::split_paths).map(|p| p.to_string_lossy().into_owned());
    merge_paths(bundled.into_iter().chain(own.split(':').map(str::to_owned)).chain(login))
}

/// Bundled CLI dir, if absolute.
fn bundled_bin_dir() -> Option<String> {
    std::env::var_os(BUNDLED_CLI_ENV)
        .map(std::path::PathBuf::from)
        .and_then(|cli| cli.parent().map(std::path::Path::to_path_buf))
        .filter(|bin| bin.is_absolute())
        .map(|bin| bin.to_string_lossy().into_owned())
}

/// `CMUX_BIN`, else the app's bundled CLI (`CMUX_BUNDLED_CLI_PATH`), else
/// `cmux` on PATH. Never PATH first: there it can be cmux classic's CLI,
/// which launched classic next to NEXT (ask-3b6366d31e).
pub fn cmux_cli() -> OsString {
    cmux_cli_from(std::env::var_os("CMUX_BIN"), std::env::var_os(BUNDLED_CLI_ENV), |p| p.is_file())
}

/// [`cmux_cli`] taking `CMUX_BIN` from `cmux_bin`.
pub fn cmux_cli_or(cmux_bin: Option<String>) -> OsString {
    cmux_cli_from(cmux_bin.map(OsString::from), std::env::var_os(BUNDLED_CLI_ENV), |p| p.is_file())
}

/// [`cmux_cli`] over explicit inputs.
pub(crate) fn cmux_cli_from(
    cmux_bin: Option<OsString>,
    bundled: Option<OsString>,
    is_file: impl Fn(&std::path::Path) -> bool,
) -> OsString {
    cmux_bin
        .filter(|v| !v.is_empty())
        .or_else(|| bundled.filter(|v| !v.is_empty() && is_file(std::path::Path::new(v))))
        .unwrap_or_else(|| "cmux".into())
}

/// The non-empty entries of `dirs`, first occurrence kept, joined with `:`.
fn merge_paths(dirs: impl Iterator<Item = String>) -> String {
    let mut merged: Vec<String> = Vec::new();
    for dir in dirs {
        if !dir.is_empty() && !merged.contains(&dir) {
            merged.push(dir);
        }
    }
    merged.join(":")
}

/// The app's bundled `cmux` (BundledCLIEnvironment.swift).
pub const BUNDLED_CLI_ENV: &str = "CMUX_BUNDLED_CLI_PATH";

/// A variable the import added, by name.
pub fn var(key: &str) -> Option<String> {
    if machine::names().contains(key) {
        return None;
    }
    let st = STATE.read().unwrap_or_else(|e| e.into_inner());
    st.imported.as_ref()?.vars.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone())
}

/// Keys the import adds on top of the daemon's environment.
pub fn imported_keys() -> Vec<String> {
    let st = STATE.read().unwrap_or_else(|e| e.into_inner());
    st.imported
        .as_ref()
        .map(|i| i.vars.iter().map(|(k, _)| k.clone()).collect())
        .unwrap_or_default()
}

/// Secret names set by the shell whose values aren't held yet.
pub fn missing_secret_names() -> Vec<String> {
    let st = STATE.read().unwrap_or_else(|e| e.into_inner());
    let have = |n: &str| {
        daemon_has(n) || st.imported.as_ref().is_some_and(|i| i.vars.iter().any(|(k, _)| k == n))
    };
    st.secret_names.iter().filter(|n| !have(n)).cloned().collect()
}

fn pairs() -> Vec<(String, String)> {
    let st = STATE.read().unwrap_or_else(|e| e.into_inner());
    let Some(i) = &st.imported else { return Vec::new() };
    let mut out = i.vars.clone();
    if let Some(p) = &i.path {
        out.push(("PATH".into(), p.clone()));
    }
    out
}

static EXTRA_ALLOW: RwLock<Vec<String>> = RwLock::new(Vec::new());

/// `loginEnvAllow` (config.json): exact names or `prefix*`.
pub fn set_extra_allow(names: Vec<String>) {
    *EXTRA_ALLOW.write().unwrap_or_else(|e| e.into_inner()) = names;
}

fn is_on(v: Option<String>) -> bool {
    v.is_some_and(|v| !v.is_empty() && v != "0" && !v.eq_ignore_ascii_case("false"))
}

/// Person's switch (daemon env, not nested, or login); unlocks secrets.
fn person_switch(key: &str) -> bool {
    is_on(std::env::var(key).ok().filter(|_| daemon_has(key)).or_else(|| var(key)))
}

/// Any local client (via ACPMUX_SOCKET) adds profiles: non-secrets only.
fn profile_switch(key: &str, profile: Option<&BTreeMap<String, String>>) -> bool {
    is_on(profile.and_then(|p| p.get(key).cloned()))
}

/// The AWS names a profile's Bedrock switch may unlock.
const AWS_PUBLIC: [&str; 5] = [
    "AWS_PROFILE",
    "AWS_REGION",
    "AWS_DEFAULT_REGION",
    "AWS_CONFIG_FILE",
    "AWS_SHARED_CREDENTIALS_FILE",
];

fn aws_allowed(key: &str, profile: Option<&BTreeMap<String, String>>) -> bool {
    key.starts_with("AWS_")
        && (person_switch("CLAUDE_CODE_USE_BEDROCK")
            || (AWS_PUBLIC.contains(&key) && profile_switch("CLAUDE_CODE_USE_BEDROCK", profile)))
}

fn vertex_allowed(key: &str, value: &str, profile: Option<&BTreeMap<String, String>>) -> bool {
    // Region names: CLOUD_ML_REGION exactly, VERTEX_REGION_* when not secret.
    let region =
        key == "CLOUD_ML_REGION" || (key.starts_with("VERTEX_REGION_") && !is_secret(key, value));
    let google =
        key.starts_with("GOOGLE_") || key.starts_with("CLOUDSDK_") || key.starts_with("GCLOUD_");
    if !region && !google {
        return false;
    }
    person_switch("CLAUDE_CODE_USE_VERTEX")
        || (profile_switch("CLAUDE_CODE_USE_VERTEX", profile) && !is_secret(key, value))
}

/// Non-secret Azure names a profile's Foundry switch may unlock.
const AZURE_PUBLIC: [&str; 4] =
    ["AZURE_TENANT_ID", "AZURE_CLIENT_ID", "AZURE_AUTHORITY_HOST", "AZURE_CONFIG_DIR"];

/// Foundry without `ANTHROPIC_FOUNDRY_API_KEY` uses Entra ID via Azure's
/// credential chain (`AZURE_*`); `AZURE_OPENAI_API_KEY` stays Codex's.
fn azure_allowed(key: &str, value: &str, profile: Option<&BTreeMap<String, String>>) -> bool {
    key.starts_with("AZURE_")
        && key != "AZURE_OPENAI_API_KEY"
        && (person_switch("CLAUDE_CODE_USE_FOUNDRY")
            || (AZURE_PUBLIC.contains(&key)
                && !is_secret(key, value)
                && profile_switch("CLAUDE_CODE_USE_FOUNDRY", profile)))
}

/// Login vars a child of `family` gets (`claude`, `codex`, `gemini`, `muse`,
/// `PROVIDER_FAMILIES`); others (GITHUB_TOKEN, ...) need `loginEnvAllow`.
///
/// - All: PATH (login first); MISE_*, ASDF_*, NVM_*, VOLTA_* (no secrets),
///   BUN_INSTALL; *_PROXY (both cases); NODE_EXTRA_CA_CERTS, SSL_CERT_*.
/// - Claude: ANTHROPIC_*, CLAUDE_*, DISABLE_*, *_TELEMETRY. The person's own
///   CLAUDE_CODE_USE_BEDROCK/_VERTEX/_FOUNDRY adds AWS_*; GOOGLE_*,
///   CLOUDSDK_*, GCLOUD_*, CLOUD_ML_REGION, VERTEX_REGION_*; AZURE_* but
///   AZURE_OPENAI_API_KEY. A profile's switch adds only non-secret ones
///   (AWS_PROFILE, AWS_*REGION, AWS_CONFIG_FILE,
///   AWS_SHARED_CREDENTIALS_FILE; `AZURE_PUBLIC`).
/// - Codex: OPENAI_*, CODEX_*. Gemini: GEMINI_*, GOOGLE_*. Muse: MUSE_*, META_*.
/// - OpenCode (v1, v2), pi, omp, Prime, cmux Harness, Hermes: `PROVIDER_KEYS`.
/// - `machine-secrets.env` names pass only local spawns (`pairs_for`), never
///   `nested_overrides`, `${env:VAR}` or remote launches.
///
/// Known limit: any local client can add a profile (`config::derive_family`);
/// one naming `claude` gets the Claude list, as `zsh -lic env` would.
pub fn allowed(key: &str, value: &str, family: Option<&str>) -> bool {
    allowed_with(key, value, family, None)
}

/// `allowed`; profile env sets Bedrock/Vertex.
pub fn allowed_with(
    key: &str,
    value: &str,
    family: Option<&str>,
    profile: Option<&BTreeMap<String, String>>,
) -> bool {
    // No DIRENV_: its diffs can hold secrets.
    const COMMON_PREFIXES: [&str; 4] = ["MISE_", "ASDF_", "NVM_", "VOLTA_"];
    const COMMON: [&str; 12] = [
        "PATH",
        "BUN_INSTALL",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
        "https_proxy",
        "http_proxy",
        "all_proxy",
        "no_proxy",
        "NODE_EXTRA_CA_CERTS",
        "SSL_CERT_FILE",
    ];
    // An added exact name passes (foreign logins excepted: `agent/foreign_login.rs`);
    // an added prefix never admits a secret.
    if extra_exact(key) || COMMON.contains(&key) || key == "SSL_CERT_DIR" {
        return true;
    }
    if (COMMON_PREFIXES.iter().any(|p| key.starts_with(p)) || extra_prefix(key))
        && !is_secret(key, value)
    {
        return true;
    }
    // A provider key of its own family (`foreign_login::provider_key_owner`).
    if family.is_some()
        && PROVIDER_KEYS.contains(&key)
        && crate::agent::foreign_login::provider_key_owner(key) == family
    {
        return true;
    }
    match family {
        Some("claude") => {
            key.starts_with("ANTHROPIC_")
                || key.starts_with("CLAUDE_")
                || key.starts_with("DISABLE_")
                || key.ends_with("_TELEMETRY")
                || aws_allowed(key, profile)
                || vertex_allowed(key, value, profile)
                || azure_allowed(key, value, profile)
        }
        Some("codex") => key.starts_with("OPENAI_") || key.starts_with("CODEX_"),
        // Antigravity (`agy`) reads Gemini's key and base URL (`acp_key_auth.rs`).
        Some("gemini" | "antigravity") => key.starts_with("GEMINI_") || key.starts_with("GOOGLE_"),
        Some("muse") => key.starts_with("MUSE_") || key.starts_with("META_"),
        Some(f) if PROVIDER_FAMILIES.contains(&f) => PROVIDER_KEYS.contains(&key),
        _ => false,
    }
}

/// Harnesses signing in with any provider key: OpenCode (v2 too), pi, omp,
/// Prime Agent, cmux Harness, Hermes. Not `dsh`: key in `~/.dsh/.credentials.yaml`.
pub(crate) const PROVIDER_FAMILIES: [&str; 7] =
    ["opencode", "opencode-v2", "pi", "omp", "prime", "cmux-harness", "hermes"];

/// Provider keys and base URLs those harnesses read; exact names, as a prefix
/// admits secrets (`OPENAI_ORG_TOKEN`). Keys cache by name only (`save_cache`),
/// URLs by value unless `is_secret`. No AWS_*/Vertex ADC or GitHub tokens. Also
/// keeps these from other agents (`agent/foreign_login.rs`).
pub(crate) const PROVIDER_KEYS: [&str; 26] = [
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_BASE_URL",
    "OPENAI_API_KEY",
    "OPENAI_BASE_URL",
    "AZURE_OPENAI_API_KEY",
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "GOOGLE_GENERATIVE_AI_API_KEY",
    "OPENROUTER_API_KEY",
    "GROQ_API_KEY",
    "TOGETHER_API_KEY",
    "TOGETHER_AI_API_KEY",
    "FIREWORKS_API_KEY",
    "DEEPSEEK_API_KEY",
    "MISTRAL_API_KEY",
    "XAI_API_KEY",
    "CEREBRAS_API_KEY",
    "DEEPINFRA_API_KEY",
    "HF_TOKEN",
    "AI_GATEWAY_API_KEY",
    "ZAI_API_KEY",
    "MINIMAX_API_KEY",
    "KIMI_API_KEY",
    "MOONSHOT_API_KEY",
    "PERPLEXITY_API_KEY",
    "NOUS_API_KEY",
];

/// A name delivered to this machine's secrets file (`DELIVERED`).
fn delivered(key: &str) -> bool {
    DELIVERED.read().unwrap_or_else(|e| e.into_inner()).iter().any(|n| n == key)
}

fn extra_exact(key: &str) -> bool {
    EXTRA_ALLOW.read().unwrap_or_else(|e| e.into_inner()).iter().any(|n| n == key)
}

fn extra_prefix(key: &str) -> bool {
    EXTRA_ALLOW.read().unwrap_or_else(|e| e.into_inner()).iter().any(|n| {
        n.strip_suffix('*').is_some_and(|prefix| !prefix.is_empty() && key.starts_with(prefix))
    })
}

/// Login keys the daemon reads, passed on only if allow-listed.
const INTERNAL: [&str; 4] = [
    // The daemon's own routing and install keys (the CodeRouter route key is gone).
    "SUBROUTER_URL",
    "BUN_INSTALL_GLOBAL_DIR",
    "BUN_INSTALL_BIN",
    "XDG_CONFIG_HOME",
];

/// Kept at all: allowed for some family (conditions aside) or daemon-read.
fn storable(key: &str, value: &str) -> bool {
    INTERNAL.contains(&key)
        || delivered(key)
        || allowed(key, value, None)
        || allowed(key, value, Some("codex"))
        || PROVIDER_KEYS.contains(&key)
        || [
            "ANTHROPIC_",
            "CLAUDE_",
            "DISABLE_",
            "AWS_",
            "AZURE_",
            "GOOGLE_",
            "CLOUDSDK_",
            "GCLOUD_",
            "GEMINI_",
            "MUSE_",
            "META_",
        ]
        .iter()
        .any(|p| key.starts_with(p))
        || key.ends_with("_TELEMETRY")
        || key == "CLOUD_ML_REGION"
        || (key.starts_with("VERTEX_REGION_") && !is_secret(key, value))
}

/// A `${env:VAR}` source: only a var some harness may get.
pub fn allowed_var(key: &str) -> Option<String> {
    let v = var(key)?;
    (allowed(key, &v, None)
        || allowed(key, &v, Some("claude"))
        || allowed(key, &v, Some("codex"))
        || allowed(key, &v, Some("gemini"))
        || allowed(key, &v, Some("muse"))
        || PROVIDER_FAMILIES.iter().any(|f| allowed(key, &v, Some(f))))
    .then_some(v)
}

/// [`vault_env`]'s reader `vault::env_for_children`, set by the daemon's vault
/// worker; handed down, as vault is a higher module.
// test-hook-allow: vault worker sets it
static VAULT_ENV: std::sync::OnceLock<fn() -> Vec<(String, String)>> = std::sync::OnceLock::new();

/// `vault::start_worker` sets it first.
pub(crate) fn set_vault_env(read: fn() -> Vec<(String, String)>) {
    let _ = VAULT_ENV.set(read);
}

/// Vault env for local agents; empty outside a daemon.
pub(crate) fn vault_env() -> Vec<(String, String)> {
    VAULT_ENV.get().map_or_else(Vec::new, |read| read())
}

/// Never fetch a refused machine value from inherited env.
pub(crate) fn reference_var(key: &str) -> Option<String> {
    let _ = machine::read();
    if machine::names().contains(key) {
        return None;
    }
    allowed_var(key).or_else(|| std::env::var(key).ok())
}

/// Restore local machine keys a nested Claude scrub cut; not
/// inherited ones, nor for remote launches.
pub(crate) fn restore_machine_tokio(cmd: &mut tokio::process::Command) {
    cmd.envs(nested_local(vault_env(), machine::read()));
}

/// Scrubbed local overlay keys, vault's then `machine.env`'s.
pub(crate) fn nested_local(
    vault: Vec<(String, String)>,
    machine: BTreeMap<String, String>,
) -> Vec<(String, String)> {
    vault
        .into_iter()
        .chain(machine)
        .filter(|(key, _)| crate::config::is_nested_claude_key(key))
        .collect()
}

/// Values every local child gets (common allow-list, `loginEnvAllow`);
/// `profile` sets Bedrock/Vertex. No family keys or daemon env.
pub(crate) fn every_child_pairs(
    profile: Option<&BTreeMap<String, String>>,
) -> Vec<(String, String)> {
    pairs_for(None, profile)
}

fn pairs_for(
    family: Option<&str>,
    profile: Option<&BTreeMap<String, String>>,
) -> Vec<(String, String)> {
    pairs_with(family, profile, vault_env(), machine::read())
}

fn pairs_with(
    family: Option<&str>,
    profile: Option<&BTreeMap<String, String>>,
    vault: Vec<(String, String)>,
    machine: BTreeMap<String, String>,
) -> Vec<(String, String)> {
    // Delivered names (`cmux cloud deliver-secrets`) go to every local child but
    // foreign logins; never remote (`apply_remote_tokio`).
    let names = machine::names();
    let values: BTreeMap<_, _> = pairs()
        .into_iter()
        .filter(|(k, v)| {
            !names.contains(k) && (allowed_with(k, v, family, profile) || delivered(k))
        })
        .collect();
    // Literals read here only: not via var/allowed_var/nested_overrides,
    // not in login-env.json.
    overlay(values, vault, machine)
}

/// Login values, then vault (`crate::vault`), then `machine.env`;
/// profile/preset/session env go after.
pub(crate) fn overlay(
    login: BTreeMap<String, String>,
    vault: Vec<(String, String)>,
    machine: BTreeMap<String, String>,
) -> Vec<(String, String)> {
    let mut values = login;
    values.extend(vault);
    values.extend(machine);
    values.into_iter().collect()
}

/// This machine's delivered `machine.env` under `home`.
pub(crate) fn machine_env_path(home: &std::path::Path) -> std::path::PathBuf {
    machine::path(home)
}

/// Not a loader, bootstrap, PATH/HOME or `CMUX_`/`ACPMUX_` name.
pub(crate) fn machine_env_name_allowed(name: &str) -> bool {
    machine::allowed_name(name)
}

/// `family`'s allowed login values `config::scrub_nested_claude_env` cut.
pub(crate) fn nested_overrides(family: Option<&str>) -> Vec<(String, String)> {
    if std::env::var_os("CLAUDECODE").is_none() {
        return Vec::new();
    }
    let names = machine::names();
    let st = STATE.read().unwrap_or_else(|e| e.into_inner());
    let Some(i) = &st.imported else { return Vec::new() };
    let nested: Vec<(String, String)> = i
        .vars
        .iter()
        .filter(|(k, _)| !names.contains(k) && crate::config::is_nested_claude_key(k))
        .cloned()
        .collect();
    drop(st);
    nested.into_iter().filter(|(k, v)| allowed(k, v, family)).collect()
}

/// A `family` harness's start env, as `harness_health::probe::run_for` builds:
/// daemon env (no nested Claude keys), login values, `profile`. For
/// non-spawning sign-in checks.
pub fn effective_for(
    family: Option<&str>,
    profile: &BTreeMap<String, String>,
) -> BTreeMap<String, String> {
    let (vault, machine) = (vault_env(), machine_values());
    effective_with(family, profile, daemon_values(), vault, machine)
}

/// [`effective_for`] over given daemon, vault and `machine.env` values, read once.
pub(crate) fn effective_with(
    family: Option<&str>,
    profile: &BTreeMap<String, String>,
    daemon: Vec<(String, String)>,
    vault: Vec<(String, String)>,
    machine: BTreeMap<String, String>,
) -> BTreeMap<String, String> {
    let nested = std::env::var_os("CLAUDECODE").is_some();
    // Scrub cuts nested keys; login, vault, `machine.env` go back.
    let mut restored = nested_overrides(family);
    restored.extend(nested_local(vault.clone(), machine.clone()));
    let local = pairs_with(family, Some(profile), vault, machine);
    let mut env = layered(daemon, nested, local, restored, profile);
    // Cloud route if unset, as at launch.
    crate::cloud_model_plane::fill_map(&mut env);
    env
}

/// `machine.env`'s values now (`machine.rs`), for [`effective_with`].
pub(crate) fn machine_values() -> BTreeMap<String, String> {
    machine::read()
}

/// Daemon env less `machine.env` names; after [`machine_values`].
pub(crate) fn daemon_values() -> Vec<(String, String)> {
    let names = machine::names();
    std::env::vars().filter(|(key, _)| !names.contains(key)).collect()
}

/// Pure: `daemon` (less nested keys), `login`, `restored`, `profile`.
pub(crate) fn layered(
    daemon: impl IntoIterator<Item = (String, String)>,
    nested: bool,
    login: Vec<(String, String)>,
    restored: Vec<(String, String)>,
    profile: &BTreeMap<String, String>,
) -> BTreeMap<String, String> {
    let mut env: BTreeMap<String, String> = daemon.into_iter().collect();
    env.extend(login);
    if nested {
        env.retain(|k, _| !crate::config::is_nested_claude_key(k));
    }
    env.extend(restored);
    env.extend(profile.iter().map(|(k, v)| (k.clone(), v.clone())));
    env
}

/// Every child's allowed login env (PATH, proxies, CA).
pub fn apply_std(cmd: &mut std::process::Command) {
    let values = pairs_for(None, None);
    for key in machine::names() {
        cmd.env_remove(key);
    }
    cmd.envs(values);
}

/// Same, for tokio's process builder.
pub fn apply_tokio(cmd: &mut tokio::process::Command) {
    let values = pairs_for(None, None);
    for key in machine::names() {
        cmd.env_remove(key);
    }
    cmd.envs(values);
}

/// `family`'s login env, PATH [`agent_path`]; `profile` sets Bedrock/Vertex.
pub fn apply_tokio_for(
    cmd: &mut tokio::process::Command,
    family: Option<&str>,
    profile: Option<&BTreeMap<String, String>>,
) {
    let values = pairs_for(family, profile);
    for key in machine::names() {
        cmd.env_remove(key);
    }
    cmd.envs(values);
    // Cloud model route if unset.
    crate::cloud_model_plane::fill_tokio(cmd, true);
    if let Some(path) = agent_path() {
        cmd.env("PATH", path);
    }
    if let Some((layer, user)) = agent_shell_env() {
        cmd.env("ZDOTDIR", layer);
        match user {
            Some(user) => cmd.env(AGENT_USER_ZDOTDIR_ENV, user),
            None => cmd.env_remove(AGENT_USER_ZDOTDIR_ENV),
        };
    }
    if let Some(browser) = agent_browser_env() {
        cmd.env("BROWSER", browser);
    }
}

/// A remote-origin harness gets only the login PATH. `loginEnvAllow`,
/// provider, proxy and shell-startup values are local authority. A remote
/// profile may still name `${env:...}`: its owner's authorization.
pub fn apply_remote_tokio(cmd: &mut tokio::process::Command) {
    if let Some(path) = agent_path() {
        cmd.env("PATH", path);
    }
    // Cloud route (root-owned, no credential) is the machine's: remote chats use it.
    crate::cloud_model_plane::fill_tokio(cmd, false);
}

/// Same, for std's process builder.
pub fn apply_std_for(
    cmd: &mut std::process::Command,
    family: Option<&str>,
    profile: Option<&BTreeMap<String, String>>,
) {
    let values = pairs_for(family, profile);
    for key in machine::names() {
        cmd.env_remove(key);
    }
    cmd.envs(values);
    // Cloud model route if unset.
    crate::cloud_model_plane::fill_std(cmd, true);
    if let Some(path) = agent_path() {
        cmd.env("PATH", path);
    }
    if let Some((layer, user)) = agent_shell_env() {
        cmd.env("ZDOTDIR", layer);
        match user {
            Some(user) => cmd.env(AGENT_USER_ZDOTDIR_ENV, user),
            None => cmd.env_remove(AGENT_USER_ZDOTDIR_ENV),
        };
    }
    if let Some(browser) = agent_browser_env() {
        cmd.env("BROWSER", browser);
    }
}

/// `<Resources>/bin/cmux-open-url` (scripts/cmux-next/url-open), on [`agent_path`].
const URL_OPENER: &str = "cmux-open-url";

/// Agents' `BROWSER`: the URL opener, as the app's terminals get
/// (BundledCLIEnvironment.swift), so sign-in pages (`gh auth login`) open in
/// a cmux tab. Set before user files run, so prezto's if-unset `.zprofile`
/// keeps it. `None` if `BROWSER` is set or in `loginEnvAllow`, or without an
/// executable bundled opener (older app).
pub fn agent_browser_env() -> Option<&'static str> {
    if std::env::var_os("BROWSER").is_some_and(|v| !v.is_empty()) || extra_exact("BROWSER") {
        return None;
    }
    let bin = std::env::var_os(BUNDLED_CLI_ENV)
        .map(PathBuf::from)
        .filter(|cli| cli.is_absolute())
        .and_then(|cli| cli.parent().map(std::path::Path::to_path_buf))?;
    is_executable(&bin.join(URL_OPENER)).then_some(URL_OPENER)
}

#[cfg(unix)]
fn is_executable(path: &std::path::Path) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

#[cfg(not(unix))]
fn is_executable(path: &std::path::Path) -> bool {
    path.is_file()
}

/// Agent zsh layer, beside `<Resources>/bin/cmux`.
const AGENT_ZSH_LAYER: &str = "cmux-cli-path/zsh-agent";
/// The user's ZDOTDIR while the agent layer stands in for it.
pub const AGENT_USER_ZDOTDIR_ENV: &str = "CMUX_CLI_AGENT_ZDOTDIR";

/// Keeps the app's `cmux` first in agents' shells: Codex/Claude Code run each
/// command in a fresh `zsh -lc`; `.zprofile` may prepend an old PyPI `cmux`
/// (0.13.4 lacks our verbs). `ZDOTDIR` names the agent layer (zsh-agent/.zshenv):
/// it runs user files from [`AGENT_USER_ZDOTDIR_ENV`], then re-fronts the CLI.
/// Returns (layer, user ZDOTDIR); `None` without CLI or layer (older app). Zsh only.
pub fn agent_shell_env() -> Option<(OsString, Option<OsString>)> {
    let resources = std::env::var_os(BUNDLED_CLI_ENV)
        .map(PathBuf::from)
        .filter(|cli| cli.is_absolute())
        .and_then(|cli| cli.parent()?.parent().map(std::path::Path::to_path_buf))?;
    let layer = resources.join(AGENT_ZSH_LAYER);
    if !layer.join(".zshenv").is_file() {
        return None;
    }
    // Daemon's, else login's; already the layer: keep the saved one.
    let current = std::env::var_os("ZDOTDIR").or_else(|| var("ZDOTDIR").map(OsString::from));
    let user = match current {
        Some(dir) if std::path::Path::new(&dir) == layer => {
            std::env::var_os(AGENT_USER_ZDOTDIR_ENV)
        }
        other => other,
    }
    .filter(|dir| !dir.is_empty());
    Some((layer.into_os_string(), user))
}

/// Parse `env -0`: (importable vars, login PATH). Text before the marker is rc
/// chatter (see `run_shell`); shell-private, per-process vars dropped.
pub(crate) fn parse_env0(text: &str, marker: &str) -> (Vec<(String, String)>, Option<String>) {
    let marker = format!("\n{marker}\n");
    let text = match text.rfind(&marker) {
        Some(at) => &text[at + marker.len()..],
        None => text,
    };
    let skip = [
        "PWD",
        "OLDPWD",
        "SHLVL",
        "_",
        "TERM",
        "TERM_SESSION_ID",
        "TTY",
        "LOGNAME",
        "HOME",
        "USER",
        "SHELL",
        "TMPDIR",
        "SSH_AUTH_SOCK",
        "COLUMNS",
        "LINES",
        "ACPMUX_LOGIN_ENV",
        // A Claude Code session's own markers, never the person's setup.
        "CLAUDECODE",
        "CLAUDE_CODE_ENTRYPOINT",
    ];
    let mut vars = Vec::new();
    let mut login_path = None;
    for chunk in text.split('\0') {
        let Some(eq) = chunk.find('=') else { continue };
        let start = chunk[..eq].rfind('\n').map(|i| i + 1).unwrap_or(0);
        let key = &chunk[start..eq];
        let value = &chunk[eq + 1..];
        if key.is_empty()
            || !key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
            || key.starts_with("XPC_")
            || key.starts_with("__CF")
            || skip.contains(&key)
        {
            continue;
        }
        if key == "PATH" {
            login_path = Some(value.to_owned());
        } else {
            vars.push((key.to_owned(), value.to_owned()));
        }
    }
    (vars, login_path)
}

/// Credential word in a name part, or a URL with userinfo; never cached.
pub fn is_secret(key: &str, value: &str) -> bool {
    /// Anywhere in the name (`PGPASSWORD`, `GITHUBTOKEN`).
    const WORDS: [&str; 12] = [
        "AUTHKEY",
        "PASSPHRASE",
        "PASSWORD",
        "PASSWD",
        "TOKEN",
        "SECRET",
        "CREDENTIAL",
        "APIKEY",
        "PRIVATE",
        "COOKIE",
        "WEBHOOK",
        "DSN",
    ];
    /// As a `_`-separated part (`AWS_ACCESS_KEY_ID`, `GH_PAT`, `MYSQL_PWD`).
    const PARTS: [&str; 9] =
        ["PASS", "PWD", "PAT", "KEY", "AUTH", "SESSION", "HEADERS", "SIGNATURE", "SIG"];
    let upper = key.to_ascii_uppercase();
    if WORDS.iter().any(|w| upper.contains(w)) || upper.split('_').any(|p| PARTS.contains(&p)) {
        return true;
    }
    const MORE_PARTS: [&str; 4] = ["CREDS", "KEYS", "SK", "BEARER"];
    if upper.split('_').any(|p| MORE_PARTS.contains(&p)) {
        return true;
    }
    const SHAPES: [&str; 8] =
        ["sk-ant-", "sk-", "ghp_", "gho_", "github_pat_", "xox", "tskey-", "AKIA"];
    if SHAPES.iter().any(|shape| value.starts_with(shape)) {
        return true;
    }
    let lower = value.to_ascii_lowercase();
    if ["token=", "key=", "secret=", "sig=", "password="].iter().any(|q| lower.contains(q)) {
        return true;
    }
    value.split_once("://").is_some_and(|(_, rest)| {
        rest.split(['/', '?', '#']).next().is_some_and(|authority| authority.contains('@'))
    })
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Cache {
    version: u32,
    fingerprint: String,
    vars: BTreeMap<String, String>,
    path: Option<String>,
    secret_names: Vec<String>,
    /// Seconds since the epoch.
    #[serde(default)]
    saved_at: Option<u64>,
}

fn cache_path() -> PathBuf {
    crate::config::home().join("login-env.json")
}

fn load_cache() -> Option<Cache> {
    let mut file = crate::config::private_state_file(&cache_path()).ok()?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    let cache: Cache = serde_json::from_slice(&bytes).ok()?;
    (cache.version == CACHE_VERSION).then_some(cache)
}

/// `fingerprint` is the one taken before the shell read these variables.
fn save_cache(fingerprint: &str, login: &[(String, String)], login_path: Option<&str>) {
    let mut vars = BTreeMap::new();
    let mut secret_names = Vec::new();
    for (k, v) in login {
        // Delivered: always secret. Base URL: only with a credential (`is_secret`);
        // plain ones cache by value for restarts.
        if is_secret(k, v) || delivered(k) {
            secret_names.push(k.clone());
        } else {
            vars.insert(k.clone(), v.clone());
        }
    }
    STATE.write().unwrap_or_else(|e| e.into_inner()).secret_names = secret_names.clone();
    let cache = Cache {
        version: CACHE_VERSION,
        fingerprint: fingerprint.to_owned(),
        vars,
        path: login_path.map(str::to_owned),
        secret_names,
        saved_at: Some(now_secs()),
    };
    let Ok(bytes) = serde_json::to_vec_pretty(&cache) else { return };
    // A cache: the disk writer (`disk_writer.rs`) writes it and logs a failure.
    crate::config::write_atomic_later(&cache_path(), bytes);
}

/// Metadata stamp of cloud apply-machine-config/deliver-secrets files;
/// never reads values.
fn machine_files_stamp_in(home: &std::path::Path) -> Option<String> {
    let mut any = false;
    let mut stamp = String::new();
    for name in ["machine.env", "machine-secrets.env"] {
        let path = home.join(".config/cmux").join(name);
        match std::fs::symlink_metadata(path) {
            Ok(meta) => {
                any = true;
                let kind = if meta.is_file() {
                    'f'
                } else if meta.file_type().is_symlink() {
                    'l'
                } else {
                    'o'
                };
                let modified = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                // Atomic replace: identity catches same-tick rewrites.
                #[cfg(unix)]
                let identity = {
                    use std::os::unix::fs::MetadataExt as _;
                    format!("{}:{}:{}:{}", meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec())
                };
                #[cfg(not(unix))]
                let identity = String::new();
                stamp.push_str(&format!("{name}:{kind}:{}:{modified}:{identity};", meta.len()));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                stamp.push_str(&format!("{name}:absent;"));
            }
            Err(e) => {
                any = true;
                stamp.push_str(&format!("{name}:error:{:?};", e.kind()));
            }
        }
    }
    any.then_some(stamp)
}

/// The largest secrets file read for its names, the applier's limit too.
const MAX_SECRETS_FILE: u64 = 4 << 20;

/// Names exported in `<home>/.config/cmux/machine-secrets.env`: own regular
/// file only, no links or FIFO blocking; buffer zeroed on drop.
fn delivered_names_in(home: &std::path::Path) -> Vec<String> {
    use std::io::Read as _;
    let path = home.join(".config/cmux/machine-secrets.env");
    let mut options = std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let Ok(file) = options.open(&path) else { return Vec::new() };
    let Ok(meta) = file.metadata() else { return Vec::new() };
    if !meta.is_file() || meta.len() > MAX_SECRETS_FILE {
        return Vec::new();
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt as _;
        if meta.uid() != unsafe { libc::getuid() } {
            return Vec::new();
        }
    }
    let mut bytes = zeroize::Zeroizing::new(Vec::new());
    if file.take(MAX_SECRETS_FILE).read_to_end(&mut bytes).is_err() {
        return Vec::new();
    }
    let mut names: Vec<String> = bytes
        .split(|b| *b == b'\n')
        .filter_map(|line| line.strip_prefix(b"export "))
        .filter_map(|rest| {
            let end = rest.iter().position(|b| *b == b'=')?;
            let name = &rest[..end];
            let valid = name.first().is_some_and(|b| b.is_ascii_alphabetic() || *b == b'_')
                && name.iter().all(|b| b.is_ascii_alphanumeric() || *b == b'_');
            valid.then(|| String::from_utf8_lossy(name).into_owned())
        })
        .collect();
    names.sort();
    names.dedup();
    names
}

fn delivered_names() -> Vec<String> {
    let home =
        std::env::var_os("HOME").map(PathBuf::from).or_else(dirs::home_dir).unwrap_or_default();
    delivered_names_in(&home)
}

pub(crate) fn machine_files_stamp() -> Option<String> {
    let home =
        std::env::var_os("HOME").map(PathBuf::from).or_else(dirs::home_dir).unwrap_or_default();
    machine_files_stamp_in(&home)
}

/// Path, size, mtime of startup files (absent too) and the shell.
fn fingerprint() -> String {
    use sha2::{Digest, Sha256};
    let shell = std::env::var("SHELL").unwrap_or_default();
    let mut hash = Sha256::new();
    hash.update(shell.as_bytes());
    // A changed loginEnvAllow is a changed rule: read the shell again.
    let mut extra = EXTRA_ALLOW.read().unwrap_or_else(|e| e.into_inner()).clone();
    extra.sort();
    hash.update(format!("allow:{};", extra.join(",")).as_bytes());
    for f in startup_files() {
        hash.update(f.as_os_str().as_encoded_bytes());
        match std::fs::metadata(&f) {
            Ok(m) => {
                let mtime = m
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                hash.update(format!(":{}:{mtime};", m.len()).as_bytes());
            }
            Err(_) => hash.update(b":-;"),
        }
    }
    hash.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

/// Files `fingerprint` reads and `watch.rs` watches.
fn startup_files() -> Vec<PathBuf> {
    let home =
        std::env::var_os("HOME").map(PathBuf::from).or_else(dirs::home_dir).unwrap_or_default();
    let zdot = std::env::var_os("ZDOTDIR").map(PathBuf::from).unwrap_or_else(|| home.clone());
    let shell = std::env::var("SHELL").unwrap_or_default();
    // No ZDOTDIR at start (run_shell); rc-set ZDOTDIR covered too.
    let mut files: Vec<PathBuf> = [".zshenv", ".zprofile", ".zshrc", ".zlogin"]
        .iter()
        .flat_map(|f| [home.join(f), zdot.join(f)])
        .collect();
    for f in [
        ".bash_profile",
        ".bash_login",
        ".bashrc",
        ".profile",
        ".config/fish/config.fish",
        ".tool-versions",
        ".asdfrc",
        ".config/mise/config.toml",
        ".mise.toml",
        ".envrc",
        ".direnvrc",
        ".config/direnv/direnvrc",
        ".nvmrc",
        ".config/claude/env",
        // Both can change after startup.
        ".config/cmux/machine.env",
        ".config/cmux/machine-secrets.env",
    ] {
        files.push(home.join(f));
    }
    for f in
        ["/etc/zshenv", "/etc/zprofile", "/etc/zshrc", "/etc/profile", "/etc/bashrc", "/etc/paths"]
    {
        files.push(PathBuf::from(f));
    }
    files.push(PathBuf::from(&shell));
    files
}

#[cfg(test)]
#[path = "login_env_machine_file_tests.rs"]
mod machine_file_tests;

#[cfg(test)]
#[path = "login_env_effective_tests.rs"]
mod effective_tests;
