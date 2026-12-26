//! The systemd scope a chat's agent runs in on Linux (`acpmux`, `session_scope.rs`), read from the
//! kernel: every program the agent starts stays in it, whatever its parent, session or environment.
//!
//! Ending an agent ends its scope ([`end`]). What serves more than that chat (cmux's own
//! long-lived processes, which an agent's `cmux` call can be the first to start) leaves the scope
//! first ([`leave`], [`move_out`]). One that did not (systemd did not answer, or a cmux from before
//! this started it) is found by [`end`] and moved out with all it runs; while one is left in it, the
//! scope is not ended ([`Ended::Kept`]): a program that runs on is better than a person's terminals
//! that end. Elsewhere than Linux there is no such scope and each call says so.

#[cfg(any(target_os = "linux", test))]
#[path = "chat_scope_held.rs"]
mod held;

use std::io;

/// The slices chats' scopes are in: `acpmuxsessions.slice` and, nested, `acpmuxsessions-<id>.slice`.
#[cfg(any(target_os = "linux", test))]
const SLICE: &str = "acpmuxsessions";

/// The scope directory in `cgroup` (the text of `/proc/<pid>/cgroup`), below `/sys/fs/cgroup`,
/// when it is in a chats' slice; a cgroup made inside the scope is that scope's.
#[cfg(any(target_os = "linux", test))]
fn scope_in(cgroup: &str) -> Option<&str> {
    let path = cgroup.lines().find_map(|line| line.strip_prefix("0::"))?;
    let mut in_slice = false;
    let mut end = 0;
    for part in path.split_inclusive('/') {
        end += part.len();
        let name = part.trim_end_matches('/');
        if let Some(slice) = name.strip_suffix(".slice") {
            in_slice =
                slice == SLICE || slice.strip_prefix(SLICE).is_some_and(|s| s.starts_with('-'));
        } else if in_slice && name.ends_with(".scope") {
            return path.get(..end).map(|p| p.trim_end_matches('/'));
        }
    }
    None
}

/// The chat's scope `pid` runs in; None when it is in none or cannot be read.
#[cfg(target_os = "linux")]
pub fn of(pid: u32) -> Option<String> {
    let cgroup = std::fs::read_to_string(format!("/proc/{pid}/cgroup")).ok()?;
    scope_in(&cgroup).map(str::to_owned)
}

#[cfg(not(target_os = "linux"))]
pub fn of(_pid: u32) -> Option<String> {
    None
}

/// What [`end`] did.
#[derive(Debug, PartialEq, Eq)]
pub enum Ended {
    /// Nothing is left in the scope.
    All,
    /// The scope was left as it is, for this reason: it holds a process that serves more than its
    /// chat and did not move out.
    Kept(String),
}

/// Ends every process in `scope` ([`of`]) at once and returns once none is left, or an error after
/// a second. A scope that is gone had none. Refused for the scope this process runs in.
///
/// First, cmux's own long-lived processes in it move out, with what runs under them and the
/// terminals they opened: a program whose environment names a terminal and none of `marks`, the
/// variables every program of a chat's agent starts with.
#[cfg(target_os = "linux")]
pub fn end(scope: &str, marks: &[&str]) -> io::Result<Ended> {
    end_with(scope, marks, |pids, unit| move_all(pids, unit).map(|_| ()))
}

#[cfg(target_os = "linux")]
fn end_with(
    scope: &str,
    marks: &[&str],
    move_all: impl Fn(&[u32], &str) -> io::Result<()>,
) -> io::Result<Ended> {
    use std::time::{Duration, Instant};
    const GONE_WITHIN: Duration = Duration::from_secs(1);
    if scope_in(&format!("0::{scope}")) != Some(scope)
        || of(std::process::id()).as_deref() == Some(scope)
    {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "not another chat's scope"));
    }
    let dir = std::path::Path::new("/sys/fs/cgroup").join(scope.trim_start_matches('/'));
    if let Err(e) = held::move_out_of(&dir, marks, move_all) {
        return if dir.exists() { Ok(Ended::Kept(e.to_string())) } else { Ok(Ended::All) };
    }
    match std::fs::write(dir.join("cgroup.kill"), "1") {
        // Kernels before 5.14 have the scope and no `cgroup.kill`.
        Err(e) if e.kind() == io::ErrorKind::NotFound && dir.exists() => return Err(e),
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Ended::All),
        written => written?,
    }
    let began = Instant::now();
    loop {
        match std::fs::read_to_string(dir.join("cgroup.events")) {
            Ok(events) if events.lines().any(|line| line == "populated 0") => {
                return Ok(Ended::All);
            }
            Ok(_) if began.elapsed() >= GONE_WITHIN => {
                return Err(io::Error::new(io::ErrorKind::TimedOut, "programs in it did not end"));
            }
            Ok(_) => std::thread::sleep(Duration::from_millis(5)),
            // systemd removes an empty scope.
            Err(_) if !dir.exists() => return Ok(Ended::All),
            Err(e) => return Err(e),
        }
    }
}

#[cfg(not(target_os = "linux"))]
pub fn end(_scope: &str, _marks: &[&str]) -> io::Result<Ended> {
    Err(io::Error::new(io::ErrorKind::Unsupported, "no scopes on this system"))
}

/// Moves this process out of the chat's scope an agent's call started it in, to a scope of its own
/// named for `what`; false when it was in none. For a process that serves more than that chat, at
/// its start, before it starts another.
pub fn leave(what: &str) -> io::Result<bool> {
    move_out(std::process::id(), what)
}

/// [`leave`] for the process `pid` this one just started.
#[cfg(target_os = "linux")]
pub fn move_out(pid: u32, what: &str) -> io::Result<bool> {
    move_all(&[pid], &format!("{what}-{pid}.scope"))
}

/// Where this user's systemd manager listens. Never from the caller's environment: a chat has an
/// `XDG_RUNTIME_DIR` of its own, and a process an agent started has it from there.
#[cfg(target_os = "linux")]
fn user_manager() -> [(&'static str, String); 2] {
    // SAFETY: geteuid has no preconditions.
    let dir = format!("/run/user/{}", unsafe { libc::geteuid() });
    [("DBUS_SESSION_BUS_ADDRESS", format!("unix:path={dir}/bus")), ("XDG_RUNTIME_DIR", dir)]
}

/// Moves each of `pids` that is in a chat's scope to the new scope `unit`; false when none was.
#[cfg(target_os = "linux")]
fn move_all(pids: &[u32], unit: &str) -> io::Result<bool> {
    use std::time::{Duration, Instant};
    /// System directories only, never the caller's `PATH`.
    const BUSCTL: [&str; 2] = ["/usr/bin/busctl", "/bin/busctl"];
    const MOVED_WITHIN: Duration = Duration::from_secs(2);
    let pids: Vec<u32> = pids.iter().copied().filter(|pid| of(*pid).is_some()).collect();
    if pids.is_empty() {
        return Ok(false);
    }
    let busctl = BUSCTL
        .into_iter()
        .find(|path| std::path::Path::new(path).is_file())
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no busctl"))?;
    let began = Instant::now();
    let asked = crate::Command::new(busctl)
        .envs(user_manager())
        .args(["--user", "--quiet", "call", "org.freedesktop.systemd1"])
        .args(["/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager"])
        .args(["StartTransientUnit", "ssa(sv)a(sa(sv))", unit, "fail", "2"])
        .args(["PIDs", "au", &pids.len().to_string()])
        .args(pids.iter().map(u32::to_string))
        .args(["CollectMode", "s", "inactive-or-failed", "0"])
        .stdin(crate::Stdio::null())
        .stdout(crate::Stdio::null())
        .stderr(crate::Stdio::null())
        .status_within(MOVED_WITHIN)?;
    if !asked.success() {
        return Err(io::Error::other(format!("systemd did not make {unit}: {asked}")));
    }
    // The call queues the move.
    while pids.iter().any(|pid| of(*pid).is_some()) {
        if began.elapsed() >= MOVED_WITHIN {
            return Err(io::Error::new(io::ErrorKind::TimedOut, format!("{unit} did not start")));
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    Ok(true)
}

#[cfg(not(target_os = "linux"))]
pub fn move_out(_pid: u32, _what: &str) -> io::Result<bool> {
    Ok(false)
}

#[cfg(test)]
#[path = "chat_scope_tests.rs"]
mod tests;
