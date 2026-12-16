//! Part of `placement.rs`: whether a candidate can be reached now, as an input to its fit.
//!
//! A pick is only as good as the transport to it. On 2026-11-25, `machine pick` chose a host
//! whose last health reading was still in the cache, but the copy a launcher sent to it got
//! "Connection closed" and the launch went elsewhere by hand. Two facts now pass such a host
//! over (`weigh` refuses it, not for load, so it never takes work as the overloaded fallback):
//!
//! - its reading is older than [`STALE_MS`], or its newest health read failed after the reading
//!   it has (`healthFailedAt`, kept by `hub/hub_health.rs`); and
//! - a transfer to it failed within [`COOLDOWN_MS`]: `acpmux machine unreachable HOST` records
//!   one (a launcher whose scp or ssh to its pick fails calls it), in [`FILE`] under acpmux's
//!   home, at most [`MAX_HOSTS`] hosts, read at each placement. The cooldown matches fleet-relay's
//!   dead-route memory: one failure keeps the host off for ten minutes, then it is tried again.
//! - a session start placed there was refused by the host within [`COOLDOWN_MS`]
//!   ([`refused_start`]): on 2026-11-28 a lane host refused every start ("~/chats is not a
//!   directory"), and `machine pick`, which still saw room for 6, sent every start there. Both
//!   start paths (`remote_guard/hint.rs` `new_on`, `mesh_control_send.rs` `start_through_hub`)
//!   record the refusal in the same file, and a later start there that works (a `--machine HOST`
//!   start still goes there) forgets it.

use anyhow::Context;
use serde_json::{Map, Value, json};
use std::path::{Path, PathBuf};

/// A reading older than this is not believed: a direct link asks every minute and the hub
/// refresh asks every minute while placing, so five missed asks mean the transport is gone.
pub const STALE_MS: u64 = 5 * 60_000;

/// How long one failed transfer keeps a host out of the pick.
pub const COOLDOWN_MS: u64 = 10 * 60_000;

/// The failure file's name in acpmux's home.
pub const FILE: &str = "unreachable-hosts.json";

/// The most hosts the file keeps; the oldest go first.
pub const MAX_HOSTS: usize = 256;

/// Why a peer row's own fields say it cannot be reached at `now`, or `None`.
pub fn row_unreachable(row: &Value, now: u64) -> Option<String> {
    let at = row.get("healthAt").and_then(Value::as_u64);
    let failed = row.get("healthFailedAt").and_then(Value::as_u64);
    if let Some(failed) = failed
        && at.is_none_or(|at| failed > at)
    {
        let ago = now.saturating_sub(failed) / 1000;
        return Some(format!(
            "unreachable: its last health read failed {ago}s ago (`acpmux machine pick` refreshes hub readings as they come due)"
        ));
    }
    let at = at?;
    let age = now.saturating_sub(at);
    (age > STALE_MS).then(|| {
        format!(
            "unreachable: its last health reading is {} min old, past the {} min a live link keeps (`acpmux machine pick` refreshes hub readings as they come due)",
            age / 60_000,
            STALE_MS / 60_000
        )
    })
}

/// The `kind` of an entry a refused session start recorded ([`Failures::record_refused`]).
const REFUSED_KIND: &str = "refused";

/// Why a placed host's refusal of a session start says the host cannot take work now, or
/// `None` when the refusal is about the start itself. Counted: the host's own faults (its chat
/// folder, `server/remote_guard/chat_folder.rs`; no harness; an agent that would not start; a
/// start it never answered) and any refusal with no reason a caller caused. Not counted: the
/// caller's folder, policy, trust and full-access refusals (`remote.*`, `policy*`, `trust*`),
/// a refused or oversized request, and a link that is down, which the peer row already says.
/// A wrong guess costs one host for at most [`COOLDOWN_MS`], and only for the pick.
pub fn refused_start(error: &crate::rpc::RpcError) -> Option<String> {
    refused_start_known(error, |_| true)
}

/// The harness name an `unknown harness "NAME"` refusal names (`Config::resolve_harness`).
pub fn unknown_harness(message: &str) -> Option<String> {
    let rest = message.trim_start().strip_prefix("unknown harness ")?;
    // The name is written `{:?}`, a quoted string with escapes JSON reads the same way.
    serde_json::Deserializer::from_str(rest).into_iter::<String>().next()?.ok()
}

/// [`refused_start`], where `known_here` says whether this machine knows a harness name. A host
/// that says it does not know a harness this machine does not know either was asked for a name
/// no one has: that is the caller's mistake, not the host's fault, and the host stays in the
/// pick. A harness only the host lacks still counts. 2026-12-16: one start that asked for
/// `gpt-6.2-sol` as a harness took the only lane host under its cap out of the pick for ten
/// minutes, and every placement went to a host far past its cap as the overloaded fallback.
pub fn refused_start_known(
    error: &crate::rpc::RpcError,
    known_here: impl Fn(&str) -> bool,
) -> Option<String> {
    if unknown_harness(&error.message).is_some_and(|name| !known_here(&name)) {
        return None;
    }
    let reason = error.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str);
    let data_says = |field: &str| error.data.as_ref().is_some_and(|d| d.get(field).is_some());
    let callers = |r: &str| {
        (r.starts_with("remote.") && r != crate::server::remote_guard::CHAT_FOLDER_REASON)
            || r.starts_with("policy")
            || r.starts_with("trust")
            || (r.starts_with("peer") && r != "peer_start_timeout")
            || matches!(
                r,
                crate::rpc::NO_PEER
                    | "session_new.not_allowed"
                    | "session_new.method_not_found"
                    | "message.too_large"
                    | "deadline_exceeded"
            )
    };
    // The mesh hub failing before it passed a start on is the team's hub, not the host's
    // refusal (`mesh_control_send::start_error`, `teamWide`), and a start still pending there may
    // have begun: neither is the host's word. Before, every hub-only host a start was tried on in
    // a hub outage left the pick for ten minutes while `machine ls` listed it connected
    // (2026-11-29: cmux23, fs-agent-lane-25 and -58 recorded "refused" for a 503).
    let team_wide = error.data.as_ref().and_then(|d| d.get("teamWide")) == Some(&Value::Bool(true));
    if reason.is_some_and(callers)
        || team_wide
        || reason == Some("mesh.start_pending")
        || data_says("fullAccessRefusedBy")
    {
        return None;
    }
    let message: String = error.message.chars().take(160).collect();
    Some(match reason {
        Some(reason) => format!("{reason}: {message}"),
        None => message,
    })
}

/// The failed transfers this machine recorded, by host (canonical name).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Failures(Map<String, Value>);

impl Failures {
    /// The file's path.
    pub fn path() -> PathBuf {
        crate::config::home().join(FILE)
    }

    /// The file as it is; missing or unreadable is none.
    pub fn load() -> Self {
        std::fs::read(Self::path()).ok().map(|b| Self::parse(&b)).unwrap_or_default()
    }

    pub fn parse(bytes: &[u8]) -> Self {
        match serde_json::from_slice(bytes) {
            Ok(Value::Object(m)) => Self(m),
            _ => Self::default(),
        }
    }

    /// Why `host` is passed over at `now`: a transfer to it failed within [`COOLDOWN_MS`].
    pub fn failure(&self, host: &str, now: u64) -> Option<String> {
        let e = self.0.get(&super::canonical(host))?;
        let at = e.get("at").and_then(Value::as_u64)?;
        let age = now.saturating_sub(at);
        if age >= COOLDOWN_MS {
            return None;
        }
        let why = e.get("why").and_then(Value::as_str).unwrap_or("a transfer failed");
        if e.get("kind").and_then(Value::as_str) == Some(REFUSED_KIND) {
            return Some(format!(
                "start refused: {why} {}s ago; tried again in {} min, or at once after a start there works (`acpmux new --machine {host}`; `acpmux machine unreachable {host} --clear` forgets it)",
                age / 1000,
                (COOLDOWN_MS - age).div_ceil(60_000)
            ));
        }
        Some(format!(
            "unreachable: {why} {}s ago; tried again in {} min (`acpmux machine unreachable {host} --clear` now)",
            age / 1000,
            (COOLDOWN_MS - age).div_ceil(60_000)
        ))
    }

    /// `host` failed at `now` for `why`; entries past the cooldown and past [`MAX_HOSTS`] dropped.
    pub fn record(&mut self, host: &str, why: &str, now: u64) {
        self.prune(now);
        self.0.insert(super::canonical(host), json!({"at": now, "why": why}));
        while self.0.len() > MAX_HOSTS {
            let oldest = self
                .0
                .iter()
                .min_by_key(|(_, e)| e.get("at").and_then(Value::as_u64).unwrap_or(0))
                .map(|(k, _)| k.clone());
            match oldest {
                Some(k) => self.0.remove(&k),
                None => break,
            };
        }
    }

    /// `host` refused a session start at `now` for `why` ([`refused_start`]): passed over as a
    /// failed transfer is, and said as a refusal.
    pub fn record_refused(&mut self, host: &str, why: &str, now: u64) {
        self.record(host, why, now);
        if let Some(Value::Object(e)) = self.0.get_mut(&super::canonical(host)) {
            e.insert("kind".into(), json!(REFUSED_KIND));
        }
    }

    /// Whether anything is recorded for `host`, expired or not.
    pub fn has(&self, host: &str) -> bool {
        self.0.contains_key(&super::canonical(host))
    }

    /// `host` reached again: its failure is forgotten. Whether it had one.
    pub fn clear(&mut self, host: &str) -> bool {
        self.0.remove(&super::canonical(host)).is_some()
    }

    fn prune(&mut self, now: u64) {
        self.0.retain(|_, e| {
            e.get("at")
                .and_then(Value::as_u64)
                .is_some_and(|at| now.saturating_sub(at) < COOLDOWN_MS)
        });
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        serde_json::to_vec_pretty(&Value::Object(self.0.clone())).unwrap_or_default()
    }

    /// Serialize launcher updates across processes. The lock stays on a separate file because
    /// the atomic write replaces the data file, and with it the inode a writer would lock.
    pub fn update<T>(dir: &Path, edit: impl FnOnce(&mut Self) -> T) -> anyhow::Result<T> {
        crate::config::private_state_dir(dir)?;
        let path = dir.join(FILE);
        let lock = crate::config::private_state_rw(&path.with_extension("lock"))?;
        let _held = cmux_file_lock::FileLock::take(lock, cmux_file_lock::Kind::Exclusive)
            .with_context(|| format!("lock {}", path.display()))?;
        let mut failures = match std::fs::read(&path) {
            Ok(bytes) => Self::parse(&bytes),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Self::default(),
            Err(e) => return Err(e).with_context(|| format!("read {}", path.display())),
        };
        let result = edit(&mut failures);
        crate::config::write_atomic(&path, &failures.to_bytes())?;
        Ok(result)
    }
}

/// What a session start this machine sent to `host` came to (`hint::new_on`,
/// `start_through_hub`): a refusal [`refused_start`] counts keeps the host out of the pick, and
/// a start that worked forgets what was recorded for it. Written off the caller's task; a start
/// with nothing to change writes nothing.
pub fn note_start_outcome(host: &str, error: Option<&crate::rpc::RpcError>) {
    let why = error.and_then(refused_start);
    // Whether this machine knows the harness a refusal names is read from its config off the
    // caller's task, below.
    let named = error.and_then(|e| unknown_harness(&e.message));
    if why.is_none() && (error.is_some() || !Failures::load().has(host)) {
        return;
    }
    let host = host.to_owned();
    let dir = crate::config::home();
    let now = crate::store::now_ms();
    tokio::task::spawn_blocking(move || {
        let known_here = |name: &str| {
            crate::config::Config::load().is_ok_and(|cfg| cfg.resolve_harness(name).is_ok())
        };
        if why.is_some() && named.is_some_and(|name| !known_here(&name)) {
            return;
        }
        let noted = Failures::update(&dir, |f| match &why {
            Some(why) => f.record_refused(&host, why, now),
            None => {
                f.clear(&host);
            }
        });
        if let Err(error) = noted {
            tracing::warn!(%host, "could not note a start's outcome for machine pick: {error:#}");
        }
    });
}

/// The field `machine ls` sets on a row it lists as connected while `machine pick` passes it over
/// ([`mark_unplaceable`]), with why.
pub const PASSED_OVER: &str = "pickPassesOver";

/// The detector for a machine listed as connected that placement will not take: each
/// `connected` row of `_acpmux/peers` (`peers`) whose reading ([`row_unreachable`]) or recorded
/// failure ([`Failures::failure`]) keeps it out of `machine pick`, with why, by name. On
/// 2026-11-29 `machine ls` (and the `machines` tool) listed cmux23 `connected: true` while its
/// start had been recorded as refused, so a caller had no way to tell from the listing that the
/// pick would skip it.
pub fn listed_unplaceable(list: &Value, now: u64, failures: &Failures) -> Vec<(String, String)> {
    list.get("peers")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|row| row.get("connected").and_then(Value::as_bool) == Some(true))
        .filter_map(|row| {
            let name = row.get("name")?.as_str()?;
            let why = row_unreachable(row, now).or_else(|| failures.failure(name, now))?;
            Some((name.to_owned(), why))
        })
        .collect()
}

/// [`listed_unplaceable`] written onto the listing: each such row gets [`PASSED_OVER`] (why), and
/// the listing an `unplaceable` count, so the listing and the pick never disagree silently. A row
/// is never dropped. Returns how many it marked.
pub fn mark_unplaceable(list: &mut Value, now: u64, failures: &Failures) -> usize {
    let marked = listed_unplaceable(list, now, failures);
    for row in list.get_mut("peers").and_then(Value::as_array_mut).into_iter().flatten() {
        let name = row.get("name").and_then(Value::as_str).unwrap_or_default();
        if let Some((_, why)) = marked.iter().find(|(n, _)| n == name)
            && let Some(o) = row.as_object_mut()
        {
            o.insert(PASSED_OVER.into(), json!(why));
        }
    }
    if let Some(o) = list.as_object_mut() {
        o.insert("unplaceable".into(), json!(marked.len()));
    }
    marked.len()
}

/// `_acpmux/peers` as `machine ls` lists it: [`mark_unplaceable`] against the failures on disk now.
pub fn marked_now(mut list: Value) -> Value {
    mark_unplaceable(&mut list, crate::store::now_ms(), &Failures::load());
    list
}

/// The line `machine ls` prints under a row the pick passes over ([`PASSED_OVER`]), if it is one.
pub fn passed_over_line(row: &Value) -> Option<String> {
    let why = row.get(PASSED_OVER).and_then(Value::as_str)?;
    Some(format!("{:<16} machine pick passes it over: {why}", ""))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "reach_tests.rs"]
mod tests;
