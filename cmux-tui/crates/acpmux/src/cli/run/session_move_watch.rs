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
    let first = free();
    let mut child = StdCommand::new("/bin/sh")
        .args(["-c", script])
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
            if let Some(status) = child.try_wait()? {
                break status;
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
        Ok(crate::hosts::RemoteOut {
            ok: status.success(),
            stdout: whole(out)??,
            stderr: quiet::shown(&whole(err)??),
        })
    })
}

/// Ends the script `child`, which ends the git that it runs (`quiet::alone`).
fn stop(child: &mut Child) {
    if let Ok(script) = libc::pid_t::try_from(child.id()) {
        // SAFETY: it is a child of this process that was not waited for, so the number is its own.
        unsafe { libc::kill(script, libc::SIGTERM) };
    }
    let _ = child.wait();
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_watch_tests.rs"]
mod tests;
