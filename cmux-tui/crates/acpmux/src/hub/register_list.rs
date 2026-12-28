//! `acpmux register --list`: the chats registered on this machine, whether each answers now,
//! and what ends its registration.
//!
//! Leo, 2026-12-01, of a desktop chat whose name stopped answering after a restart while every
//! sender saw only "no session matches": "tbh maybe we ought to make the ergo wrt the
//! registering better? onboarding and teaching for those commands". A registration is good for
//! one Claude Code process: the list says which names still have theirs.

use super::super::{Hub, SessionStatus};
use super::is_registered;
use cmux_tui_util::sort::SliceSortErased as _;
use serde_json::{Value, json};

/// Why a registered chat whose process is gone does not answer, and what brings it back.
pub(crate) const PROCESS_GONE: &str = "its Claude Code process exited; it answers again when the chat restarts with the renew hook (`acpmux register --install-hook`), or runs `acpmux register NAME` again";

/// One registered chat's row: `answers` is whether the process the registration recorded
/// (`kept`: its pid and start) still runs (`runs`) with nothing recorded against it
/// (`unreachable`, the row's `bridge.unreachable` tag).
pub(crate) fn row(
    name: &str,
    session_id: &str,
    kept: Option<(u32, Option<u64>)>,
    runs: bool,
    unreachable: Option<&str>,
) -> Value {
    let answers = kept.is_some() && runs && unreachable.is_none();
    let why = match (answers, unreachable) {
        (true, _) => None,
        (false, Some(why)) => Some(why.to_owned()),
        (false, None) => Some(PROCESS_GONE.replace("NAME", name)),
    };
    json!({
        "name": name,
        "sessionId": session_id,
        "pid": kept.map(|k| k.0),
        "answers": answers,
        "why": why,
        "lapses": "when its Claude Code process exits, unless the renew hook runs in it",
    })
}

impl Hub {
    /// `_acpmux/register` from the local process `peer_pid`: `list` answers with
    /// [`Hub::registered_list`] and changes nothing; anything else registers the caller.
    pub async fn register_request(
        self: &std::sync::Arc<Self>,
        peer_pid: u32,
        params: &Value,
    ) -> Result<Value, crate::rpc::RpcError> {
        if params.get("list").and_then(Value::as_bool) == Some(true) {
            return Ok(self.registered_list());
        }
        let req = super::RegisterRequest::from_params(params)?;
        self.register_caller(peer_pid, req).await
    }

    /// Every chat `acpmux register` registered here that is not closed, by name.
    pub fn registered_list(&self) -> Value {
        let chats: Vec<(String, String, Option<String>)> = {
            let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            sessions
                .values()
                .filter(|s| is_registered(s))
                .filter_map(|s| {
                    s.read_meta(|m| {
                        (m.status != SessionStatus::Closed).then(|| {
                            let why = m
                                .tags
                                .get(crate::hub::bridge::UNREACHABLE_TAG)
                                .map(|t| t.value.clone());
                            (s.id.clone(), m.name.clone(), why)
                        })
                    })
                })
                .collect()
        };
        let (home, claude_home) = (crate::config::home(), self.harness_homes().claude);
        // Files: off the runtime's workers (RFD 0124 R6).
        let mut rows: Vec<Value> = crate::qos::off_worker(|| {
            chats
                .iter()
                .map(|(id, name, why)| {
                    let kept = crate::claude_peers::kept_token(&home, id);
                    let runs = kept.as_ref().is_some_and(|k| {
                        k.started.is_some()
                            && crate::claude_peers::started_at(&claude_home, k.pid) == k.started
                    });
                    row(name, id, kept.map(|k| (k.pid, k.started)), runs, why.as_deref())
                })
                .collect()
        });
        rows.sort_by_erased(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
        json!({"host": crate::host_pressure::host_name(), "registered": rows})
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "register_list_tests.rs"]
mod tests;
