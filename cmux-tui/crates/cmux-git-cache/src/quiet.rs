//! Whether this host may start the mirror's heavy work now: a whole-repository first fill, or a
//! full repack of every pack.
//!
//! On an interactive Mac that work competes with the person at the keyboard. Leo's Mac,
//! 2026-12-10: the NIGHTLY's cache started the first fill of manaflow-ai/cmux (an `index-pack` of
//! 4.37M objects, about 17 GB) at load 38-62 on 15 cores while he typed; the fill was cut at its
//! bound and started again 54 times in one log, each one downloading and indexing the whole
//! repository again, and a finished one was followed by `repack -a -d --write-bitmap-index`
//! over all of it. The top cause of load and fseventsd churn there.
//!
//! So on macOS that work starts only on a quiet host: no keyboard or mouse input for
//! `USER_IDLE` and a 1-minute load average under `LOAD_PER_CORE` per core. Everything else
//! (a filled mirror's incremental fetch, a clone's own keep, a geometric roll-up of small packs)
//! runs as before. Linux hosts (Cloud machines, CI runners) serve nobody at a keyboard and are
//! not gated.
//!
//! Every repack is also bounded (`RepackBounds`). Leo's Mac, 2026-12-12: the NIGHTLY's
//! `repack -d --geometric=2` of one mirror ran 30 minutes while he worked, its `pack-objects`
//! at 1.2 GB on a Mac already 52 swapfiles deep. So on a person's Mac no repack starts while he
//! is active, a running one is stopped (with its whole group) as soon as he is back, and every
//! repack runs under memory bounds (`RepackBounds`) and a time bound.

use std::time::Duration;

/// How long the person must not have touched keyboard or mouse.
pub const USER_IDLE: Duration = Duration::from_secs(10 * 60);
/// The 1-minute load average per core below which the host counts as quiet.
pub const LOAD_PER_CORE: f64 = 0.5;
/// How often a running repack on a person's Mac checks whether he is back.
pub const PERSON_CHECK_EVERY: Duration = Duration::from_secs(20);

/// What one repack may use, as git config: `pack.threads`, `pack.windowMemory` (per thread; git's
/// default is unlimited), `core.packedGitLimit` and `core.packedGitWindowSize` (the pack bytes it
/// maps at once, which count in its RSS), `pack.deltaCacheSize`; and its wall time, past which its
/// whole process group is killed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RepackBounds {
    pub threads: usize,
    pub window_memory: &'static str,
    pub packed_git_limit: &'static str,
    pub packed_git_window: &'static str,
    pub delta_cache: &'static str,
    pub limit: Duration,
}

impl RepackBounds {
    /// `-c key=value` pairs for git, in a fixed order.
    pub fn config(&self) -> Vec<String> {
        [
            format!("pack.threads={}", self.threads),
            format!("pack.windowMemory={}", self.window_memory),
            format!("core.packedGitLimit={}", self.packed_git_limit),
            format!("core.packedGitWindowSize={}", self.packed_git_window),
            format!("pack.deltaCacheSize={}", self.delta_cache),
        ]
        .into_iter()
        .flat_map(|kv| ["-c".to_owned(), kv])
        .collect()
    }
}

/// What the host looks like now.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Host {
    /// A machine someone works at (macOS): heavy work waits for `quiet`.
    pub interactive: bool,
    /// Time since the last keyboard or mouse input, when known.
    pub user_idle: Option<Duration>,
    pub load1: Option<f64>,
    pub cpus: usize,
}

impl Host {
    /// A host with no one at it: the server's view, every heavy step allowed.
    pub const SERVER: Host = Host { interactive: false, user_idle: None, load1: None, cpus: 1 };

    /// Reads this host.
    pub async fn now() -> Host {
        let interactive = cfg!(target_os = "macos");
        Host {
            interactive,
            user_idle: if interactive { user_idle().await } else { None },
            load1: load1(),
            cpus: std::thread::available_parallelism().map_or(1, std::num::NonZero::get),
        }
    }

    /// `Ok` when heavy work may start; else why not, for the log.
    pub fn quiet(&self) -> Result<(), String> {
        if !self.interactive {
            return Ok(());
        }
        if let Some(load) = self.load1 {
            let limit = self.cpus as f64 * LOAD_PER_CORE;
            if load >= limit {
                return Err(format!(
                    "load {load:.1} on {} cores (quiet below {limit:.1})",
                    self.cpus
                ));
            }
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

    /// A repack's bounds here. The same harness on one mirror split into 9 packs, geometric
    /// roll-up under nice 19 (`scripts/measure/git-cache-repack-rss.sh`): unbounded 1198/1185 MiB
    /// peak RSS in 13.3/9.5 s; one thread and a 256 MiB window 1.04 GB but twice as slow; up to 4
    /// threads with a 64 MiB window, 128 MiB of mapped pack and a 32 MiB delta cache 619/625 MiB
    /// in 8.5/7.8 s. So every host gets the memory bounds and up to 4 threads; a person's Mac gets
    /// 10 minutes, a server 30.
    pub fn repack_bounds(&self) -> RepackBounds {
        RepackBounds {
            threads: self.cpus.clamp(1, 4),
            window_memory: "64m",
            packed_git_limit: "128m",
            packed_git_window: "16m",
            delta_cache: "32m",
            limit: Duration::from_secs(if self.interactive { 10 * 60 } else { 30 * 60 }),
        }
    }

    /// Whether a running repack watches for the person coming back: only on an interactive Mac
    /// whose input time was read (a test's or a server's host has none).
    pub fn watches_person(&self) -> bool {
        self.interactive && self.user_idle.is_some()
    }
}

/// `Some(why)` once `idle` (the time since the last input) is under `USER_IDLE`: the person is
/// back, and the heavy work in his way stops. An unreadable input time stops nothing.
pub fn person_back(idle: Option<Duration>) -> Option<String> {
    idle.filter(|idle| *idle < USER_IDLE)
        .map(|idle| format!("person back at the Mac (last input {} s ago)", idle.as_secs()))
}

/// The time since the last input, read on the calling (blocking) thread, bounded at 5 s.
pub fn user_idle_blocking() -> Option<Duration> {
    let mut cmd = cmux_process::Command::new("/usr/sbin/ioreg");
    cmd.args(["-c", "IOHIDSystem", "-d", "4", "-r", "-k", "HIDIdleTime"]);
    let out = cmd.output_within(Duration::from_secs(5)).ok()?;
    out.status.success().then(|| parse_hid_idle(&String::from_utf8_lossy(&out.stdout))).flatten()
}

fn load1() -> Option<f64> {
    let mut avg = [0f64; 3];
    // SAFETY: `avg` has room for the 3 samples asked for.
    let n = unsafe { libc::getloadavg(avg.as_mut_ptr(), 3) };
    (n >= 1).then_some(avg[0])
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
