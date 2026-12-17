//! Collation's shared state on this machine: the one-execution reads, the scan slots, the
//! ledger and its counts.

use super::*;
use cmux_file_lock::{FileLock, Kind};
use cmux_process::{Command, Stdio};
use serde_json::json;
use std::io::Write;
use std::time::{Duration, Instant};

/// The shared state's directory: per user, shared by every acpmux home of that user.
pub fn state_dir() -> Option<PathBuf> {
    if let Some(dir) = std::env::var_os("ACPMUX_COLLATE_DIR").filter(|d| !d.is_empty()) {
        return Some(PathBuf::from(dir));
    }
    Some(dirs::cache_dir()?.join("acpmux").join("collate"))
}

pub(super) fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn env_u64(name: &str, default: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|v| v.trim().parse().ok())
        .unwrap_or(default)
}

pub(super) fn hex(key: &str) -> String {
    crate::sha256::sha256_hex(key.as_bytes())
}

/// The first 32 hex digits of `hex(key)`: a short, stable file-name key.
fn hex32(key: &str) -> String {
    hex(key).chars().take(32).collect()
}

/// An exclusive lock on `path`, waited for up to `wait`; `None` past it or on any error.
pub(super) fn lock(path: &Path, wait: Duration) -> Option<FileLock> {
    let file = crate::home_fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(path)
        .ok()?;
    FileLock::take_within(file, Kind::Exclusive, wait, Duration::from_millis(20)).ok()
}

/// The longest gather, in milliseconds: [`GATHER_ENV`], else 100.
pub fn gather_ms() -> u64 {
    env_u64(GATHER_ENV, DEFAULT_GATHER_MS)
}

/// How long a gathering run waits for one more caller before it begins.
const GATHER_QUIET: Duration = Duration::from_millis(20);

fn asks_path(lock_path: &Path) -> PathBuf {
    lock_path.with_extension("asks")
}

fn asks_len(lock_path: &Path) -> u64 {
    std::fs::metadata(asks_path(lock_path))
        .map(|m| m.len())
        .unwrap_or(0)
}

/// A row in the ledger (best effort).
pub fn record(dir: &Path, row: Value) {
    let path = dir.join("ledger.jsonl");
    if std::fs::metadata(&path).is_ok_and(|m| m.len() > LEDGER_MAX) {
        let _ = crate::home_fs::rename(&path, dir.join("ledger.1.jsonl"));
    }
    let mut row = row;
    if let Some(obj) = row.as_object_mut() {
        obj.insert("atMs".into(), json!(now_ms()));
        if let Ok(id) = std::env::var("ACPMUX_SESSION_ID")
            && !id.trim().is_empty()
        {
            obj.insert("session".into(), json!(id));
        }
    }
    let line = format!("{row}\n");
    if let Ok(mut f) = crate::home_fs::OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .open(&path)
    {
        let _ = f.write_all(line.as_bytes());
    }
}

/// One shared result: what the call printed and how it ended, and when it ran.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Kept {
    pub key: String,
    pub start_ms: u64,
    pub end_ms: u64,
    pub exit: i32,
    pub stdout: String,
    pub stderr: String,
    /// The `FETCH_HEAD` a fetch wrote (fetches only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fetch_head: Option<String>,
    /// The `ETag` GitHub sent with a `gh api` answer, asked for again with `If-None-Match`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub etag: Option<String>,
}

/// Whether `kept` answers a caller that asked at `asked_ms` for `key`, `now_ms` being now: the
/// same key, and either it began after the caller asked (any result) or it succeeded within
/// `ttl_ms`.
pub fn reusable(kept: &Kept, key: &str, asked_ms: u64, now_ms: u64, ttl_ms: u64) -> bool {
    kept.key == key
        && (kept.start_ms >= asked_ms
            || (kept.exit == 0 && ttl_ms > 0 && now_ms.saturating_sub(kept.end_ms) <= ttl_ms))
}

pub(super) fn read_kept(path: &Path) -> Option<Kept> {
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

pub(super) fn write_kept(path: &Path, kept: &Kept) {
    let Ok(bytes) = serde_json::to_vec(kept) else {
        return;
    };
    let tmp = path.with_extension(format!("tmp{}", std::process::id()));
    if crate::home_fs::write(&tmp, &bytes).is_ok() && crate::home_fs::rename(&tmp, path).is_err() {
        let _ = crate::home_fs::remove_file(&tmp);
    }
}

#[cfg(unix)]
fn exit_code(s: cmux_process::ExitStatus) -> i32 {
    use std::os::unix::process::ExitStatusExt;
    s.code().unwrap_or_else(|| 128 + s.signal().unwrap_or(0))
}
#[cfg(not(unix))]
fn exit_code(s: cmux_process::ExitStatus) -> i32 {
    s.code().unwrap_or(1)
}

/// Runs `program args` in `cwd` with its output kept: (exit, stdout, stderr).
pub(super) fn run_kept(
    program: &str,
    args: &[String],
    cwd: &Path,
    path_env: &str,
) -> (i32, Vec<u8>, Vec<u8>) {
    let out = Command::new(program)
        .args(args)
        .current_dir(cwd)
        .env("PATH", path_env)
        .env(DONE_ENV, "1")
        .stdin(Stdio::null())
        .output();
    match out {
        Ok(o) => (exit_code(o.status), o.stdout, o.stderr),
        Err(e) => (
            127,
            Vec::new(),
            format!("collate: {program}: {e}\n").into_bytes(),
        ),
    }
}

/// What a shared or kept call's caller sees: the output and the exit it would have had.
pub(super) fn replay(kept: &Kept) -> i32 {
    let _ = std::io::stdout().write_all(kept.stdout.as_bytes());
    let _ = std::io::stdout().flush();
    let _ = std::io::stderr().write_all(kept.stderr.as_bytes());
    kept.exit
}

/// How a collated read ended, for the ledger.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// It ran (this caller's execution).
    Ran,
    /// Another caller's run, in flight while this one waited, answered it.
    Shared,
    /// A kept answer, inside its freshness window, answered it.
    Cached,
    /// The lock was not had in time: it ran beside the other.
    Unshared,
}

impl Outcome {
    fn as_str(self) -> &'static str {
        match self {
            Outcome::Ran => "ran",
            Outcome::Shared => "shared",
            Outcome::Cached => "cached",
            Outcome::Unshared => "unshared",
        }
    }
}

/// The one-execution read behind both fetch and list: under `lock_path`, answer from
/// `kept_path` when [`reusable`], else run and keep. `after` runs on a reused fetch's result
/// (to put back `FETCH_HEAD`); `capture` reads what a fresh run left (the `FETCH_HEAD`).
#[allow(clippy::too_many_arguments)]
pub fn single_read(
    dir: &Path,
    kind: &str,
    lock_path: &Path,
    kept_path: &Path,
    key: &str,
    ttl_ms: u64,
    run: &dyn Fn() -> (i32, Vec<u8>, Vec<u8>),
    capture: &dyn Fn() -> Option<String>,
) -> (Kept, Outcome) {
    let asked = now_ms();
    let started = Instant::now();
    if let Ok(mut f) = crate::home_fs::OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .open(asks_path(lock_path))
    {
        let _ = f.write_all(b".");
    }
    let held = lock(lock_path, LOCK_WAIT);
    let wait_ms = started.elapsed().as_millis() as u64;
    if held.is_some()
        && let Some(kept) = read_kept(kept_path)
        && reusable(&kept, key, asked, now_ms(), ttl_ms)
    {
        let outcome = if kept.start_ms >= asked || kept.end_ms >= asked {
            Outcome::Shared
        } else {
            Outcome::Cached
        };
        record(
            dir,
            json!({"kind": kind, "outcome": outcome.as_str(), "waitMs": wait_ms, "exit": kept.exit}),
        );
        return (kept, outcome);
    }
    // Callers that ask within the gather window of this one's ask share its run: they come in
    // while it waits here, so its run begins after they asked. Without it, agents asking a few
    // milliseconds apart (a poll that fires for all of them) made two runs in turn, the second
    // waiting for the whole first one. A caller that already waited for the lock has passed it.
    // It waits only while they keep coming: each caller leaves a byte in `<lock>.asks` before it
    // waits for the lock, and the run begins once none came for [`GATHER_QUIET`] (a lone
    // caller's cost), or at the window's end.
    if held.is_some() {
        let until = asked.saturating_add(gather_ms());
        let mut seen = asks_len(lock_path);
        while now_ms() < until {
            let left = until.saturating_sub(now_ms());
            std::thread::sleep(GATHER_QUIET.min(Duration::from_millis(left)));
            let n = asks_len(lock_path);
            if n == seen {
                break;
            }
            seen = n;
        }
        if seen > 4096 {
            let asks = crate::home_fs::OpenOptions::new()
                .write(true)
                .open(asks_path(lock_path));
            let _ = asks.and_then(|f| f.set_len(0));
        }
    }
    let start_ms = now_ms();
    let cpu_before = children_cpu_ms();
    let (exit, out, err) = run();
    let end_ms = now_ms();
    let cpu_ms = cpu_since(cpu_before);
    let kept = Kept {
        key: key.to_owned(),
        start_ms,
        end_ms,
        exit,
        stdout: String::from_utf8_lossy(&out).into_owned(),
        stderr: String::from_utf8_lossy(&err).into_owned(),
        fetch_head: if exit == 0 { capture() } else { None },
        etag: None,
    };
    let outcome = if held.is_some() {
        Outcome::Ran
    } else {
        Outcome::Unshared
    };
    if held.is_some() && out.len() + err.len() <= MAX_KEPT {
        write_kept(kept_path, &kept);
    }
    drop(held);
    record(
        dir,
        with_cpu(
            json!({"kind": kind, "outcome": outcome.as_str(), "waitMs": wait_ms,
                   "runMs": end_ms.saturating_sub(start_ms), "exit": exit}),
            cpu_ms,
        ),
    );
    (kept, outcome)
}

/// A collated `git fetch`: the exit the caller reads.
#[allow(clippy::too_many_arguments)]
pub(super) fn fetch(
    dir: &Path,
    git: &str,
    args: &[String],
    cwd: &Path,
    path_env: &str,
    common: &Path,
    git_dir: &Path,
    key: &str,
) -> i32 {
    let repo_lock = dir.join(format!("fetch-{}.lock", hex32(&common.to_string_lossy())));
    let kept_path = dir.join(format!("fetch-{}.json", hex32(key)));
    let ttl_ms = env_u64(FETCH_TTL_ENV, DEFAULT_FETCH_TTL_S) * 1000;
    let head = git_dir.join("FETCH_HEAD");
    let run = || run_kept(git, args, cwd, path_env);
    let capture = || {
        std::fs::read_to_string(&head)
            .ok()
            .filter(|t| t.len() <= MAX_KEPT)
    };
    let (kept, outcome) = single_read(
        dir, "fetch", &repo_lock, &kept_path, key, ttl_ms, &run, &capture,
    );
    if matches!(outcome, Outcome::Shared | Outcome::Cached)
        && let Some(text) = &kept.fetch_head
    {
        let _ = crate::home_fs::write(&head, text);
    }
    replay(&kept)
}

/// A collated `git ls-remote`.
pub(super) fn ls_remote(
    dir: &Path,
    git: &str,
    args: &[String],
    cwd: &Path,
    path_env: &str,
    key: &str,
) -> i32 {
    let h = hex32(key);
    let lock_path = dir.join(format!("ls-remote-{h}.lock"));
    let kept_path = dir.join(format!("ls-remote-{h}.json"));
    let ttl_ms = env_u64(LS_REMOTE_TTL_ENV, DEFAULT_LS_REMOTE_TTL_S) * 1000;
    let run = || run_kept(git, args, cwd, path_env);
    let (kept, _) = single_read(
        dir,
        "ls-remote",
        &lock_path,
        &kept_path,
        key,
        ttl_ms,
        &run,
        &|| None,
    );
    replay(&kept)
}

/// A history walk keyed by the repository's ref tips. The key is stable while the refs are
/// stable, so this uses an effectively unbounded successful TTL. Failures are never cached by
/// `single_read`, which keeps a transient local failure fail-open on the next poll.
#[allow(clippy::too_many_arguments)]
pub fn history(
    dir: &Path,
    git: &str,
    args: &[String],
    cwd: &Path,
    path_env: &str,
    common: &Path,
    key: &str,
) -> i32 {
    let h = hex32(key);
    let scope = hex32(&common.to_string_lossy());
    let lock_path = dir.join(format!("history-{scope}-{h}.lock"));
    let kept_path = dir.join(format!("history-{h}.json"));
    let run = || {
        let (slot, _) = take_slot(dir, scan_slots(), SLOT_WAIT);
        run_kept_with_slot(git, args, cwd, path_env, slot)
    };
    let (kept, _) = single_read(
        dir,
        "history",
        &lock_path,
        &kept_path,
        key,
        u64::MAX,
        &run,
        &|| None,
    );
    replay(&kept)
}

/// The number of scan slots on this machine.
/// [`SCAN_SLOTS_ENV`] over the setting [`SETTING_SCAN_SLOTS`] over a quarter of the cores (at
/// least 2).
pub fn scan_slots() -> usize {
    let cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4);
    scan_slots_with(
        std::env::var(SCAN_SLOTS_ENV).ok().as_deref(),
        setting_u64(SETTING_SCAN_SLOTS),
        cores,
    )
}

/// The slots for the switch's value `env`, the setting's `setting` and `cores` cores. A setting of
/// 0 (or none) keeps the default.
pub fn scan_slots_with(env: Option<&str>, setting: Option<u64>, cores: usize) -> usize {
    let default = (cores / 4).max(2) as u64;
    env.and_then(|v| v.trim().parse::<u64>().ok())
        .or(setting.filter(|n| *n > 0))
        .unwrap_or(default)
        .max(1) as usize
}

/// The CPU-seconds one scan may use: [`SCAN_CPU_ENV`] over the setting [`SETTING_SCAN_CPU`] over
/// the default (1800). 0 is no limit.
pub fn scan_cpu_s() -> u64 {
    scan_cpu_with(
        std::env::var(SCAN_CPU_ENV).ok().as_deref(),
        setting_u64(SETTING_SCAN_CPU),
    )
}

/// [`scan_cpu_s`] for the switch's value `env` and the setting's `setting`.
pub fn scan_cpu_with(env: Option<&str>, setting: Option<u64>) -> u64 {
    env.and_then(|v| v.trim().parse::<u64>().ok())
        .or(setting)
        .unwrap_or(DEFAULT_SCAN_CPU_S)
}

/// A whole-number setting, `None` when it is unset or not one.
fn setting_u64(key: &str) -> Option<u64> {
    match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => {
            crate::user_settings::value(&doc, key).and_then(|v| v.as_u64())
        }
        _ => None,
    }
}

/// CPU milliseconds (user + system) this process's waited-for children have used; `None` where it
/// can't be read.
pub fn children_cpu_ms() -> Option<u64> {
    #[cfg(unix)]
    {
        // SAFETY: getrusage into a zeroed struct this function owns.
        let mut ru: libc::rusage = unsafe { std::mem::zeroed() };
        if unsafe { libc::getrusage(libc::RUSAGE_CHILDREN, &mut ru) } != 0 {
            return None;
        }
        let ms = |t: libc::timeval| t.tv_sec as u64 * 1000 + t.tv_usec as u64 / 1000;
        Some(ms(ru.ru_utime) + ms(ru.ru_stime))
    }
    #[cfg(not(unix))]
    {
        None
    }
}

/// The children's CPU milliseconds since `before`.
pub fn cpu_since(before: Option<u64>) -> Option<u64> {
    Some(children_cpu_ms()?.saturating_sub(before?))
}

/// `row` with `cpuMs` when it is known.
pub fn with_cpu(mut row: Value, cpu_ms: Option<u64>) -> Value {
    if let (Some(obj), Some(ms)) = (row.as_object_mut(), cpu_ms) {
        obj.insert("cpuMs".into(), json!(ms));
    }
    row
}

/// Takes one of `slots` scan slots under `dir`, waiting up to `wait`: the slot's lock and the
/// wait. `None` past the wait.
pub fn take_slot(dir: &Path, slots: usize, wait: Duration) -> (Option<FileLock>, Duration) {
    let start = Instant::now();
    let open = |i: usize| {
        crate::home_fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(dir.join(format!("scan-slot-{i}.lock")))
            .ok()
    };
    // Start at a different slot per process, so waiters do not all try slot 0 first.
    let first = std::process::id() as usize % slots.max(1);
    let mut nap = Duration::from_millis(20);
    loop {
        for k in 0..slots {
            let Some(file) = open((first + k) % slots) else {
                continue;
            };
            if let Ok(held) = FileLock::try_take(file, Kind::Exclusive) {
                return (Some(held), start.elapsed());
            }
        }
        if start.elapsed() >= wait {
            return (None, start.elapsed());
        }
        // A bounded wait for a scan to end: nothing signals that.
        std::thread::sleep(nap);
        nap = (nap * 2).min(Duration::from_millis(250));
    }
}

/// Limits this process's CPU time to `cpu_s` seconds (its children inherit it); 0 leaves it.
#[cfg(unix)]
fn limit_cpu(cpu_s: u64) {
    if cpu_s == 0 {
        return;
    }
    let mut lim = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: getrlimit and setrlimit on this process, into a struct this function owns.
    unsafe {
        if libc::getrlimit(libc::RLIMIT_CPU, &mut lim) == 0 {
            let want = cpu_s as libc::rlim_t;
            if lim.rlim_max == libc::RLIM_INFINITY || want < lim.rlim_max {
                lim.rlim_cur = want;
                libc::setrlimit(libc::RLIMIT_CPU, &lim);
            }
        }
    }
}

/// Where a scan holds its slot's lock: high, out of the way of descriptors a caller's shell set
/// up (`9>lock; find ...`).
const SLOT_FD: i32 = 213;

/// Runs a scan in its turn: the slot's lock goes with the scan (a copy at descriptor [`SLOT_FD`]), so it
/// stays taken while the scan runs even if this process is killed, and the scan runs under
/// [`SCAN_CPU_ENV`]'s CPU bound. The scan's exit, or 127.
pub fn run_scan(program: &str, args: &[String], path_env: &str, slot: Option<FileLock>) -> i32 {
    #[cfg(unix)]
    limit_cpu(scan_cpu_s());
    let mut cmd = Command::new(program);
    cmd.args(args).env("PATH", path_env).env(DONE_ENV, "1");
    #[cfg(unix)]
    {
        use std::os::fd::AsFd;
        // The scan stays in the caller's process group, so a Ctrl-C or a group kill reaches it.
        // SAFETY: getpgrp has no preconditions.
        cmd.process_group(unsafe { libc::getpgrp() });
        if let Some(held) = &slot {
            let _ = cmd.inherit_fd(held.file().as_fd(), SLOT_FD);
        }
    }
    let code = match cmd.spawn() {
        Ok(mut child) => child.wait().map(exit_code).unwrap_or(1),
        Err(e) => {
            eprintln!("{program}: {e}");
            127
        }
    };
    drop(slot);
    code
}

/// Runs a history walk with captured output while holding its scan slot. The captured result is
/// replayed to every caller that has the same ref-tip key.
fn run_kept_with_slot(
    program: &str,
    args: &[String],
    cwd: &Path,
    path_env: &str,
    slot: Option<FileLock>,
) -> (i32, Vec<u8>, Vec<u8>) {
    #[cfg(unix)]
    limit_cpu(env_u64(SCAN_CPU_ENV, DEFAULT_SCAN_CPU_S));
    let mut cmd = Command::new(program);
    cmd.args(args)
        .current_dir(cwd)
        .env("PATH", path_env)
        .env(DONE_ENV, "1")
        .stdin(Stdio::null());
    #[cfg(unix)]
    {
        use std::os::fd::AsFd;
        // SAFETY: getpgrp has no preconditions.
        cmd.process_group(unsafe { libc::getpgrp() });
        if let Some(held) = &slot {
            let _ = cmd.inherit_fd(held.file().as_fd(), SLOT_FD);
        }
    }
    let result = cmd.output();
    drop(slot);
    match result {
        Ok(out) => (exit_code(out.status), out.stdout, out.stderr),
        Err(e) => (
            127,
            Vec::new(),
            format!("collate: {program}: {e}\n").into_bytes(),
        ),
    }
}

/// Counts by kind over `rows`: requested, executed (ran or unshared), shared, cached, and the
/// scans' waits.
pub fn stats_of(rows: &[Value], since_ms: u64) -> Value {
    let mut by: std::collections::BTreeMap<String, (u64, u64, u64, u64, Vec<u64>, u64)> =
        Default::default();
    for row in rows {
        if row.get("atMs").and_then(Value::as_u64).unwrap_or(0) < since_ms {
            continue;
        }
        let kind = row.get("kind").and_then(Value::as_str).unwrap_or("?");
        let kind = match row.get("what").and_then(Value::as_str) {
            Some(w) => format!("{kind}:{w}"),
            None => kind.to_owned(),
        };
        let e = by.entry(kind).or_default();
        e.0 += 1;
        match row.get("outcome").and_then(Value::as_str).unwrap_or("") {
            "shared" => e.2 += 1,
            "cached" => e.3 += 1,
            // A 304: GitHub was asked (so executed) but it cost no rate limit.
            "revalidated" => {
                e.1 += 1;
                e.5 += 1;
            }
            _ => e.1 += 1,
        }
        e.4.push(row.get("waitMs").and_then(Value::as_u64).unwrap_or(0));
    }
    let mut out = serde_json::Map::new();
    for (kind, (requested, executed, shared, cached, mut waits, revalidated)) in by {
        waits.sort_unstable();
        let p50 = waits.get(waits.len() / 2).copied().unwrap_or(0);
        let max = waits.last().copied().unwrap_or(0);
        out.insert(
            kind,
            json!({"requested": requested, "executed": executed, "shared": shared,
                   "cached": cached, "revalidated": revalidated, "waitMsP50": p50,
                   "waitMsMax": max}),
        );
    }
    Value::Object(out)
}

/// The row's session, `"-"` for a call from no session acpmux started.
fn row_session(row: &Value) -> &str {
    row.get("session")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("-")
}

/// What collation cost and saved each session over `rows` since `since_ms` (RFD
/// collate-agent-intents, slice 4): calls `requested`, `executed` (it ran them), `saved` (another
/// session's run or a kept answer answered them: `shared` + `cached`), `waitMs` summed over every
/// call (time in a fetch's lock or a scan's queue), `runMs` and `cpuMs` summed over the calls it
/// ran (`cpuMs` only where the ledger has it), and `requested` by kind. `only` keeps one session.
pub fn stats_by_session(rows: &[Value], since_ms: u64, only: Option<&str>) -> Value {
    let mut out = serde_json::Map::new();
    for row in rows {
        if row.get("atMs").and_then(Value::as_u64).unwrap_or(0) < since_ms {
            continue;
        }
        let session = row_session(row);
        if only.is_some_and(|o| o != session) {
            continue;
        }
        let e = out.entry(session.to_owned()).or_insert_with(|| {
            json!({"requested": 0, "executed": 0, "saved": 0, "shared": 0, "cached": 0,
                   "waitMs": 0, "runMs": 0, "cpuMs": 0, "byKind": {}})
        });
        let n = |row: &Value, k: &str| row.get(k).and_then(Value::as_u64).unwrap_or(0);
        let bump = |e: &mut Value, k: &str, by: u64| {
            if let Some(v) = e.get_mut(k) {
                *v = json!(v.as_u64().unwrap_or(0) + by);
            }
        };
        bump(e, "requested", 1);
        bump(e, "waitMs", n(row, "waitMs"));
        match row.get("outcome").and_then(Value::as_str).unwrap_or("") {
            o @ ("shared" | "cached") => {
                bump(e, "saved", 1);
                bump(e, o, 1);
            }
            _ => {
                bump(e, "executed", 1);
                bump(e, "runMs", n(row, "runMs"));
                bump(e, "cpuMs", n(row, "cpuMs"));
            }
        }
        let kind = row.get("kind").and_then(Value::as_str).unwrap_or("?");
        if let Some(by) = e.get_mut("byKind").and_then(Value::as_object_mut) {
            let c = by.entry(kind.to_owned()).or_insert(json!(0));
            *c = json!(c.as_u64().unwrap_or(0) + 1);
        }
    }
    Value::Object(out)
}

/// The ledger's rows, the moved-aside part first. With `session`, only lines naming it are parsed.
pub fn ledger_rows(dir: &Path, session: Option<&str>) -> Vec<Value> {
    let needle = session.map(|s| format!("\"session\":{}", json!(s)));
    ["ledger.1.jsonl", "ledger.jsonl"]
        .iter()
        .filter_map(|f| std::fs::read_to_string(dir.join(f)).ok())
        .flat_map(|text| {
            text.lines()
                .filter(|l| needle.as_deref().is_none_or(|n| l.contains(n)))
                .filter_map(|l| serde_json::from_str(l).ok())
                .collect::<Vec<Value>>()
        })
        .collect()
}

/// One session's cost for `acpmux info` (`None` when collation is off or it has no rows): fails
/// open, a read error is no row.
pub fn session_cost(session: &str) -> Option<Value> {
    if !enabled() {
        return None;
    }
    let dir = state_dir()?;
    let rows = ledger_rows(&dir, Some(session));
    stats_by_session(&rows, 0, Some(session))
        .get(session)
        .cloned()
}

/// Adds `collate` (this machine's [`session_cost`] for its `sessionId`) to a session's record.
pub fn add_session_cost(record: &mut Value) {
    let Some(id) = record
        .get("sessionId")
        .and_then(Value::as_str)
        .map(str::to_owned)
    else {
        return;
    };
    if let (Some(cost), Some(obj)) = (session_cost(&id), record.as_object_mut()) {
        obj.insert("collate".into(), cost);
    }
}

/// [`add_session_cost`] by value, for `session_info(..).map(..)` callers.
pub fn with_session_cost(mut record: Value) -> Value {
    add_session_cost(&mut record);
    record
}

/// The `info` text line for a record [`add_session_cost`] filled, `None` when collation is off.
pub fn session_cost_line(record: &Value) -> Option<String> {
    let c = record.get("collate")?;
    let n = |k: &str| c.get(k).and_then(Value::as_u64).unwrap_or(0);
    Some(format!(
        "collate:   {} calls, {} ran, {} saved, wait {} ms, cpu {} ms",
        n("requested"),
        n("executed"),
        n("saved"),
        n("waitMs"),
        n("cpuMs")
    ))
}

/// [`session_cost_line`] as a suffix for the line before it: a newline and the line, or nothing.
pub fn session_cost_suffix(record: &Value) -> String {
    session_cost_line(record)
        .map(|l| format!("\n{l}"))
        .unwrap_or_default()
}

/// `acpmux collate stats --by-session [--session ID] [--since-s N] [--json]`.
pub fn stats_by_session_main(
    since_s: Option<u64>,
    only: Option<&str>,
    json_out: bool,
) -> anyhow::Result<()> {
    let Some(dir) = state_dir() else {
        anyhow::bail!("collate: no cache dir")
    };
    let rows = ledger_rows(&dir, only);
    let since = since_s
        .map(|s| now_ms().saturating_sub(s * 1000))
        .unwrap_or(0);
    let stats = stats_by_session(&rows, since, only);
    if json_out {
        println!(
            "{}",
            serde_json::to_string_pretty(&stats).unwrap_or_default()
        );
        return Ok(());
    }
    let Some(map) = stats.as_object().filter(|m| !m.is_empty()) else {
        println!(
            "nothing collated yet ({})",
            dir.join("ledger.jsonl").display()
        );
        return Ok(());
    };
    let mut sessions: Vec<_> = map.iter().collect();
    // The sessions that ran the most CPU, then the most calls, first.
    let n = |s: &Value, k: &str| s.get(k).and_then(Value::as_u64).unwrap_or(0);
    sessions.sort_by_key(|(_, s)| std::cmp::Reverse((n(s, "cpuMs"), n(s, "requested"))));
    for (id, s) in sessions {
        println!(
            "{id:<38} requested {:>5}  executed {:>5}  saved {:>5}  wait {} ms  run {} ms  cpu {} ms",
            n(s, "requested"),
            n(s, "executed"),
            n(s, "saved"),
            n(s, "waitMs"),
            n(s, "runMs"),
            n(s, "cpuMs")
        );
    }
    Ok(())
}

/// `acpmux collate stats [--since-s N]`.
pub fn stats_main(since_s: Option<u64>, json_out: bool) -> anyhow::Result<()> {
    let Some(dir) = state_dir() else {
        anyhow::bail!("collate: no cache dir")
    };
    let rows = ledger_rows(&dir, None);
    let since = since_s
        .map(|s| now_ms().saturating_sub(s * 1000))
        .unwrap_or(0);
    let stats = stats_of(&rows, since);
    if json_out {
        println!(
            "{}",
            serde_json::to_string_pretty(&stats).unwrap_or_default()
        );
        return Ok(());
    }
    let Some(map) = stats.as_object().filter(|m| !m.is_empty()) else {
        println!(
            "nothing collated yet ({})",
            dir.join("ledger.jsonl").display()
        );
        return Ok(());
    };
    for (kind, s) in map {
        let n = |k: &str| s.get(k).and_then(Value::as_u64).unwrap_or(0);
        println!(
            "{kind:<16} requested {:>5}  executed {:>5}  shared {:>5}  cached {:>5}  304 {:>5}  wait p50 {} ms, max {} ms",
            n("requested"),
            n("executed"),
            n("shared"),
            n("cached"),
            n("revalidated"),
            n("waitMsP50"),
            n("waitMsMax")
        );
    }
    Ok(())
}
