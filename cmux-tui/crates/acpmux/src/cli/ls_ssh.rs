//! `acpmux ls` reads a down `ssh://` peer's sessions over ssh: while the peer link to a machine
//! is reconnecting or offline, its rows here are the last ones the link brought, and a hung far
//! daemon or a link stuck redialing leaves them stale for as long as it lasts (huge-blue,
//! 2026-11-20). ssh itself often still works, so each such peer is asked
//! `acpmux --json ls --machine local` over a plain ssh login, all of them at once, each bounded
//! by the caller's deadline (`ls_far.rs`), [`LS_DEADLINE`] at most; the rows it answers replace
//! that machine's rows here, marked `via: "ssh"`. A peer that does not answer in time costs one stderr line and keeps the rows
//! the link left.
//!
//! The ssh destination is the peer record's own, checked (`peer::ssh_target`), and the script is
//! acpmux's fixed text. The far `acpmux` may be off a non-login PATH: `$HOME/.local/bin/acpmux`
//! is tried first, then `acpmux`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};
use tokio::time::Instant;

/// How long a down peer's ssh listing may take before `ls` goes on without it.
pub(crate) const LS_DEADLINE: Duration = Duration::from_secs(8);

/// The `via` of a row read over ssh.
pub(crate) const VIA: &str = "ssh";

type Listing = Result<Vec<Value>, String>;

/// A resident caller can join the read directly. Independent CLIs share the private cache file.
static READS: OnceLock<crate::single_flight::SingleFlight<PathBuf, Listing>> = OnceLock::new();

/// The far side's listing: this machine's sessions only, as JSON.
const SCRIPT: &str = "for a in \"$HOME/.local/bin/acpmux\" acpmux; do if command -v \"$a\" >/dev/null 2>&1; then exec \"$a\" --json ls --machine local; fi; done; echo 'acpmux: not found on this machine' >&2; exit 127";

/// The peers of a `_acpmux/status` answer's `peers` that ls reads over ssh: `ssh://` ones whose
/// link is down, so neither connected nor degraded. (name, ssh destination) each.
///
/// An `idle` peer is not down: it was reachable when last linked and is not dialed on purpose
/// until something uses it (`peer_demand.rs`: "Listing never dials"), and its rows are the peer
/// cache's last-known ones. Reading it over ssh cost one login per saved peer on every `ls`,
/// the whole saved list on a Mac whose peers had all closed idle.
pub(crate) fn down_ssh_peers(peers: &[Value]) -> Vec<(String, String)> {
    peers
        .iter()
        .filter_map(|p| {
            let name = p.get("name").and_then(Value::as_str).filter(|n| !n.is_empty())?;
            // A joined machine is carried by the hub. Its peer record may still expose the
            // address used before it joined, but a Mac client cannot necessarily dial that
            // private address. Keep the hub/carrier route instead of falling through to SSH.
            if p.get("via").and_then(Value::as_str) == Some("hub") {
                return None;
            }
            let url = p.get("url").and_then(Value::as_str)?;
            let state = p.get("state").and_then(Value::as_str).unwrap_or_else(|| {
                if p.get("connected") == Some(&json!(true)) { "connected" } else { "offline" }
            });
            if matches!(state, "connected" | "degraded" | "idle") {
                return None;
            }
            let destination = crate::peer::ssh_target(url).ok()?.destination;
            Some((name.to_owned(), destination))
        })
        .collect()
}

/// Every down ssh peer's rows read over ssh, in parallel: (the peers that answered, their rows).
/// A peer that failed is said on stderr unless `quiet`.
pub(crate) async fn rows(
    socket: &Path,
    peers: &[Value],
    quiet: bool,
    deadline: Instant,
) -> (Vec<String>, Vec<Value>) {
    let deadline = deadline.min(Instant::now() + LS_DEADLINE);
    let reads = destinations(peers).into_iter().map(|(destination, names)| async move {
        let path = cache_path(socket, &destination);
        let read = READS
            .get_or_init(Default::default)
            .run(path.clone(), || async move {
                tokio::task::spawn_blocking(move || {
                    cached_read(&path, deadline, || read(&destination, deadline))
                })
                .await
                .map_err(|e| e.to_string())?
            })
            .await;
        (names, read)
    });
    let mut answered = Vec::new();
    let mut all = Vec::new();
    for (names, read) in futures_util::future::join_all(reads).await {
        match read {
            Ok(rows) => {
                for name in names {
                    all.extend(rows.iter().cloned().map(|row| tag(&name, row)));
                    answered.push(name);
                }
            }
            Err(why) if !quiet => {
                for name in names {
                    eprintln!(
                        "acpmux: {name}'s link is down and its sessions over ssh were not read: {why}"
                    );
                }
            }
            Err(_) => {}
        }
    }
    (answered, all)
}

/// The WebSocket port changes the peer route, but SSH uses only its login destination.
fn destinations(peers: &[Value]) -> BTreeMap<String, BTreeSet<String>> {
    let mut destinations = BTreeMap::<_, BTreeSet<_>>::new();
    for (name, destination) in down_ssh_peers(peers) {
        destinations.entry(destination).or_default().insert(name);
    }
    destinations
}

fn cache_path(socket: &Path, destination: &str) -> PathBuf {
    use sha2::{Digest, Sha256};
    let mut key = Sha256::new();
    for field in [Some(socket.as_os_str().to_owned()), Some(destination.into())]
        .into_iter()
        .chain(["HOME", "USERPROFILE", "SSH_AUTH_SOCK", "PATH"].map(std::env::var_os))
    {
        if let Some(field) = field {
            key.update([1]);
            key.update(field.as_encoded_bytes());
        }
        key.update([0]);
    }
    crate::config::home().join(CACHE_DIR).join(format!("{:x}", key.finalize()))
}

/// Subdirectory under `ACPMUX_HOME` holding per-destination SSH `ls` snapshots.
pub(crate) const CACHE_DIR: &str = "ssh-ls-cache";
/// Cache files older than this are stale (`5x` [`FAILED_FOR_MAX_MS`], `75x` [`LS_DEADLINE`])
/// and safe to prune once unlocked.
pub(crate) const CACHE_PRUNE_AFTER: Duration = Duration::from_secs(10 * 60);
/// Hard cap on retained unlocked cache files so rapid `PATH`/`SSH_AUTH_SOCK` churn stays bounded.
pub(crate) const MAX_CACHE_FILES: usize = 256;
/// Per-write prune cap when `cached_read` self-prunes (keeps CLI latency bounded).
const CLI_PRUNE_LIMIT: usize = 512;
/// Stamp file inside `ssh-ls-cache` throttling CLI-side prune scans to once per [`CACHE_PRUNE_AFTER`].
const PRUNE_STAMP: &str = ".prune-stamp";

/// Counts from one prune pass over `ssh-ls-cache`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct CachePrune {
    pub stale: usize,
    pub removed: usize,
}

fn is_cache_key_name(name: &std::ffi::OsStr) -> bool {
    name.to_str().is_some_and(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn try_prune_cache_file(
    path: &Path,
    now: SystemTime,
    min_age: Duration,
    apply: bool,
) -> (bool, bool) {
    let Ok(file) = crate::home_fs::OpenOptions::new().read(true).write(true).open(path) else {
        return (false, false);
    };
    if file.try_lock().is_err() {
        return (false, false);
    }
    if !min_age.is_zero() {
        let still_old = file
            .metadata()
            .ok()
            .and_then(|m| m.modified().ok())
            .and_then(|t| now.duration_since(t).ok())
            .is_some_and(|age| age >= min_age);
        if !still_old {
            return (false, false);
        }
    }
    if !apply {
        return (true, false);
    }
    let removed = crate::home_fs::remove_file(path).is_ok();
    (true, removed)
}

/// Prunes expired (older than `max_age`) and excess (beyond `max_files`, oldest first) unlocked
/// SHA-256 cache files in `dir`, stopping after `max_removals` stale files. Never follows
/// symlinks and never unlinks a file held by an active reader.
pub(crate) fn prune_cache_dir(
    dir: &Path,
    now: SystemTime,
    max_age: Duration,
    max_files: usize,
    max_removals: usize,
    apply: bool,
) -> CachePrune {
    let mut counts = CachePrune::default();
    if max_removals == 0 {
        return counts;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return counts;
    };
    let mut kept: Vec<(SystemTime, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        if !is_cache_key_name(&entry.file_name()) {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = crate::home_fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let modified = meta.modified().ok();
        let is_old =
            modified.and_then(|t| now.duration_since(t).ok()).is_some_and(|age| age >= max_age);
        if is_old {
            if counts.stale >= max_removals {
                continue;
            }
            let (stale, removed) = try_prune_cache_file(&path, now, max_age, apply);
            if stale {
                counts.stale += 1;
            }
            if removed {
                counts.removed += 1;
            }
        } else {
            kept.push((modified.unwrap_or(UNIX_EPOCH), path));
        }
    }
    if kept.len() > max_files && counts.stale < max_removals {
        kept.sort_unstable_by_key(|(t, _)| *t);
        let excess = kept.len().saturating_sub(max_files);
        for (_, path) in kept.into_iter().take(excess) {
            if counts.stale >= max_removals {
                break;
            }
            let (stale, removed) = try_prune_cache_file(&path, now, Duration::ZERO, apply);
            if stale {
                counts.stale += 1;
            }
            if removed {
                counts.removed += 1;
            }
        }
    }
    counts
}

/// Throttled self-prune on cache misses so CLI callers keep `ssh-ls-cache` bounded even when no
/// daemon runs.
fn maybe_prune_cache_dir(dir: &Path) {
    let now = SystemTime::now();
    let stamp = dir.join(PRUNE_STAMP);
    let recent = crate::home_fs::symlink_metadata(&stamp)
        .ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| now.duration_since(t).ok())
        .is_some_and(|age| age < CACHE_PRUNE_AFTER);
    if recent {
        return;
    }
    if let Ok(mut f) = crate::config::private_state_rw(&stamp) {
        let _ = std::io::Write::write_all(&mut f, b"");
        let _ = f.set_len(0);
    }
    let _ = prune_cache_dir(dir, now, CACHE_PRUNE_AFTER, MAX_CACHE_FILES, CLI_PRUNE_LIMIT, true);
}

/// How long a successful listing is reused.
const OK_FOR_MS: u64 = 10_000;
/// How long the first failed listing is reused; each failure in a row doubles it, up to
/// [`FAILED_FOR_MAX_MS`]. A flat second re-dialed every down peer on every `ls`: with the fleet
/// paused, ~50 down peers and callers listing twice a second, that was ~50 ssh logins a second,
/// each a wrapper shell, a Python admission client and an ssh (~2,000 new processes a minute on a
/// laptop). The link that went down keeps redialing on its own, so a peer that comes back is
/// listed through it again without waiting for this to expire.
const FAILED_FOR_MS: u64 = 1_000;
const FAILED_FOR_MAX_MS: u64 = 120_000;

/// How long a listing read at `failures` failures in a row (0: it answered) stays fresh.
pub(crate) fn fresh_for_ms(failures: u32) -> u64 {
    match failures {
        0 => OK_FOR_MS,
        n => FAILED_FOR_MS.saturating_mul(1 << (n - 1).min(16)).min(FAILED_FOR_MAX_MS),
    }
}

/// A cache file: when it was read, the listing, and how many reads in a row failed. A file
/// written before the count was kept reads as one failure when its listing failed.
fn parse_cache(bytes: &[u8]) -> Option<(u64, Listing, u32)> {
    serde_json::from_slice::<(u64, Listing, u32)>(bytes).ok().or_else(|| {
        let (at, listing) = serde_json::from_slice::<(u64, Listing)>(bytes).ok()?;
        let failures = u32::from(listing.is_err());
        Some((at, listing, failures))
    })
}

// Each cache file is also its destination's lock. A killed reader releases it. A partial
// write is a cache miss. This disposable snapshot needs no fsync and has no lock-file expiry.
fn cached_read(path: &Path, deadline: Instant, read: impl FnOnce() -> Listing) -> Listing {
    use std::io::{Read, Seek};

    let Some(dir) = path.parent() else { return read() };
    let mut file = match crate::config::private_state_dir(dir)
        .and_then(|()| crate::config::private_state_rw(path))
    {
        Ok(file) => file,
        Err(_) => return read(),
    };
    loop {
        match file.try_lock() {
            Ok(()) => break,
            Err(std::fs::TryLockError::WouldBlock) => {
                let left = deadline.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    return Err("another ssh listing is still running".into());
                }
                std::thread::sleep(left.min(Duration::from_millis(25)));
            }
            Err(std::fs::TryLockError::Error(_)) => return read(),
        }
    }
    let mut bytes = Vec::new();
    let cached = file.read_to_end(&mut bytes).ok().and_then(|_| parse_cache(&bytes));
    let failed_before = match &cached {
        Some((_, Err(_), failures)) => (*failures).max(1),
        _ => 0,
    };
    if let Some((at, mut listing, failures)) = cached
        && let Some(age) = crate::store::now_ms().checked_sub(at)
        && age <= fresh_for_ms(failures)
    {
        if let Ok(rows) = &mut listing {
            for row in rows {
                if let Some(fields) = row.as_object_mut() {
                    fields.insert("asOfMs".into(), json!(at));
                }
            }
        }
        return listing;
    }

    let listing = read();
    let failures = if listing.is_ok() { 0 } else { failed_before.saturating_add(1) };
    if file.rewind().is_ok() && file.set_len(0).is_ok() {
        let _ = serde_json::to_writer(
            std::io::BufWriter::new(&mut file),
            &(crate::store::now_ms(), &listing, failures),
        );
    }
    drop(file);
    maybe_prune_cache_dir(dir);
    listing
}

/// One peer's listing over ssh, by `deadline`.
fn read(destination: &str, deadline: Instant) -> Result<Vec<Value>, String> {
    let argv = crate::hosts::ssh_argv(destination, SCRIPT).map_err(|e| e.to_string())?;
    let mut cmd = cmux_process::Command::new("ssh");
    cmd.args(argv);
    let limit = deadline.saturating_duration_since(Instant::now());
    if limit.is_zero() {
        return Err("the ssh listing reached its deadline".into());
    }
    let done = crate::owned_child::owned(&mut cmd, None, limit, "the ssh listing")
        .map_err(|e| e.to_string())?;
    if !done.status.success() {
        let stderr = String::from_utf8_lossy(&done.stderr);
        let last = stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        return Err(format!(
            "exited {}: {}",
            done.status.code().unwrap_or(1),
            crate::output::short(last, 160)
        ));
    }
    parse(&done.stdout)
}

/// The rows of a far `acpmux --json ls` answer.
fn parse(stdout: &[u8]) -> Result<Vec<Value>, String> {
    let value: Value =
        serde_json::from_slice(stdout).map_err(|_| "the far acpmux printed no JSON".to_owned())?;
    let rows = value
        .get("sessions")
        .and_then(Value::as_array)
        .ok_or_else(|| "the far acpmux printed no sessions list".to_owned())?;
    Ok(rows
        .iter()
        .filter(|r| r.get("sessionId").and_then(Value::as_str).is_some())
        .take(crate::send_relay::LS_MAX_ROWS)
        .cloned()
        .collect())
}

/// A far row as this machine names it: the peer's row, `HOST/NAME`, read over ssh.
fn tag(host: &str, row: Value) -> Value {
    let mut row = crate::hub::Hub::remote_summary(host, row);
    if let Some(fields) = row.as_object_mut() {
        fields.insert("via".into(), json!(VIA));
    }
    row
}

/// `rows` with each of `hosts`' rows replaced by `far`: the stale rows the down link left go.
/// How many rows `far` added.
pub(crate) fn replace_rows(rows: &mut Vec<Value>, hosts: &[String], far: Vec<Value>) -> usize {
    rows.retain(|r| {
        r.get("peer").and_then(Value::as_str).is_none_or(|p| !hosts.iter().any(|h| h == p))
    });
    let n = far.len();
    rows.extend(far);
    n
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "ls_ssh_tests.rs"]
mod tests;
