//! Runs a fixed script on another machine's files and stops it when the disk fills. What such files
//! would write is measured before git writes it (`pack`, `patch`, the bundle's tree). This is for
//! what no measure knows.

use super::*;
use std::io::Read as _;
use std::process::{Child, Stdio};
use std::time::Duration;

/// The most that one step may take of the disk: far more than all measured parts together, since
/// other programs write at the same time.
const MOST: u64 = 10 << 30;
/// What stays free in any case.
const FREE: u64 = 1 << 30;
const EVERY: Duration = Duration::from_millis(100);
/// How long a stopped script may take to remove its own files.
const LAST: Duration = Duration::from_secs(5);

/// The script runs in a process group of its own, so that all that it started can be stopped: git
/// unpacks a bundle in a program of a program. The terminal's Ctrl-C does not reach that group.
/// So a part of the script ends the group when this process is gone, however it ended.
const GROUP: &str = r#"trap 'exit 143' INT TERM HUP
(trap - INT TERM HUP; while kill -0 "$PPID" 2>/dev/null; do sleep 1; done; kill -TERM 0) </dev/null >/dev/null 2>&1 &
"#;

/// [`run_here`] for a script of [`quiet::alone`], with a look at the disk that has `folder`.
pub(super) fn run(script: &str, input: &[u8], folder: &Path) -> Result<crate::hosts::RemoteOut> {
    let disk = folder.ancestors().find(|at| at.exists()).unwrap_or(Path::new("/"));
    let free = || crate::disk_usage::statvfs(disk).map(|disk| disk.free);
    run_with(script, input, &free)
}

fn run_with(
    script: &str,
    input: &[u8],
    free: &dyn Fn() -> Option<u64>,
) -> Result<crate::hosts::RemoteOut> {
    use std::io::Write as _;
    use std::os::unix::process::CommandExt as _;
    let first = free();
    let mut child = StdCommand::new("/bin/sh")
        .args(["-c", &format!("{GROUP}{script}")])
        .process_group(0)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .context("sh")?;
    let (stdin, mut stdout, mut stderr) =
        (child.stdin.take(), child.stdout.take(), child.stderr.take());
    std::thread::scope(|scope| {
        // A script that ends early reads not all of it; its answer says why.
        scope.spawn(move || stdin.map(|mut stdin| stdin.write_all(input)));
        let read = |pipe: Option<&mut dyn std::io::Read>| {
            let mut bytes = Vec::new();
            let done = pipe.map_or(Ok(0), |pipe| pipe.read_to_end(&mut bytes));
            done.map(|_| String::from_utf8_lossy(&bytes).into_owned())
        };
        let out = scope.spawn(move || read(stdout.as_mut().map(|p| p as &mut dyn std::io::Read)));
        let err = scope.spawn(move || read(stderr.as_mut().map(|p| p as &mut dyn std::io::Read)));
        let status = loop {
            // With no answer the script's number may be another program's: no signal is sent.
            if ended(&child).context("the end of the step could not be read")? {
                // What it left behind would hold the pipes, as the part of it that waits does.
                signal(&child, libc::SIGKILL);
                break child.wait()?;
            }
            if let (Some(first), Some(now)) = (first, free())
                && (now < FREE || first.saturating_sub(now) > MOST)
            {
                stop(&mut child);
                bail!(
                    "the disk was filling, so it was stopped: {} MiB were free, now {} MiB",
                    first >> 20,
                    now >> 20
                );
            }
            std::thread::sleep(EVERY);
        };
        let whole = |pipe: std::thread::ScopedJoinHandle<'_, std::io::Result<String>>| {
            pipe.join().map_err(|_| anyhow!("the script's answer was not read"))
        };
        let (stdout, mut stderr) = (whole(out)??, quiet::shown(&whole(err)??));
        if !status.success() && stderr.contains("attempting to allocate") {
            stderr.push_str("\none object of the other machine's git history or files ");
            stderr.push_str("needs more than 1 GiB of memory, so it was refused\n");
        }
        Ok(crate::hosts::RemoteOut { ok: status.success(), stdout, stderr })
    })
}

/// Ends the script `child` and all that it started.
fn stop(child: &mut Child) {
    signal(child, libc::SIGTERM);
    let asked = std::time::Instant::now();
    while asked.elapsed() < LAST {
        match ended(child) {
            Ok(true) => break,
            Ok(false) => std::thread::sleep(EVERY),
            Err(_) => return,
        }
    }
    signal(child, libc::SIGKILL);
    let _ = child.wait();
}

/// Whether the script itself has ended. It is not waited for yet, so its number, which is its
/// group's too, is not given to another program.
fn ended(child: &Child) -> std::io::Result<bool> {
    loop {
        // SAFETY: a zeroed `siginfo_t` is a value of this plain struct, and the call fills it.
        let (done, found) = unsafe {
            let mut found: libc::siginfo_t = std::mem::zeroed();
            let how = libc::WEXITED | libc::WNOHANG | libc::WNOWAIT;
            (libc::waitid(libc::P_PID, child.id(), &raw mut found, how), found)
        };
        if done == 0 {
            // SAFETY: the call filled it, or left the zero that means "still running".
            return Ok(unsafe { found.si_pid() } != 0);
        }
        let why = std::io::Error::last_os_error();
        if why.kind() != std::io::ErrorKind::Interrupted {
            return Err(why);
        }
    }
}

/// Sends `signal` to the group of the script `child`, which was not waited for.
fn signal(child: &Child, signal: libc::c_int) {
    if let Ok(group) = libc::pid_t::try_from(child.id()) {
        // SAFETY: the group is the script's own (`process_group`), and its number is still taken.
        unsafe { libc::kill(-group, signal) };
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_watch_tests.rs"]
mod tests;
