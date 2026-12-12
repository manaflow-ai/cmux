//! Whether this host may start the mirror's heavy work now: a whole-repository first fill or
//! any repack, including a geometric one that can rewrite large packs.
//!
//! On an interactive Mac that work competes with the person at the keyboard. Leo's Mac,
//! 2026-12-10: the NIGHTLY's cache started the first fill of manaflow-ai/cmux (an `index-pack` of
//! 4.37M objects, about 17 GB) at load 38-62 on 15 cores while he typed; the fill was cut at its
//! bound and started again 54 times in one log, each one downloading and indexing the whole
//! repository again, and a finished one was followed by `repack -a -d --write-bitmap-index`
//! over all of it. The top cause of load and fseventsd churn there.
//!
//! So on macOS that work starts only on a quiet host: no keyboard or mouse input for
//! `USER_IDLE` and the CPU under `QUIET_CPU_PCT` busy (a percent, never a load average). Everything else
//! (a filled mirror's incremental fetch, a clone's own keep, a geometric roll-up of small packs)
//! runs as before. Linux hosts (Cloud machines, CI runners) serve nobody at a keyboard and are
//! not gated.

use std::time::Duration;

/// How long the person must not have touched keyboard or mouse.
pub const USER_IDLE: Duration = Duration::from_secs(10 * 60);
/// CPU busy % (user + system) below which the host counts as quiet.
pub const QUIET_CPU_PCT: f64 = 50.0;

/// What the host looks like now.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Host {
    /// A machine someone works at (macOS): heavy work waits for `quiet`.
    pub interactive: bool,
    /// Time since the last keyboard or mouse input, when known.
    pub user_idle: Option<Duration>,
    /// CPU busy %, when read.
    pub cpu_pct: Option<f64>,
    pub cpus: usize,
}

impl Host {
    /// A host with no one at it: the server's view, every heavy step allowed.
    pub const SERVER: Host = Host { interactive: false, user_idle: None, cpu_pct: None, cpus: 1 };

    /// A refresh does not need an idle keyboard. Avoid spawning ioreg for this check.
    pub(crate) fn refresh(gate: bool) -> Result<(), String> {
        if gate && cfg!(target_os = "macos") {
            if crate::mirror::busy() {
                return Err("CPU or disk busy".to_string());
            }
        }
        Ok(())
    }

    /// Reads this host.
    pub async fn now() -> Host {
        let interactive = cfg!(target_os = "macos");
        Host {
            interactive,
            user_idle: if interactive { user_idle().await } else { None },
            cpu_pct: if interactive { cpu_pct().await } else { None },
            cpus: std::thread::available_parallelism().map_or(1, std::num::NonZero::get),
        }
    }

    /// `Ok` when heavy work may start; else why not, for the log.
    pub fn quiet(&self) -> Result<(), String> {
        if !self.interactive {
            return Ok(());
        }
        if let Some(cpu) = self.cpu_pct
            && cpu >= QUIET_CPU_PCT
        {
            return Err(format!(
                "CPU {cpu:.0}% busy on {} cores (quiet below {QUIET_CPU_PCT:.0}%)",
                self.cpus
            ));
        }
        if let Some(idle) = self.user_idle
            && idle < USER_IDLE
        {
            return Err(format!(
                "in use (last input {} s ago, quiet after {} s)",
                idle.as_secs(),
                USER_IDLE.as_secs()
            ));
        }
        Ok(())
    }

    /// Whether a full repack writes a reachability bitmap. A bitmap speeds a server's answers to
    /// many clones; on an interactive Mac it is one more pass over every object for a cache that
    /// serves one person's few clones.
    pub fn bitmaps(&self) -> bool {
        !self.interactive
    }
}

/// macOS CPU busy %: `top -l 2 -n 0 -s 1` (its second sample covers the last second).
async fn cpu_pct() -> Option<f64> {
    let mut cmd = cmux_process::Command::new("/usr/bin/top");
    cmd.args(["-l", "2", "-n", "0", "-s", "1"]).stdin(cmux_process::Stdio::null());
    let ran = crate::mirror::run(cmd, None, Duration::from_secs(8)).await.ok()?;
    ran.success.then(|| crate::cpu::parse_top_cpu(&String::from_utf8_lossy(&ran.stdout))).flatten()
}

/// macOS's time since the last input event (`IOHIDSystem`'s `HIDIdleTime`, in ns).
async fn user_idle() -> Option<Duration> {
    let mut cmd = cmux_process::Command::new("/usr/sbin/ioreg");
    cmd.args(["-c", "IOHIDSystem", "-d", "4", "-r", "-k", "HIDIdleTime"])
        .stdin(cmux_process::Stdio::null());
    let ran = crate::mirror::run(cmd, None, Duration::from_secs(5)).await.ok()?;
    ran.success.then(|| parse_hid_idle(&String::from_utf8_lossy(&ran.stdout))).flatten()
}

/// The first `"HIDIdleTime" = N` in `ioreg`'s output, as a duration.
pub fn parse_hid_idle(out: &str) -> Option<Duration> {
    out.lines()
        .find(|l| l.contains("\"HIDIdleTime\""))
        .and_then(|l| l.rsplit('=').next())
        .and_then(|n| n.trim().parse::<u64>().ok())
        .map(Duration::from_nanos)
}

#[cfg(test)]
#[path = "quiet_tests.rs"]
mod tests;
