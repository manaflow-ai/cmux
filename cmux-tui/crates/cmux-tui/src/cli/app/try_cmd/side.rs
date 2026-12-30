//! Side-try lifecycle management: `cmux app try ls`, `cmux app try end`, and bounded lifetime
//! reaping so `~/Library/Application Support/cmux-side/try-*` copies do not outlive their lane/PR
//! or run indefinitely while idle.

use cmux_tui_core::sort::SliceSortErased as _;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use cmux_json::JsonGet as _;
use cmux_process::Command as Process;
use serde_json::{Value, json};

use super::super::super::{GlobalArgs, OutputMode};

/// Default idle lifetime for a side try (2 hours). Set `CMUX_SIDE_TRY_IDLE_TTL_S=0` to disable.
pub(super) const DEFAULT_IDLE_TTL_SECS: u64 = 2 * 60 * 60;
pub(super) const IDLE_TTL_ENV: &str = "CMUX_SIDE_TRY_IDLE_TTL_S";
pub(super) const SIDE_ROOT_ENV: &str = "CMUX_SIDE_ROOT";
pub(super) const WATCH_VERB: &str = "__watch-side";
const WATCH_POLL_INTERVAL: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Action {
    List,
    End { target: EndTarget, keep: bool },
    Watch { name: String, ttl_secs: u64 },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum EndTarget {
    Name(String),
    Expired,
    All,
}

/// Parses `ls`/`list`, `end`, and `__watch-side` after `cmux app try`.
pub(super) fn parse(rest: &[String]) -> Option<Result<Action, String>> {
    match rest.first().map(String::as_str) {
        Some("ls" | "list") => {
            if let Some(extra) = rest.get(1) {
                return Some(Err(format!("unexpected argument: {extra}")));
            }
            Some(Ok(Action::List))
        }
        Some("end") => Some(parse_end(rest.get(1..).unwrap_or_default())),
        Some(verb) if verb == WATCH_VERB => Some(parse_watch(rest.get(1..).unwrap_or_default())),
        _ => None,
    }
}

fn parse_end(args: &[String]) -> Result<Action, String> {
    let mut keep = false;
    let mut target: Option<EndTarget> = None;
    for arg in args {
        match arg.as_str() {
            "--keep" => keep = true,
            "--expired" => {
                if target.is_some() {
                    return Err("pass only one of NAME, --expired, or --all".to_owned());
                }
                target = Some(EndTarget::Expired);
            }
            "--all" => {
                if target.is_some() {
                    return Err("pass only one of NAME, --expired, or --all".to_owned());
                }
                target = Some(EndTarget::All);
            }
            other if other.starts_with('-') => return Err(format!("unexpected flag: {other}")),
            name => {
                if target.is_some() {
                    return Err("pass only one of NAME, --expired, or --all".to_owned());
                }
                validate_side_name(name)?;
                target = Some(EndTarget::Name(name.to_owned()));
            }
        }
    }
    let Some(target) = target else {
        return Err("usage: cmux app try end <NAME|--expired|--all> [--keep]".to_owned());
    };
    Ok(Action::End { target, keep })
}

fn parse_watch(args: &[String]) -> Result<Action, String> {
    let Some(name) = args.first() else {
        return Err("missing side instance name".to_owned());
    };
    validate_side_name(name)?;
    let mut ttl_secs = default_idle_ttl_secs();
    let mut iter = args.iter().skip(1);
    while let Some(arg) = iter.next() {
        if arg == "--ttl" {
            let value = iter.next().ok_or("--ttl requires seconds")?;
            ttl_secs = value.parse::<u64>().map_err(|_| format!("invalid --ttl: {value}"))?;
        } else if let Some(value) = arg.strip_prefix("--ttl=") {
            ttl_secs = value.parse::<u64>().map_err(|_| format!("invalid --ttl: {value}"))?;
        } else {
            return Err(format!("unexpected argument: {arg}"));
        }
    }
    Ok(Action::Watch { name: name.clone(), ttl_secs })
}

fn validate_side_name(name: &str) -> Result<(), String> {
    let valid = !name.is_empty()
        && name.len() <= 64
        && name.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        && !name.starts_with('-');
    if valid { Ok(()) } else { Err(format!("invalid side try name: {name}")) }
}

pub(super) fn default_idle_ttl_secs() -> u64 {
    std::env::var(IDLE_TTL_ENV)
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .unwrap_or(DEFAULT_IDLE_TTL_SECS)
}

pub(super) fn side_root() -> Option<PathBuf> {
    if let Some(root) = std::env::var_os(SIDE_ROOT_ENV).filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(root));
    }
    let home = std::env::var_os("HOME").filter(|v| !v.is_empty())?;
    Some(PathBuf::from(home).join("Library/Application Support/cmux-side"))
}

/// Metadata and live process summary for one side try under `$CMUX_SIDE_ROOT`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct SideEntry {
    pub name: String,
    pub dir: PathBuf,
    pub app: Option<PathBuf>,
    pub pid: Option<i32>,
    /// Recorded app PID corroborated by the process snapshot, excluding helpers.
    pub app_pid: Option<i32>,
    pub running: bool,
    pub pids: Vec<i32>,
    pub source: Option<String>,
    pub repo: Option<PathBuf>,
    pub head: Option<String>,
    pub owner_pid: Option<i32>,
    pub started_at: u64,
    pub last_activity_at: u64,
    pub idle_ttl_s: u64,
    pub expired_reason: Option<String>,
}

impl SideEntry {
    pub(super) fn json(&self, now_secs: u64) -> Value {
        let age_s = now_secs.saturating_sub(self.started_at);
        let idle_s = now_secs.saturating_sub(self.last_activity_at);
        json!({
            "name": self.name,
            "dir": self.dir.to_string_lossy(),
            "app": self.app.as_ref().map(|p| p.to_string_lossy().into_owned()),
            "running": self.running,
            "pid": self.pid,
            "app_pid": self.app_pid,
            "app_running": self.app_pid.is_some(),
            "process_count": self.pids.len(),
            "pids": self.pids,
            "source": self.source,
            "repo": self.repo.as_ref().map(|p| p.to_string_lossy().into_owned()),
            "head": self.head,
            "owner_pid": self.owner_pid,
            "age_s": age_s,
            "idle_s": idle_s,
            "idle_ttl_s": self.idle_ttl_s,
            "expired": self.expired_reason.is_some(),
            "expired_reason": self.expired_reason,
        })
    }
}

/// Process table abstraction so listing and stopping side tries can be tested deterministically.
pub(super) trait ProcessEnv {
    /// Returns `(pid, executable_path)` for running processes.
    fn list_processes(&self) -> Vec<(i32, String)>;
    fn is_alive(&self, pid: i32) -> bool;
    fn send_term(&self, pid: i32);
    fn send_kill(&self, pid: i32);
    fn sleep(&self, dur: Duration);
}

struct SystemProcesses;

impl ProcessEnv for SystemProcesses {
    fn list_processes(&self) -> Vec<(i32, String)> {
        let Ok(out) = Process::new("ps").args(["-axo", "pid=,comm="]).output() else {
            return Vec::new();
        };
        if !out.status.success() {
            return Vec::new();
        }
        String::from_utf8_lossy(&out.stdout)
            .lines()
            .filter_map(|line| {
                let trimmed = line.trim_start();
                let (pid_str, rest) = trimmed.split_once(char::is_whitespace)?;
                let pid = pid_str.parse::<i32>().ok().filter(|p| *p > 0)?;
                Some((pid, rest.trim_start().to_owned()))
            })
            .collect()
    }

    fn is_alive(&self, pid: i32) -> bool {
        cmux_process::pid::running(pid)
    }

    fn send_term(&self, pid: i32) {
        if pid > 0 {
            // SAFETY: pid came from this side instance's recorded pid or matching `<app>/` prefix.
            unsafe {
                libc::kill(pid, libc::SIGTERM);
            }
        }
    }

    fn send_kill(&self, pid: i32) {
        if pid > 0 {
            // SAFETY: pid came from this side instance's recorded pid or matching `<app>/` prefix.
            unsafe {
                libc::kill(pid, libc::SIGKILL);
            }
        }
    }

    fn sleep(&self, dur: Duration) {
        std::thread::sleep(dur);
    }
}

fn parse_marker(path: &Path) -> BTreeMap<String, String> {
    let Ok(text) = fs::read_to_string(path) else {
        return BTreeMap::new();
    };
    text.lines()
        .filter_map(|line| {
            let (k, v) = line.split_once('=')?;
            Some((k.trim().to_owned(), v.trim().to_owned()))
        })
        .collect()
}

fn file_mtime_secs(path: &Path) -> Option<u64> {
    fs::metadata(path).ok()?.modified().ok()?.duration_since(UNIX_EPOCH).ok().map(|d| d.as_secs())
}

fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// Evaluates whether a side try has exceeded its lifetime (lane/worktree ended, PR closed/merged,
/// owner exited, or idle past `idle_ttl_s`).
#[allow(clippy::too_many_arguments)]
pub(super) fn expiration_reason(
    source: Option<&str>,
    repo: Option<&Path>,
    owner_pid: Option<i32>,
    last_activity_at: u64,
    idle_ttl_s: u64,
    now_secs: u64,
    procs: &dyn ProcessEnv,
    pr_state: &dyn Fn(u64) -> Option<String>,
) -> Option<String> {
    if let Some(dir) = source.and_then(|s| s.strip_prefix("dir:")) {
        if !dir.is_empty() && !Path::new(dir).exists() {
            return Some(format!("lane checkout ended ({dir} no longer exists)"));
        }
    } else if let Some(repo) = repo
        && !repo.exists()
    {
        return Some(format!("lane checkout ended ({} no longer exists)", repo.display()));
    }
    if let Some(pr_str) = source.and_then(|s| s.strip_prefix("pr:"))
        && let Ok(number) = pr_str.parse::<u64>()
        && let Some(state) = pr_state(number)
        && matches!(state.as_str(), "CLOSED" | "MERGED")
    {
        return Some(format!("PR #{number} is {}", state.to_ascii_lowercase()));
    }
    if let Some(owner) = owner_pid
        && !procs.is_alive(owner)
    {
        return Some(format!("owner process {owner} exited"));
    }
    if idle_ttl_s > 0 {
        let idle_s = now_secs.saturating_sub(last_activity_at);
        if idle_s >= idle_ttl_s {
            return Some(format!(
                "idle for {} (limit {})",
                format_duration(idle_s),
                format_duration(idle_ttl_s)
            ));
        }
    }
    None
}

/// Scans `root` and returns every side instance with live process counts and expiration state.
pub(super) fn list_sides(
    root: &Path,
    now_secs: u64,
    default_ttl_s: u64,
    procs: &dyn ProcessEnv,
    pr_state: &dyn Fn(u64) -> Option<String>,
) -> Vec<SideEntry> {
    let Ok(read_dir) = fs::read_dir(root) else {
        return Vec::new();
    };
    let all_procs = procs.list_processes();
    let mut dirs: Vec<(String, PathBuf)> = read_dir
        .filter_map(Result::ok)
        .filter_map(|entry| {
            let dir = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') || !dir.join(".side-instance").is_file() {
                return None;
            }
            Some((name, dir))
        })
        .collect();
    dirs.sort_by_erased(|a, b| a.0.cmp(&b.0));

    dirs.into_iter()
        .map(|(name, dir)| {
            let marker = parse_marker(&dir.join(".side-instance"));
            let app = marker.get("app").filter(|s| !s.is_empty()).map(PathBuf::from);
            let socket = marker.get("socket").filter(|s| !s.is_empty()).map(PathBuf::from);
            let state: Value = fs::read(dir.join("state.json"))
                .ok()
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .unwrap_or(Value::Null);
            let pid = fs::read_to_string(dir.join("pid"))
                .ok()
                .and_then(|s| s.trim().parse::<i32>().ok())
                .filter(|p| *p > 0);
            // A parked display or daemon can outlive the app window. Keep the recorded
            // PID for existing consumers, but report the corroborated app process separately.
            let app_pid = pid.filter(|recorded| {
                app.as_ref().is_some_and(|app| {
                    let prefix = format!("{}/Contents/MacOS/", app.to_string_lossy());
                    all_procs
                        .iter()
                        .any(|(actual, comm)| actual == recorded && comm.starts_with(&prefix))
                })
            });
            let app_prefix = app.as_ref().map(|a| format!("{}/", a.to_string_lossy()));
            let mut pids: Vec<i32> = app_prefix
                .as_deref()
                .map(|prefix| {
                    all_procs
                        .iter()
                        .filter(|(_, comm)| comm.starts_with(prefix))
                        .map(|(p, _)| *p)
                        .collect()
                })
                .unwrap_or_default();
            if let Some(park_pid) = fs::read_to_string(dir.join("park.pid"))
                .ok()
                .and_then(|s| s.trim().parse::<i32>().ok())
                .filter(|p| *p > 0 && procs.is_alive(*p))
                && !pids.contains(&park_pid)
            {
                pids.push(park_pid);
            }
            let running = pid.is_some_and(|p| pids.contains(&p)) || !pids.is_empty();
            let source = state.get_str("try_source").map(str::to_owned);
            let repo = state.get_str("try_repo").filter(|s| !s.is_empty()).map(PathBuf::from);
            let head = state.get_str("try_head").map(str::to_owned);
            let owner_pid = state
                .get("owner_pid")
                .and_then(Value::as_i64)
                .and_then(|v| i32::try_from(v).ok())
                .filter(|p| *p > 0);
            let fallback_ts = file_mtime_secs(&dir.join("pid"))
                .or_else(|| file_mtime_secs(&dir.join(".side-instance")))
                .unwrap_or(now_secs);
            let started_at = state.get("started_at").and_then(Value::as_u64).unwrap_or(fallback_ts);
            let mut last_activity_at =
                state.get("last_activity_at").and_then(Value::as_u64).unwrap_or(started_at);
            for probe in [
                dir.join("app.stdout.log"),
                dir.join("app.stderr.log"),
                dir.join("pid"),
                dir.join("state.json"),
            ] {
                if let Some(ts) = file_mtime_secs(&probe) {
                    last_activity_at = last_activity_at.max(ts);
                }
            }
            if let Some(sock) = &socket
                && let Some(ts) = file_mtime_secs(sock)
            {
                last_activity_at = last_activity_at.max(ts);
            }
            let idle_ttl_s =
                state.get("idle_ttl_s").and_then(Value::as_u64).unwrap_or(default_ttl_s);
            let expired_reason = expiration_reason(
                source.as_deref(),
                repo.as_deref(),
                owner_pid,
                last_activity_at,
                idle_ttl_s,
                now_secs,
                procs,
                pr_state,
            );
            SideEntry {
                name,
                dir,
                app,
                pid,
                app_pid,
                running,
                pids,
                source,
                repo,
                head,
                owner_pid,
                started_at,
                last_activity_at,
                idle_ttl_s,
                expired_reason,
            }
        })
        .collect()
}

/// Stops all processes belonging to `entry` (SIGTERM then SIGKILL stragglers) and removes its
/// folder unless `keep` is true.
pub(super) fn end_entry(
    entry: &SideEntry,
    keep: bool,
    procs: &dyn ProcessEnv,
) -> Result<usize, String> {
    let mut targets = entry.pids.clone();
    if let Some(pid) = entry.pid
        && procs.is_alive(pid)
        && !targets.contains(&pid)
    {
        targets.push(pid);
    }
    let stopped = targets.len();
    for &pid in &targets {
        procs.send_term(pid);
    }
    if !targets.is_empty() {
        for _ in 0..25 {
            if targets.iter().all(|&pid| !procs.is_alive(pid)) {
                break;
            }
            procs.sleep(Duration::from_millis(200));
        }
        for &pid in &targets {
            if procs.is_alive(pid) {
                procs.send_kill(pid);
            }
        }
    }
    let _ = fs::remove_file(entry.dir.join("pid"));
    let _ = fs::remove_file(entry.dir.join("park.pid"));
    if !keep {
        // When the checkout's side-instance.sh is still present, let it clear per-bundle state
        // (caches, preferences, ~/.acpmux/builds/<key>) before ensuring `entry.dir` is removed.
        if let Some(script) = entry
            .repo
            .as_ref()
            .map(|r| r.join("scripts/cmux-next/side-instance.sh"))
            .filter(|p| p.is_file())
            && let Some(root) = entry.dir.parent()
        {
            let _ = Process::new(&script)
                .args(["remove", &entry.name])
                .env(SIDE_ROOT_ENV, root)
                .stdin(cmux_process::Stdio::null())
                .stdout(cmux_process::Stdio::null())
                .stderr(cmux_process::Stdio::null())
                .status();
        }
        if entry.dir.exists() {
            fs::remove_dir_all(&entry.dir)
                .map_err(|error| format!("{}: {error}", entry.dir.display()))?;
        }
    }
    Ok(stopped)
}

/// Reaps any expired side tries under `$CMUX_SIDE_ROOT` (best effort, never fails caller).
pub(super) fn reap_expired_best_effort() -> usize {
    let Some(root) = side_root() else {
        return 0;
    };
    let procs = SystemProcesses;
    let entries = list_sides(&root, now_secs(), default_idle_ttl_secs(), &procs, &|_| None);
    let mut reaped = 0;
    for entry in entries.iter().filter(|e| e.expired_reason.is_some()) {
        if end_entry(entry, false, &procs).is_ok() {
            reaped += 1;
        }
    }
    reaped
}

/// Spawns a detached background watchdog for side try `name` so it ends automatically when its
/// lane/PR ends or after its idle TTL.
pub(super) fn spawn_watchdog(name: &str) {
    let ttl = default_idle_ttl_secs();
    if ttl == 0 {
        return;
    }
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let mut cmd = Process::new(exe);
    cmd.args(["app", "try", WATCH_VERB, name, "--ttl", &ttl.to_string()])
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        // Its own session: the `cmux app try` that started it, and the terminal or ssh session
        // that ran that, end long before the try does; a SIGHUP must not take the watchdog along.
        .new_session();
    // Detached: a cmux_process Child that is dropped ends its process, so `let _ = cmd.spawn()`
    // killed every watchdog at once and no side try was ever ended by its idle TTL or its lane
    // ending (2026-12-10: a try whose checkout was gone ran 15 h on a display worker, its windows
    // over every look's app).
    if let Ok(mut child) = cmd.spawn() {
        child.detach("the side try's watchdog outlives the `cmux app try` that starts it");
    }
}

pub(super) fn run(global: &GlobalArgs, action: &Action) -> i32 {
    let Some(root) = side_root() else {
        return super::failure(
            "try.no_state",
            "HOME is not set; cannot locate cmux-side",
            global.output,
        );
    };
    let procs = SystemProcesses;
    match action {
        Action::List => run_list(global, &root, &procs),
        Action::End { target, keep } => run_end(global, &root, target, *keep, &procs),
        Action::Watch { name, ttl_secs } => run_watch(&root, name, *ttl_secs, &procs),
    }
}

fn run_list(global: &GlobalArgs, root: &Path, procs: &dyn ProcessEnv) -> i32 {
    let now = now_secs();
    let entries = list_sides(root, now, default_idle_ttl_secs(), procs, &|_| None);
    if global.output != OutputMode::Human {
        let items: Vec<Value> = entries.iter().map(|e| e.json(now)).collect();
        return super::super::super::wire::print_local_success(
            &json!({ "root": root.to_string_lossy(), "tries": items }),
            global.output,
        );
    }
    if entries.is_empty() {
        println!("no side tries under {}", root.display());
        return 0;
    }
    for e in &entries {
        let state = if e.app_pid.is_some() {
            format!("running ({} proc)", e.pids.len().max(1))
        } else if e.running {
            format!("helpers only ({} proc)", e.pids.len())
        } else {
            "stopped".to_owned()
        };
        let age = format_duration(now.saturating_sub(e.started_at));
        let expiry = match &e.expired_reason {
            Some(why) => format!("EXPIRED: {why}"),
            None if e.idle_ttl_s > 0 => {
                let left = e.idle_ttl_s.saturating_sub(now.saturating_sub(e.last_activity_at));
                format!("idle ttl {} left", format_duration(left))
            }
            None => "no ttl".to_owned(),
        };
        let src = e.source.as_deref().unwrap_or("-");
        println!("{}  {state}  age {age}  {expiry}  source={src}", e.name);
    }
    0
}

fn run_end(
    global: &GlobalArgs,
    root: &Path,
    target: &EndTarget,
    keep: bool,
    procs: &dyn ProcessEnv,
) -> i32 {
    let now = now_secs();
    let pr_lookup = |number: u64| lookup_pr_state(number);
    let entries = list_sides(root, now, default_idle_ttl_secs(), procs, &pr_lookup);
    let selected: Vec<&SideEntry> = match target {
        EndTarget::Name(name) => entries.iter().filter(|e| e.name == *name).collect(),
        EndTarget::Expired => entries.iter().filter(|e| e.expired_reason.is_some()).collect(),
        EndTarget::All => entries.iter().collect(),
    };
    if selected.is_empty() {
        if let EndTarget::Name(name) = target {
            return super::failure(
                "try.side_not_found",
                &format!("no side try named {name} under {}", root.display()),
                global.output,
            );
        }
        let msg = match target {
            EndTarget::Expired => "no expired side tries to end",
            EndTarget::All => "no side tries to end",
            EndTarget::Name(_) => "no matching side try",
        };
        if global.output == OutputMode::Human {
            println!("{msg}");
            return 0;
        }
        return super::super::super::wire::print_local_success(
            &json!({ "ended": [], "message": msg }),
            global.output,
        );
    }
    let mut ended = Vec::new();
    let mut errors = Vec::new();
    for entry in selected {
        match end_entry(entry, keep, procs) {
            Ok(stopped) => ended.push(json!({
                "name": entry.name,
                "stopped_processes": stopped,
                "removed": !keep,
                "reason": entry.expired_reason,
            })),
            Err(error) => errors.push(format!("{}: {error}", entry.name)),
        }
    }
    if !errors.is_empty() {
        return super::failure("try.end_failed", &errors.join("; "), global.output);
    }
    if global.output != OutputMode::Human {
        return super::super::super::wire::print_local_success(
            &json!({ "ended": ended }),
            global.output,
        );
    }
    for item in &ended {
        let name = item.get_str("name").unwrap_or_default();
        let procs_n = item.get("stopped_processes").and_then(Value::as_u64).unwrap_or(0);
        let removed = if keep { "stopped (kept on disk)" } else { "stopped and removed" };
        println!("{name}: {removed} ({procs_n} process(es) ended)");
    }
    0
}

fn run_watch(root: &Path, name: &str, ttl_secs: u64, procs: &dyn ProcessEnv) -> i32 {
    let last_pr_check = std::cell::Cell::new(0u64);
    let cached_pr_state: std::cell::RefCell<Option<String>> = std::cell::RefCell::new(None);
    loop {
        procs.sleep(WATCH_POLL_INTERVAL);
        let now = now_secs();
        let pr_check = |number: u64| {
            if now.saturating_sub(last_pr_check.get()) >= 600 {
                last_pr_check.set(now);
                *cached_pr_state.borrow_mut() = lookup_pr_state(number);
            }
            cached_pr_state.borrow().clone()
        };
        let entries = list_sides(root, now, ttl_secs, procs, &pr_check);
        let Some(entry) = entries.into_iter().find(|e| e.name == name) else {
            return 0;
        };
        if entry.expired_reason.is_some() {
            let _ = end_entry(&entry, false, procs);
            return 0;
        }
        // Main app exited on its own: clean up any stray helper processes from its bundle and exit.
        let main_running = entry.pid.is_some_and(|p| entry.pids.contains(&p));
        if !main_running {
            if !entry.pids.is_empty() {
                let _ = end_entry(&entry, true, procs);
            }
            return 0;
        }
    }
}

fn lookup_pr_state(number: u64) -> Option<String> {
    // Prefer the shared `cmux-gh` cache when available to avoid burning direct GitHub quota.
    if let Ok(out) = Process::new("cmux-gh")
        .args(["status", "pr", &format!("manaflow-ai/cmux#{number}"), "--json"])
        .output()
        && out.status.success()
        && let Ok(val) = serde_json::from_slice::<Value>(&out.stdout)
        && let Some(state) = val.pointer("/data/state").and_then(Value::as_str)
        && !state.is_empty()
    {
        return Some(state.to_ascii_uppercase());
    }
    let out = Process::new("gh")
        .args(["pr", "view", &number.to_string(), "--json", "state", "--jq", ".state"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let state = String::from_utf8_lossy(&out.stdout).trim().to_ascii_uppercase();
    (!state.is_empty()).then_some(state)
}

pub(super) fn format_duration(secs: u64) -> String {
    if secs < 60 {
        format!("{secs}s")
    } else if secs < 3600 {
        format!("{}m", secs / 60)
    } else {
        format!("{}h{}m", secs / 3600, (secs % 3600) / 60)
    }
}

#[cfg(test)]
#[path = "side_tests.rs"]
mod tests;
