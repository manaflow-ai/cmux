//! `acpmux ls` reads a down `ssh://` peer's sessions over ssh: while the peer link to a machine
//! is reconnecting or offline, its rows here are the last ones the link brought, and a hung far
//! daemon or a link stuck redialing leaves them stale for as long as it lasts (2026-11-20). ssh
//! itself often still works, so each such peer is asked `acpmux --json ls --machine local` over a
//! plain ssh login, bounded by [`LS_DEADLINE`]; the rows it answers replace that machine's rows
//! here, marked `via: "ssh"`. A peer that does not answer costs one stderr line and keeps the rows
//! the link left, or its last ssh rows, marked `stale`.
//!
//! The daemon runs those logins and keeps their rows (`server/ssh_listings.rs`): `ls` makes one
//! socket request and forks no ssh, so a script polling `ls` against many peers costs the same as
//! one call. Only a daemon too old to have that method has the CLI read them itself ([`local`]).
//!
//! The ssh destination is the peer record's own, checked (`peer::ssh_target`), and the script is
//! acpmux's fixed text. The far `acpmux` may be off a non-login PATH: `$HOME/.local/bin/acpmux`
//! is tried first, then `acpmux`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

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
/// link is neither connected nor degraded. (name, ssh destination) each.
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
            if matches!(state, "connected" | "degraded") {
                return None;
            }
            let destination = crate::peer::ssh_target(url).ok()?.destination;
            Some((name.to_owned(), destination))
        })
        .collect()
}

/// Every down ssh peer's rows as the daemon kept them, waiting for its reads by `deadline` at
/// most: (the peers that answered, their rows). A peer without rows is said on stderr unless
/// `quiet`; one answered from rows kept before a failed read is said too.
pub(crate) async fn rows(
    client: &crate::client::Client,
    peers: impl std::future::Future<Output = Vec<Value>>,
    quiet: bool,
    deadline: Instant,
) -> (Vec<String>, Vec<Value>) {
    let deadline = deadline.min(Instant::now() + LS_DEADLINE);
    let wait = deadline.saturating_duration_since(Instant::now());
    let params = json!({"waitMs": u64::try_from(wait.as_millis()).unwrap_or(u64::MAX)});
    let reply = match client.request(crate::server::ssh_listings::METHOD, params).await {
        Ok(reply) => reply,
        Err(e) if crate::cli::host_vault::method_not_found(&e) => {
            return local(client.socket(), &peers.await, quiet, deadline).await;
        }
        Err(e) => {
            if !quiet {
                eprintln!("acpmux: the down peers' sessions over ssh were not read: {e}");
            }
            return (Vec::new(), Vec::new());
        }
    };
    let mut answered = Vec::new();
    let mut all = Vec::new();
    for peer in reply.get("peers").and_then(Value::as_array).into_iter().flatten() {
        let Some(name) = peer.get("name").and_then(Value::as_str) else { continue };
        let error = peer.get("error").and_then(Value::as_str);
        match peer.get("rows").and_then(Value::as_array) {
            Some(rows) => {
                all.extend(rows.iter().cloned());
                answered.push(name.to_owned());
                if let Some(why) = error.filter(|_| !quiet) {
                    let at = peer.get("asOfMs").and_then(Value::as_u64).unwrap_or(0);
                    let age = crate::store::now_ms().saturating_sub(at) / 1000;
                    eprintln!(
                        "acpmux: {name}'s link is down and its ssh listing failed: {why}; \
                         its sessions are as read {age}s ago"
                    );
                }
            }
            None if !quiet => eprintln!(
                "acpmux: {name}'s link is down and its sessions over ssh were not read: {}",
                error.unwrap_or("no answer")
            ),
            None => {}
        }
    }
    (answered, all)
}

/// [`rows`] read by this process, for a daemon without `_acpmux/ssh_listings`: in parallel,
/// shared with other CLIs through a cache file per destination.
async fn local(
    socket: &Path,
    peers: &[Value],
    quiet: bool,
    deadline: Instant,
) -> (Vec<String>, Vec<Value>) {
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
pub(crate) fn destinations(peers: &[Value]) -> BTreeMap<String, BTreeSet<String>> {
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
    crate::config::home().join("ssh-ls-cache").join(format!("{:x}", key.finalize()))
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
    if file.read_to_end(&mut bytes).is_ok()
        && let Ok((at, mut listing)) = serde_json::from_slice::<(u64, Listing)>(&bytes)
        && let Some(age) = crate::store::now_ms().checked_sub(at)
        && age <= if listing.is_ok() { 10_000 } else { 1_000 }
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
    if file.rewind().is_ok() && file.set_len(0).is_ok() {
        let _ = serde_json::to_writer(
            std::io::BufWriter::new(&mut file),
            &(crate::store::now_ms(), &listing),
        );
    }
    listing
}

/// One peer's listing over ssh, by `deadline`.
pub(crate) fn read(destination: &str, deadline: Instant) -> Result<Vec<Value>, String> {
    let argv = crate::cli::hosts::ssh_argv(destination, SCRIPT).map_err(|e| e.to_string())?;
    let mut cmd = cmux_process::Command::new("ssh");
    cmd.args(argv);
    let limit = deadline.saturating_duration_since(Instant::now());
    if limit.is_zero() {
        return Err("the ssh listing reached its deadline".into());
    }
    let done = crate::cli::owned_child::owned(&mut cmd, None, limit, "the ssh listing")
        .map_err(|e| e.to_string())?;
    if !done.status.success() {
        let stderr = String::from_utf8_lossy(&done.stderr);
        let last = stderr.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("").trim();
        return Err(format!(
            "exited {}: {}",
            done.status.code().unwrap_or(1),
            crate::cli::output::short(last, 160)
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
        .take(crate::cli::send_relay::LS_MAX_ROWS)
        .cloned()
        .collect())
}

/// A far row as this machine names it: the peer's row, `HOST/NAME`, read over ssh.
pub(crate) fn tag(host: &str, row: Value) -> Value {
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

#[cfg(test)]
#[path = "ls_ssh_tests.rs"]
mod tests;
