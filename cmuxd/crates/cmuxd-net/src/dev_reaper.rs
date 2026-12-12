//! Safe `__dev-reaper` for tagged macOS DEV bundles.
//!
//! When a tagged DEV app exits, reaps only helper executables that live inside
//! `<bundle>` (plus their descendant trees) — never external callers, shells,
//! or test harnesses that merely mention `<bundle>` as a CLI argument.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

/// One row of the OS process table.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessEntry {
    pub pid: i32,
    pub ppid: i32,
    pub command: String,
    pub exe: String,
}

/// Identifies a tagged DEV app bundle's owned processes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BundleMatcher {
    marker: String,
    owner: Option<String>,
}

impl BundleMatcher {
    pub fn new(bundle: &str, bundle_id: Option<&str>) -> Self {
        let trimmed = bundle.trim_end_matches('/');
        let name = trimmed.rsplit('/').next().unwrap_or(trimmed);
        Self {
            marker: format!("/{name}/"),
            owner: bundle_id
                .filter(|id| !id.is_empty())
                .map(|id| format!("--owner {id}:")),
        }
    }

    /// True only when `p` is an executable from inside the bundle (or a cmux helper
    /// owned by this bundle id). Callers passing the bundle path in argv do not match.
    pub fn owns_process(&self, p: &ProcessEntry) -> bool {
        let base = p.exe.rsplit('/').next().unwrap_or(&p.exe);
        p.exe.contains(&self.marker)
            || (base == "cmux-files-host" && p.command.contains(&self.marker))
            || (base.starts_with("cmux")
                && self
                    .owner
                    .as_ref()
                    .is_some_and(|owner| p.command.contains(owner)))
    }

    fn is_bundle_app(&self, exe: &str) -> bool {
        const CONTENTS: &str = ".app/Contents/";
        let Some(first) = exe.find(CONTENTS) else {
            return false;
        };
        exe[..first + ".app/".len()].ends_with(&self.marker)
            && exe[first + CONTENTS.len()..].starts_with("MacOS/")
    }
}

/// Select every PID to terminate for `matcher`, sparing `own_pid`, other reapers,
/// and bailing out entirely if another instance of the app is still running.
pub fn select_targets(
    matcher: &BundleMatcher,
    own_pid: i32,
    processes: &[ProcessEntry],
) -> Vec<ProcessEntry> {
    if processes
        .iter()
        .any(|p| p.pid != own_pid && matcher.is_bundle_app(&p.exe))
    {
        return Vec::new();
    }

    let spared =
        |p: &ProcessEntry| p.pid == own_pid || p.pid <= 1 || p.command.contains(" __dev-reaper");
    let mut chosen: BTreeSet<i32> = processes
        .iter()
        .filter(|p| !spared(p) && matcher.owns_process(p))
        .map(|p| p.pid)
        .collect();

    let mut children: BTreeMap<i32, Vec<i32>> = BTreeMap::new();
    for proc_row in processes {
        children
            .entry(proc_row.ppid)
            .or_default()
            .push(proc_row.pid);
    }
    let by_pid: BTreeMap<i32, &ProcessEntry> = processes.iter().map(|p| (p.pid, p)).collect();
    let mut queue: Vec<i32> = chosen.iter().copied().collect();
    while let Some(pid) = queue.pop() {
        for &child in children.get(&pid).map(Vec::as_slice).unwrap_or_default() {
            if by_pid.get(&child).is_some_and(|p| !spared(p)) && chosen.insert(child) {
                queue.push(child);
            }
        }
    }

    processes
        .iter()
        .filter(|p| chosen.contains(&p.pid))
        .cloned()
        .collect()
}

/// Join `ps -axww -o pid=,ppid=,command=` and `ps -axww -o pid=,comm=` outputs.
pub fn parse_ps_tables(commands: &str, executables: &str) -> Vec<ProcessEntry> {
    let split = |line: &str| -> Option<(i32, String)> {
        let trimmed = line.trim_start();
        let (pid_str, rest) = trimmed
            .split_once(char::is_whitespace)
            .unwrap_or((trimmed, ""));
        Some((pid_str.parse().ok()?, rest.trim_start().to_string()))
    };
    let exes: BTreeMap<i32, String> = executables.lines().filter_map(split).collect();
    commands
        .lines()
        .filter_map(|line| {
            let (pid, rest) = split(line)?;
            let (ppid_str, command) = rest.split_once(char::is_whitespace).unwrap_or((&rest, ""));
            let ppid = ppid_str.parse().ok()?;
            let exe = exes.get(&pid)?.clone();
            Some(ProcessEntry {
                pid,
                ppid,
                command: command.trim_start().to_string(),
                exe,
            })
        })
        .collect()
}

/// Reap all bundle-owned helper processes after the app exits.
pub fn reap_bundle(bundle: &str, bundle_id: Option<&str>, grace: Duration) -> usize {
    #[cfg(unix)]
    {
        if bundle.is_empty() || !bundle.starts_with('/') || !bundle.ends_with(".app") {
            return 0;
        }
        let own = std::process::id() as i32;
        let matcher = BundleMatcher::new(bundle, bundle_id);
        let mut total_signaled = 0usize;
        for _ in 0..3 {
            let procs = snapshot_os_processes();
            let targets = select_targets(&matcher, own, &procs);
            if targets.is_empty() {
                break;
            }
            for proc_row in &targets {
                unsafe {
                    libc::kill(proc_row.pid as libc::pid_t, libc::SIGTERM);
                }
            }
            let step = Duration::from_millis(100);
            let mut waited = Duration::ZERO;
            while waited < grace && targets.iter().any(|p| pid_is_alive(p.pid)) {
                std::thread::sleep(step);
                waited += step;
            }
            let now: BTreeMap<i32, String> = snapshot_os_processes()
                .into_iter()
                .map(|p| (p.pid, p.command))
                .collect();
            for proc_row in &targets {
                if now.get(&proc_row.pid) == Some(&proc_row.command) {
                    unsafe {
                        libc::kill(proc_row.pid as libc::pid_t, libc::SIGKILL);
                    }
                }
            }
            total_signaled += targets.len();
        }
        total_signaled
    }
    #[cfg(not(unix))]
    {
        let _ = (bundle, bundle_id, grace);
        0
    }
}

#[cfg(unix)]
fn snapshot_os_processes() -> Vec<ProcessEntry> {
    let cmds = std::process::Command::new("/bin/ps")
        .args(["-axww", "-o", "pid=,ppid=,command="])
        .output();
    let exes = std::process::Command::new("/bin/ps")
        .args(["-axww", "-o", "pid=,comm="])
        .output();
    match (cmds, exes) {
        (Ok(c), Ok(e)) => parse_ps_tables(
            &String::from_utf8_lossy(&c.stdout),
            &String::from_utf8_lossy(&e.stdout),
        ),
        _ => Vec::new(),
    }
}

#[cfg(unix)]
fn pid_is_alive(pid: i32) -> bool {
    let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
    if rc == 0 {
        return true;
    }
    std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}
