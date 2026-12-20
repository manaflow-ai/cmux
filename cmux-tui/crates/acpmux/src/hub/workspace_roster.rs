//! Select just the identities and placement already known by the daemon.
//! A disconnected peer should never delay discovery of an open chat.
use super::{Hub, app_exit, host_label};
use crate::rpc::RpcError;
use crate::workspace_roster::{self as roster, Details, Session};
use serde_json::{Value, json};

/// A child session can keep the lane working after the parent hit quota.
/// Count only a settled failure. A running or scheduled retry supersedes it.
fn failed_turn_at(row: &Value) -> Option<u64> {
    let last = &row["lastTurn"];
    if !matches!(row["status"].as_str(), Some("ready" | "idle"))
        || !matches!(row.get("turn"), Some(Value::Null))
        || row["queued"] != 0
        || row["pendingPermissions"] != 0
        || !row["retry"].is_null()
        || row["retryDeciding"] == true
        || !row["capacityWait"].is_null()
        || row["starting"] == true
        || row["bgTasksRunning"].as_u64().unwrap_or(0) > 0
        || row["subsessionsWaiting"].as_u64().unwrap_or(0) > 0
        || last["recoveredAt"].is_u64()
        || super::stalled_turn::shown_last_status(row) != Some("failed")
    {
        return None;
    }
    last["endedAt"].as_u64()
}

/// Use the same failure and recovery decisions as `ls`. Keep process
/// status separate: a ready process can still have a failed turn.
fn details(row: &Value) -> Details {
    if row["stale"] == true {
        return Details::default();
    }
    let lane = &row["lane"];
    let lane_since = lane["since"].as_u64();
    let mut details = Details {
        model: row["model"].as_str().map(str::to_owned),
        status: row["status"].as_str().map(str::to_owned),
        lane_state: lane["state"].as_str().map(str::to_owned),
        lane_since,
        failed_turn_at: failed_turn_at(row),
        ..Details::default()
    };
    let error = details
        .failed_turn_at
        .and_then(|_| row.pointer("/lastTurn/errorText")?.as_str())
        .or_else(|| match details.lane_state.as_deref() {
            Some("failed") => lane.get("error")?.as_str(),
            _ => None,
        });
    if let Some(error) = error {
        use crate::usage_limit::{AccountLimitKind, account_limit};
        let cause = match account_limit(error).map(|limit| limit.kind) {
            Some(AccountLimitKind::UsageLimit) => "quota",
            Some(AccountLimitKind::Disabled) => "account_disabled",
            None => super::pause_state::cause(error),
        };
        details.failure = Some(cause);
        if matches!(cause, "quota" | "rate_limit" | "capacity") {
            details.resets_at = details
                .failed_turn_at
                .or(lane_since)
                .and_then(|at| super::auto_resume::reset_hint::reset_at(error, None, at));
        }
    }
    details
}

fn remote(row: &Value) -> Option<Session> {
    let field = |key: &str| row.get(key)?.as_str().map(str::to_owned);
    let peer = field("peer");
    let id = field("sessionId")?;
    let session = peer
        .as_deref()
        .and_then(|name| id.strip_prefix(name)?.strip_prefix('/'))
        .unwrap_or(&id)
        .to_owned();
    Some(Session {
        session,
        agent_session_id: field("agentSessionId"),
        name: field("name"),
        title: field("title")
            .or_else(|| row.pointer("/goal/objective")?.as_str().map(str::to_owned)),
        harness: field("harness"),
        family: field("family"),
        host_name: peer.clone(),
        host: peer,
        details: details(row),
        state: if row["stale"] == true {
            "unknown".into()
        } else {
            field("status").unwrap_or_default()
        },
        workspace_id: field("workspaceId"),
        tab_id: field("tab_link").and_then(|link| roster::tab_id(&link).ok().map(str::to_owned)),
    })
}

impl Hub {
    fn roster_sessions(&self, tabs: &[Value]) -> Vec<Session> {
        let ids: std::collections::HashSet<_> =
            tabs.iter().filter_map(roster::agent_session).collect();
        let bound = |id: &str, native: Option<&str>| {
            ids.contains(id) || native.is_some_and(|id| ids.contains(id))
        };
        let local: Vec<_> =
            self.sessions.lock().unwrap_or_else(|e| e.into_inner()).values().cloned().collect();
        let mut sessions = Vec::with_capacity(local.len());
        for s in local {
            let m = s.meta_shared();
            let placement = app_exit::placement(&m.id);
            if !bound(&m.id, m.agent_session_id.as_deref())
                && !m.session_env.contains_key("CMUX_WORKSPACE_ID")
                && !m.session_env.contains_key("CMUX_TAB_ID")
                && !m.session_env.contains_key("CMUX_TUI_TERMINAL_ID")
                && m.watching.is_none()
                && placement.is_none()
            {
                continue;
            }
            let tab = ["CMUX_TAB_ID", "CMUX_TUI_TERMINAL_ID"]
                .iter()
                .find_map(|key| m.session_env.get(*key).cloned())
                .or_else(|| {
                    Some(
                        m.watching.as_ref()?.terminal.as_ref()?.input.as_ref()?.terminal_id.clone(),
                    )
                })
                .or_else(|| placement.as_ref().map(|p| p.1.clone()))
                .or_else(|| m.session_env.get("CMUX_SURFACE_ID").cloned());
            sessions.push(Session {
                session: m.id.clone(),
                agent_session_id: m.agent_session_id.clone(),
                name: Some(m.name.clone()),
                title: m.title.clone().or_else(|| m.goal.as_ref().map(|g| g.objective.clone())),
                harness: Some(m.harness.clone()),
                family: m.family.clone(),
                host: Some(host_label().to_owned()),
                host_name: Some(host_label().to_owned()),
                state: app_exit::row_status(&s, m.status),
                details: Details { local_id: Some(m.id.clone()), ..Details::default() },
                workspace_id: m
                    .session_env
                    .get("CMUX_WORKSPACE_ID")
                    .cloned()
                    .or_else(|| placement.map(|p| p.0)),
                tab_id: tab,
            });
        }
        // A peer may have thousands of closed sessions. Decode only rows
        // with placement or a binding in this snapshot.
        self.visit_remote_sessions(
            |r| {
                r.summary.has_roster_placement()
                    || bound(&r.receipt.mux_session_id, r.summary.agent_session_id())
            },
            |row| sessions.extend(remote(&row)),
        );
        sessions
    }

    fn roster_details(&self, rows: &mut [roster::Row]) {
        for row in rows {
            let Some(id) = row.details.local_id.take() else { continue };
            let session = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(&id).cloned();
            if let Some(s) = session {
                row.details = details(&self.session_list_summary(&s));
            }
        }
    }

    pub(crate) fn workspace_roster(&self, params: &Value) -> Result<Value, RpcError> {
        let tabs = params
            .get("tabs")
            .and_then(Value::as_array)
            .ok_or_else(|| RpcError::invalid_params("tabs must be an array"))?;
        match (params.get("workspace"), params.get("link")) {
            (Some(Value::String(workspace)), None) => {
                let ws = roster::workspace_id(workspace).map_err(RpcError::invalid_params)?;
                let key = params.get("workspace_key").and_then(Value::as_str);
                let mut rows = roster::join(ws, key, tabs, &self.roster_sessions(tabs));
                self.roster_details(&mut rows);
                Ok(json!({"workspace":ws,"sessions":rows}))
            }
            (None, Some(Value::String(link))) => {
                let id = roster::tab_id(link).map_err(RpcError::invalid_params)?;
                let row = roster::resolve_tab(id, tabs, &self.roster_sessions(tabs))
                    .map_err(RpcError::invalid_params)?;
                Ok(match row {
                    Some(mut row) => {
                        self.roster_details(std::slice::from_mut(&mut row));
                        json!({"tab_id":id,"sessions":[row]})
                    }
                    None => json!({"tab_id":id,"sessions":[],"message":"no agent in this tab"}),
                })
            }
            _ => Err(RpcError::invalid_params("choose a workspace or a tab link")),
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "workspace_roster_tests.rs"]
mod tests;
