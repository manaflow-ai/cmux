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
    if why.is_none() && (error.is_some() || !Failures::load().has(host)) {
        return;
    }
    let host = host.to_owned();
    let dir = crate::config::home();
    let now = crate::store::now_ms();
    tokio::task::spawn_blocking(move || {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stale_reading_or_a_failed_read_after_it_is_unreachable() {
        let now = 10 * STALE_MS;
        assert_eq!(row_unreachable(&json!({"healthAt": now - 60_000}), now), None);
        let stale = row_unreachable(&json!({"healthAt": now - STALE_MS - 1}), now).unwrap();
        assert!(stale.contains("5 min old"), "{stale}");
        let failed = row_unreachable(
            &json!({"healthAt": now - 90_000, "healthFailedAt": now - 30_000}),
            now,
        )
        .unwrap();
        assert!(failed.contains("failed 30s ago"), "{failed}");
        // A read that failed before the reading it has is old news.
        assert_eq!(
            row_unreachable(&json!({"healthAt": now - 1_000, "healthFailedAt": now - 30_000}), now),
            None
        );
        // No reading and no failure: unknown, not unreachable (`weigh` says so).
        assert_eq!(row_unreachable(&json!({}), now), None);
        assert!(row_unreachable(&json!({"healthFailedAt": now - 1_000}), now).is_some());
    }

    #[test]
    fn a_failed_transfer_keeps_a_host_off_for_the_cooldown() {
        let mut f = Failures::default();
        f.record("Lane-A", "scp: Connection closed", 1_000);
        let why = f.failure("lane-a", 31_000).unwrap();
        assert!(why.contains("scp: Connection closed 30s ago"), "{why}");
        assert!(why.contains("tried again in 10 min"), "{why}");
        assert_eq!(f.failure("lane-a", 1_000 + COOLDOWN_MS), None);
        assert_eq!(f.failure("lane-b", 2_000), None);
        // Round trip through the file's bytes.
        assert_eq!(Failures::parse(&f.to_bytes()), f);
        assert!(f.clear("lane-a"));
        assert_eq!(f.failure("lane-a", 2_000), None);
        assert_eq!(Failures::parse(b"not json"), Failures::default());
    }

    /// A lane host, 2026-11-28: its chat folder refused every start while `machine pick`
    /// saw room for 6 and kept sending starts there.
    #[test]
    fn a_refused_start_keeps_the_host_out_of_the_pick_until_a_start_works_or_the_cooldown_ends() {
        use crate::rpc::RpcError;
        let refused = RpcError::invalid_params(
            "the Cloud chat folder could not be made: /home/cmux/chats is not a directory",
        )
        .with_data(json!({"reason": "session_new.invalid_params"}));
        let why = refused_start(&refused).unwrap();
        assert!(why.starts_with("session_new.invalid_params: the Cloud chat folder"), "{why}");
        let mut f = Failures::default();
        f.record_refused("Lane-Host", &why, 1_000);
        let said = f.failure("lane-host", 61_000).unwrap();
        assert!(said.starts_with("start refused: session_new.invalid_params"), "{said}");
        assert!(said.contains("60s ago; tried again in 9 min"), "{said}");
        assert_eq!(Failures::parse(&f.to_bytes()), f, "the kind survives the file");
        // The bounded mark ends by itself.
        assert_eq!(f.failure("lane-host", 1_000 + COOLDOWN_MS), None);
        // A start there that worked forgets it at once.
        assert!(f.has("lane-host") && f.clear("lane-host"));
        assert_eq!(f.failure("lane-host", 2_000), None);
    }

    #[test]
    fn only_the_hosts_own_refusals_count() {
        use crate::rpc::RpcError;
        let with =
            |reason: &str| RpcError::invalid_params("no").with_data(json!({"reason": reason}));
        for host_fault in [
            crate::server::remote_guard::CHAT_FOLDER_REASON,
            "session_new.internal",
            "session_new.not_found",
            "agent.exited",
            "peer_start_timeout",
        ] {
            assert!(refused_start(&with(host_fault)).is_some(), "{host_fault}");
        }
        assert!(refused_start(&RpcError::internal("boom")).is_some(), "no reason at all");
        for callers in [
            "remote.cwd_not_checkout",
            "remote.full_access_required",
            "policy.denied",
            "trust.pending",
            "peer.forward_refused",
            "peer_unreachable",
            crate::rpc::NO_PEER,
            "session_new.not_allowed",
            "message.too_large",
        ] {
            assert_eq!(refused_start(&with(callers)), None, "{callers}");
        }
        let full = RpcError::invalid_params("no").with_data(json!({"fullAccessRefusedBy": "h"}));
        assert_eq!(refused_start(&full), None);
    }

    /// The detector: a machine `machine ls` lists connected while the pick passes it over is
    /// marked with why, never dropped; one the pick takes is left as it is.
    #[test]
    fn a_listed_machine_the_pick_passes_over_says_why() {
        let now = 10 * COOLDOWN_MS;
        let mut f = Failures::default();
        f.record_refused("cmux23", "session_new.internal: boom", now - 60_000);
        let mut list = json!({"peers": [
            {"name": "cmux23", "connected": true, "via": "hub", "healthAt": now},
            {"name": "fs-agent-lane-25", "connected": true, "via": "hub", "healthAt": now},
            {"name": "old", "connected": true, "healthAt": now - STALE_MS - 1},
            {"name": "gone", "connected": false},
        ]});
        let found = listed_unplaceable(&list, now, &f);
        let names: Vec<&str> = found.iter().map(|(n, _)| n.as_str()).collect();
        assert_eq!(names, ["cmux23", "old"]);
        assert_eq!(mark_unplaceable(&mut list, now, &f), 2);
        let peers = list["peers"].as_array().unwrap();
        assert_eq!(peers.len(), 4, "the listing is never made shorter");
        assert!(peers[0][PASSED_OVER].as_str().unwrap().starts_with("start refused:"));
        assert!(peers[1].get(PASSED_OVER).is_none());
        assert!(peers[2][PASSED_OVER].as_str().unwrap().contains("5 min old"));
        assert_eq!(list["unplaceable"], 2);
    }

    /// A start the mesh hub failed before it passed it on (`teamWide`) or one still pending is
    /// not the host's refusal: the host stays in the pick (2026-11-29, cmux23 for a 503).
    #[test]
    fn a_hub_outage_is_not_the_hosts_refusal() {
        use crate::rpc::RpcError;
        let hub = RpcError::new(-32000, "not started on cmux23")
            .with_data(json!({"reason": "mesh.unavailable", "teamWide": true, "retryable": true}));
        assert_eq!(refused_start(&hub), None);
        let pending = RpcError::new(-32000, "pending")
            .with_data(json!({"reason": "mesh.start_pending", "retryable": true}));
        assert_eq!(refused_start(&pending), None);
        // The hub passed it on and the machine refused: that still counts.
        let refused = RpcError::new(-32000, "cmux23 did not start it")
            .with_data(json!({"reason": "mesh.start_refused", "peer": "cmux23"}));
        assert!(refused_start(&refused).is_some());
    }

    #[test]
    fn concurrent_launchers_keep_each_hosts_failure() {
        const HOSTS: usize = 16;
        let dir = tempfile::tempdir().unwrap();
        let dir = dir.path();
        let start = std::sync::Barrier::new(HOSTS);
        std::thread::scope(|threads| {
            for i in 0..HOSTS {
                let start = &start;
                threads.spawn(move || {
                    start.wait();
                    Failures::update(dir, |f| f.record(&format!("lane-{i}"), "copy failed", 1))
                        .unwrap();
                });
            }
        });
        let stored = Failures::parse(&std::fs::read(dir.join(FILE)).unwrap());
        for i in 0..HOSTS {
            assert!(stored.failure(&format!("lane-{i}"), 2).is_some());
        }
    }

    #[test]
    fn the_file_keeps_at_most_max_hosts_and_drops_expired_ones() {
        let mut f = Failures::default();
        for i in 0..(MAX_HOSTS as u64 + 5) {
            f.record(&format!("h{i}"), "x", 1_000 + i);
        }
        assert_eq!(f.0.len(), MAX_HOSTS);
        assert!(f.failure("h0", 2_000).is_none(), "the oldest went first");
        f.record("late", "x", 10 * COOLDOWN_MS);
        assert_eq!(f.0.len(), 1, "expired entries pruned");
    }
}
