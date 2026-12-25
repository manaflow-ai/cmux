//! Durable surge thread ownership bindings.
//!
//! A binding is deliberately owned by the recipient session.  The caller may only set or
//! remove a binding for the session it is running, or as the person; the owner id is always
//! taken from the resolved target rather than accepted from request parameters.  Records live in
//! that session's journal, so triage can resolve the owner after a restart without trusting a
//! sender supplied label.

use super::*;
use std::collections::BTreeMap;

pub(crate) const RECORD_KIND: &str = "inbox_subscription";

fn thread_id(thread: &str) -> Result<&str, RpcError> {
    let thread = thread.trim();
    if thread.is_empty() {
        Err(RpcError::invalid_params("threadId must not be empty"))
    } else {
        Ok(thread)
    }
}

/// Replay the latest active binding for each thread.  The owner is checked against the target
/// session even though the RPC never accepts an owner id, so old or hand-written records cannot
/// make one session claim another's thread.
fn replay(
    target_id: &str,
    records: impl IntoIterator<Item = crate::store::EventRecord>,
) -> BTreeMap<String, String> {
    let mut bindings = BTreeMap::new();
    for record in records {
        if record.kind != RECORD_KIND {
            continue;
        }
        let Some(thread) =
            record.msg.get("threadId").and_then(Value::as_str).filter(|v| !v.is_empty())
        else {
            continue;
        };
        let Some(owner) = record.msg.get("ownerSessionId").and_then(Value::as_str) else {
            continue;
        };
        if owner != target_id {
            continue;
        }
        if record.msg.get("active").and_then(Value::as_bool).unwrap_or(true) {
            bindings.insert(thread.to_owned(), owner.to_owned());
        } else {
            bindings.remove(thread);
        }
    }
    bindings
}

impl Hub {
    fn inbox_subscription_bindings(
        &self,
        session: &Session,
    ) -> Result<BTreeMap<String, String>, RpcError> {
        let mut records = Vec::new();
        self.scan_for_rebuild(session, &[RECORD_KIND], &mut |record| {
            records.push(record);
            true
        })
        .map_err(|e| RpcError::internal(format!("read inbox subscriptions: {e}")))?;
        Ok(replay(&session.id, records))
    }

    /// Set the target session's own durable binding for `thread`.
    pub(crate) fn set_inbox_subscription(
        &self,
        session: &Session,
        thread: &str,
    ) -> Result<Value, RpcError> {
        let thread = thread_id(thread)?;
        let owner = session.id.as_str();
        let (_, stored) = self.append_logged(
            session,
            "mux",
            RECORD_KIND,
            json!({"threadId": thread, "ownerSessionId": owner, "active": true}),
            None,
        );
        if !stored {
            return Err(RpcError::internal("could not persist inbox subscription"));
        }
        self.note_inbox_subscription(owner, thread, true);
        Ok(json!({
            "sessionId": owner,
            "threadId": thread,
            "ownerSessionId": owner,
            "subscribed": true,
        }))
    }

    /// Remove the target session's durable binding for `thread`.
    pub(crate) fn remove_inbox_subscription(
        &self,
        session: &Session,
        thread: &str,
    ) -> Result<Value, RpcError> {
        let thread = thread_id(thread)?;
        let owner = session.id.as_str();
        let (_, stored) = self.append_logged(
            session,
            "mux",
            RECORD_KIND,
            json!({"threadId": thread, "ownerSessionId": owner, "active": false}),
            None,
        );
        if !stored {
            return Err(RpcError::internal("could not persist inbox subscription removal"));
        }
        self.note_inbox_subscription(owner, thread, false);
        Ok(json!({
            "sessionId": owner,
            "threadId": thread,
            "ownerSessionId": owner,
            "subscribed": false,
        }))
    }

    /// List the target session's active durable thread bindings.
    pub(crate) fn inbox_subscriptions(&self, session: &Session) -> Result<Value, RpcError> {
        let subscriptions = self
            .inbox_subscription_bindings(session)?
            .into_iter()
            .map(|(thread, owner)| json!({"threadId": thread, "ownerSessionId": owner}))
            .collect::<Vec<_>>();
        Ok(json!({"sessionId": session.id, "subscriptions": subscriptions}))
    }
}

/// The thread owners the hub knows, loaded lazily per authorized candidate owner session:
/// thread to `(owner session -> at)`, the newest authorized subscription of a thread winning.
/// Only authorized, open, non-cold candidate sessions are ever scanned, so a triage pass never
/// scans every chat on the machine or rehydrates closed/cold-archived chats.
#[derive(Default)]
pub(crate) struct Subscribers {
    map: BTreeMap<String, BTreeMap<String, u64>>,
    loaded: std::collections::HashSet<String>,
    in_flight: std::collections::HashMap<String, Vec<(Value, u64)>>,
}

/// One subscription record of session `owner`'s journal into `map`.
pub(super) fn apply_subscription(
    map: &mut BTreeMap<String, BTreeMap<String, u64>>,
    owner: &str,
    msg: &Value,
    at: u64,
) {
    let Some(thread) = msg.get("threadId").and_then(Value::as_str).filter(|t| !t.is_empty()) else {
        return;
    };
    if msg.get("ownerSessionId").and_then(Value::as_str) != Some(owner) {
        return;
    }
    let subscribed = map.entry(thread.to_owned()).or_default();
    if msg.get("active").and_then(Value::as_bool).unwrap_or(true) {
        subscribed.insert(owner.to_owned(), at);
    } else {
        subscribed.remove(owner);
    }
    if subscribed.is_empty() {
        map.remove(thread);
    }
}

/// The owner of each thread among `subscribed` that `authorized` allows.
pub(super) fn authorized_owners(
    subscribed: &BTreeMap<String, BTreeMap<String, u64>>,
    authorized: impl Fn(&str, &str) -> bool,
) -> crate::surge_triage::Owners {
    let pick = |thread: &str, owners: &BTreeMap<String, u64>| {
        owners
            .iter()
            .filter(|(o, _)| authorized(thread, o))
            .max_by(|a, b| a.1.cmp(b.1).then(b.0.cmp(a.0)))
            .map(|(o, _)| o.clone())
    };
    crate::surge_triage::Owners(
        subscribed
            .iter()
            .filter_map(|(t, owners)| pick(t, owners).map(|o| (t.clone(), o)))
            .collect(),
    )
}

impl Hub {
    /// The subscription RPC's change: kept in the owners the hub knows once `owner` is loaded.
    pub(crate) fn note_inbox_subscription(&self, owner: &str, thread: &str, active: bool) {
        let msg = json!({"threadId": thread, "ownerSessionId": owner, "active": active});
        let at = now_ms();
        let mut subs = self.surge_subscribers.lock().unwrap_or_else(|e| e.into_inner());
        if subs.loaded.contains(owner) {
            apply_subscription(&mut subs.map, owner, &msg, at);
        } else if let Some(noted) = subs.in_flight.get_mut(owner) {
            noted.push((msg, at));
        }
    }

    /// The thread owners for `recipient`: scans only authorized, open, non-cold candidates lazily
    /// and once per candidate so triage never unpacks cold archives across the store.
    pub(super) fn surge_owners(
        &self,
        recipient: &Session,
        grants: &crate::surge_triage::Owners,
    ) -> crate::surge_triage::Owners {
        let meta = recipient.meta();
        let parent = meta.lineage.as_ref().map(|l| l.parent.as_str());
        let delegator = meta.delegator.as_deref();
        let authorized = |thread: &str, owner: &str| {
            grants.0.get(thread).is_some_and(|g| g == owner)
                || Some(owner) == parent
                || Some(owner) == delegator
        };
        let mut candidates: Vec<String> = grants.0.values().cloned().collect();
        if let Some(p) = parent {
            candidates.push(p.to_owned());
        }
        if let Some(d) = delegator {
            candidates.push(d.to_owned());
        }
        candidates.sort();
        candidates.dedup();
        self.surge_subscribed_for(&candidates);
        let subs = self.surge_subscribers.lock().unwrap_or_else(|e| e.into_inner());
        authorized_owners(&subs.map, authorized)
    }

    fn surge_subscribed_for(&self, candidates: &[String]) {
        for owner_id in candidates {
            if self
                .surge_subscribers
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .loaded
                .contains(owner_id)
            {
                continue;
            }
            let Some(s) = self.session_get(owner_id) else {
                continue;
            };
            if super::queue::closing(&s)
                || s.read_meta(|m| m.cold.is_some())
                || self.store.is_cold(&s.id)
            {
                continue;
            }
            {
                let mut subs = self.surge_subscribers.lock().unwrap_or_else(|e| e.into_inner());
                if subs.loaded.contains(owner_id) {
                    continue;
                }
                subs.in_flight.entry(owner_id.clone()).or_default();
            }
            let mut local = BTreeMap::new();
            let read = self.scan_for_rebuild(&s, &[RECORD_KIND], &mut |e| {
                apply_subscription(&mut local, &s.id, &e.msg, e.at);
                true
            });
            if let Err(e) = read {
                tracing::warn!(session = %s.id, "surge triage: subscriptions unread: {e}");
            }
            let mut subs = self.surge_subscribers.lock().unwrap_or_else(|e| e.into_inner());
            if subs.loaded.contains(owner_id) {
                continue;
            }
            for (thread, owners) in local {
                subs.map.entry(thread).or_default().extend(owners);
            }
            for (msg, at) in subs.in_flight.remove(owner_id).unwrap_or_default() {
                apply_subscription(&mut subs.map, owner_id, &msg, at);
            }
            subs.loaded.insert(owner_id.clone());
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "inbox_subscription_tests.rs"]
mod tests;
