//! A start pass through the fleet hold for a turn the person's own message started.
//!
//! The fleet hold refuses every new chat but its allowlist unless the person asks on the
//! connection that creates it (`session_hold.rs` `fleet_hold_refuses_new`). A Chief's turn is
//! created by its host process, not by the person's connection: the person's message goes to the
//! conversation, and the Chief host starts the turn that answers it. So, under a hold, the
//! person's own chat was refused (Leo-ask c5e5fc139e).
//!
//! The person's connection (one `person_asks` already lets through the hold, or the owner's phone)
//! asks `_acpmux/person_start_grant {clientMsgId}` before it sends the message; the daemon keeps
//! one pass for that message id, in memory, for [`TTL`]. The Chief host names the message ids its
//! turn answers in `session/new`'s `_meta.acpmux.personStartFor`. When, and only when, the fleet
//! hold would refuse that start, one live pass among them is spent and the start goes on.
//!
//! A pass is good for one start through the fleet hold and nothing else: it never makes the
//! connection the person (`person_asks`), and every other guard sees the start as before. A start
//! that names no pass, a spent pass, an expired one or one never granted is refused as before. A
//! connection an agent may be behind (`Conn::agent_side`) or a web one never spends one, and no
//! connection the hold would refuse mints one.

use super::*;
use std::collections::HashMap;
use std::time::{Duration, Instant};

/// `session/new`'s `_meta.acpmux` key: the message ids whose passes the start may spend.
pub const META_KEY: &str = "personStartFor";
/// How long a pass lives after its grant: a turn starts well within it.
pub const TTL: Duration = Duration::from_secs(15 * 60);
/// Most live passes kept; a grant past it, after the expired ones go, is refused.
const CAP: usize = 256;
/// Most message ids one start may name.
const MAX_REFS: usize = 64;

/// The live passes, by message id.
#[derive(Debug, Default)]
pub(crate) struct PersonStartPasses {
    live: HashMap<String, Instant>,
}

/// A message id a pass may be keyed by: 8 to 128 visible ASCII characters.
fn valid_ref(id: &str) -> bool {
    (8..=128).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_graphic())
}

impl PersonStartPasses {
    /// Keeps one pass for `id` until `now + TTL` (a second grant for the same id renews it).
    pub(crate) fn grant(&mut self, id: &str, now: Instant) -> Result<(), RpcError> {
        if !valid_ref(id) {
            return Err(RpcError::invalid_params(
                "person_start_grant: clientMsgId must be 8 to 128 visible ASCII characters",
            ));
        }
        self.live.retain(|_, expires| *expires > now);
        if self.live.len() >= CAP && !self.live.contains_key(id) {
            return Err(RpcError::invalid_params(format!(
                "person_start_grant: {CAP} passes are live already; one expires within {} minutes",
                TTL.as_secs() / 60
            )));
        }
        self.live.insert(id.to_owned(), now + TTL);
        Ok(())
    }

    /// Spends one live pass among `ids`: true when one was there (it is gone now).
    pub(crate) fn redeem<'a>(
        &mut self,
        ids: impl IntoIterator<Item = &'a str>,
        now: Instant,
    ) -> bool {
        self.live.retain(|_, expires| *expires > now);
        for id in ids.into_iter().take(MAX_REFS) {
            if self.live.remove(id).is_some() {
                return true;
            }
        }
        false
    }
}

/// The message ids `_meta.acpmux.personStartFor` names (none when absent or not a string list).
pub(crate) fn requested(meta: Option<&Value>) -> Vec<&str> {
    meta.and_then(|m| m.get(META_KEY))
        .and_then(Value::as_array)
        .map(|ids| ids.iter().filter_map(Value::as_str).take(MAX_REFS).collect())
        .unwrap_or_default()
}

impl Hub {
    /// `_acpmux/person_start_grant {clientMsgId}`: one pass for that message (module docs). The
    /// caller checks the connection is the person's.
    pub(crate) fn grant_person_start(&self, params: &Value) -> Result<Value, RpcError> {
        let id = params.get("clientMsgId").and_then(Value::as_str).unwrap_or_default();
        self.person_starts.lock().unwrap_or_else(|e| e.into_inner()).grant(id, Instant::now())?;
        Ok(json!({"granted": true, "ttlSecs": TTL.as_secs()}))
    }

    /// The fleet hold's answer to a new chat (`fleet_hold_refuses_new`), except that a refused
    /// start that names a live pass spends it and goes on. `may_spend`: no agent may be behind the
    /// connection and it is no web client; without it no pass is looked at.
    pub(crate) fn fleet_hold_refuses_start(
        &self,
        name: Option<&str>,
        family: Option<&str>,
        person: bool,
        meta: Option<&Value>,
        may_spend: bool,
    ) -> Option<RpcError> {
        self.fleet_hold_refuses_start_at(name, family, person, meta, may_spend, Instant::now())
    }

    pub(crate) fn fleet_hold_refuses_start_at(
        &self,
        name: Option<&str>,
        family: Option<&str>,
        person: bool,
        meta: Option<&Value>,
        may_spend: bool,
        now: Instant,
    ) -> Option<RpcError> {
        let refusal = self.fleet_hold_refuses_new(name, family, person)?;
        let ids = requested(meta);
        if may_spend
            && !ids.is_empty()
            && self.person_starts.lock().unwrap_or_else(|e| e.into_inner()).redeem(ids, now)
        {
            return None;
        }
        Some(refusal)
    }
}

#[cfg(test)]
#[path = "person_start_tests.rs"]
mod tests;
