//! Host-wide mode of the indexed session search. Each peer searches its own store, including
//! closed and evicted chats its live session mirror omits. A forwarded search never asks another
//! peer.

use std::collections::HashSet;

use super::*;
use crate::session_search::{MAX_LIMIT, Query, Role, TextView, search_messages};
use futures::{StreamExt as _, stream};

static READS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);

const DEFAULT_PEER_TIMEOUT_MS: u64 = 60_000;
const MIN_PEER_TIMEOUT_MS: u64 = 500;

#[derive(Debug, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Hit {
    pub session: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harness: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    pub host: String,
    pub at: u64,
    pub seq: u64,
    pub turn_time: String,
    pub role: Role,
    pub preview: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub matches: Option<usize>,
}

#[derive(Default, serde::Deserialize, serde::Serialize)]
pub(crate) struct Answer {
    pub hits: Vec<Hit>,
    pub incomplete: Vec<String>,
}

impl Answer {
    pub(crate) fn newest(&mut self, limit: usize) {
        self.hits.sort_unstable_by(|a, b| {
            b.at.cmp(&a.at)
                .then_with(|| a.host.cmp(&b.host))
                .then_with(|| a.session_id.cmp(&b.session_id))
                .then_with(|| b.seq.cmp(&a.seq))
        });
        self.hits.truncate(limit);
    }
}

struct SessionCandidate {
    updated_at: u64,
    id: String,
    name: String,
    title: Option<String>,
    harness: Option<String>,
    agent_session_id: Option<String>,
    evicted: Option<Arc<super::evict::Evicted>>,
}

impl SessionCandidate {
    fn details(&self) -> (Option<String>, Option<String>, Option<String>) {
        if let Some(evicted) = &self.evicted {
            let unpacked = serde_json::from_str::<Value>(&evicted.row_text(false)).ok();
            let title = unpacked
                .as_ref()
                .and_then(|v| v.get("title"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(str::to_owned);
            let harness = unpacked
                .as_ref()
                .and_then(|v| v.get("harness"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(str::to_owned);
            let agent_session_id = self.agent_session_id.clone().or_else(|| {
                unpacked
                    .as_ref()
                    .and_then(|v| v.get("agentSessionId"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
            });
            return (title, harness, agent_session_id);
        }
        (self.title.clone(), self.harness.clone(), self.agent_session_id.clone())
    }
}

fn parse_per_session(params: &Value) -> Result<Option<usize>, String> {
    match params.get("perSession") {
        None | Some(Value::Null) => Ok(None),
        Some(v) => {
            let n = v.as_u64().filter(|n| *n > 0).ok_or("perSession must be a positive number")?;
            Ok(Some(usize::try_from(n).unwrap_or(MAX_LIMIT).min(MAX_LIMIT)))
        }
    }
}

fn parse_timeout_ms(params: &Value) -> Result<u64, String> {
    match params.get("timeoutMs") {
        None | Some(Value::Null) => Ok(DEFAULT_PEER_TIMEOUT_MS),
        Some(v) => {
            let n = v.as_u64().filter(|n| *n > 0).ok_or("timeoutMs must be a positive number")?;
            Ok(n.clamp(MIN_PEER_TIMEOUT_MS, DEFAULT_PEER_TIMEOUT_MS))
        }
    }
}

impl Hub {
    fn search_local_history(
        &self,
        query: &Query,
        per_session: Option<usize>,
        from_peer: bool,
    ) -> Answer {
        let mut answer = Answer::default();
        // A peer knows this host by the name it configured; only the local CLI gets its hostname.
        let host = if from_peer { String::new() } else { crate::pairing::machine_name() };
        let view = if from_peer { TextView::PeerConversation } else { TextView::Conversation };
        let mut failed = 0_usize;
        let mut seen = HashSet::new();
        let mut sessions: Vec<SessionCandidate> = self
            .session_handles()
            .into_iter()
            .map(|session| {
                seen.insert(session.id.clone());
                session.read_meta(|meta| SessionCandidate {
                    updated_at: meta.updated_at,
                    id: session.id.clone(),
                    name: meta.name.clone(),
                    title: meta.title.clone().filter(|t| !t.is_empty()),
                    harness: (!meta.harness.is_empty()).then(|| meta.harness.clone()),
                    agent_session_id: meta.agent_session_id.clone().filter(|s| !s.is_empty()),
                    evicted: None,
                })
            })
            .collect();
        // Evicted chats stay on disk (their search-index and event log remain readable), so
        // stopped chats older than the idle eviction window stay searchable too.
        for row in self.evicted.rows() {
            if !seen.insert(row.keys.id.clone()) {
                continue;
            }
            sessions.push(SessionCandidate {
                updated_at: row.keys.updated_at,
                id: row.keys.id.clone(),
                name: row.keys.name.clone(),
                title: None,
                harness: None,
                agent_session_id: row.keys.agent_session_id.clone().filter(|s| !s.is_empty()),
                evicted: Some(row),
            });
        }
        sessions
            .sort_unstable_by(|a, b| b.updated_at.cmp(&a.updated_at).then_with(|| a.id.cmp(&b.id)));
        let session_limit = per_session.map_or(query.limit, |cap| cap.min(query.limit));
        let per_query = Query {
            needle: query.needle.clone(),
            role: query.role,
            since_ms: query.since_ms,
            limit: session_limit,
            with_turn_time: query.with_turn_time,
        };
        for candidate in sessions {
            // Every persisted event moves updated_at. An older session cannot displace the
            // last hit, even if several newer matches came from the same session.
            if answer.hits.len() == query.limit
                && answer.hits.last().is_some_and(|hit| candidate.updated_at < hit.at)
            {
                break;
            }
            match search_messages(self.store.as_ref(), &candidate.id, &per_query, view) {
                Ok(result) => {
                    if result.hits.is_empty() {
                        continue;
                    }
                    let (title, harness, agent_session_id) = candidate.details();
                    let matches = per_session.map(|_| result.matched_entries);
                    let session_name = if candidate.name.is_empty() {
                        candidate.id.clone()
                    } else {
                        candidate.name.clone()
                    };
                    for hit in result.hits {
                        answer.hits.push(Hit {
                            session: session_name.clone(),
                            session_id: candidate.id.clone(),
                            title: title.clone(),
                            harness: harness.clone(),
                            agent_session_id: agent_session_id.clone(),
                            host: host.clone(),
                            seq: hit.seq,
                            at: hit.at,
                            turn_time: hit
                                .turn_time
                                .unwrap_or_else(|| crate::clock_text::iso(hit.at)),
                            role: hit.role,
                            preview: hit.snippet,
                            matches,
                        });
                    }
                    answer.newest(query.limit);
                }
                Err(error) => {
                    if failed == 0 {
                        answer.incomplete.push(format!("{}: {error}", candidate.id));
                    }
                    failed = failed.saturating_add(1);
                }
            }
        }
        if failed > 1 {
            answer.incomplete.push(format!("{failed} sessions could not be searched"));
        }
        answer
    }

    pub(crate) async fn search_history(
        self: &Arc<Self>,
        params: &Value,
        include_peers: bool,
    ) -> Result<Value, RpcError> {
        let per_session = parse_per_session(params).map_err(RpcError::invalid_params)?;
        let timeout_ms = parse_timeout_ms(params).map_err(RpcError::invalid_params)?;
        let mut forward = json!({
            "allSessions": true, "query": params.get("query"), "limit": params.get("limit")
        });
        if let (Some(cap), Some(obj)) = (per_session, forward.as_object_mut()) {
            obj.insert("perSession".into(), json!(cap));
        }
        if let Some(obj) = forward.as_object_mut() {
            obj.insert("timeoutMs".into(), json!(timeout_ms));
        }
        let query = Query::from_params(&forward).map_err(RpcError::invalid_params)?;
        let limit = query.limit;
        let hub = self.clone();
        let slot = READS.acquire().await.map_err(|error| RpcError::internal(error.to_string()))?;
        let local = tokio::task::spawn_blocking(move || {
            let _slot = slot;
            hub.search_local_history(&query, per_session, !include_peers)
        });
        let peers =
            if include_peers { self.peers.load().values().cloned().collect() } else { Vec::new() };
        let peer_timeout = std::time::Duration::from_millis(timeout_ms);
        let mut replies = stream::iter(peers)
            .map(|peer| {
                let params = forward.clone();
                async move {
                    let reply = tokio::time::timeout(
                        peer_timeout,
                        peer.request(method::MUX_SESSION_SEARCH, params),
                    )
                    .await;
                    let reply = reply
                        .map_err(|_| format!("search timed out after {}ms", timeout_ms))
                        .and_then(|reply| reply.map_err(|error| error.message))
                        .and_then(|value| {
                            serde_json::from_value::<Answer>(value).map_err(|e| e.to_string())
                        });
                    (peer.name.clone(), reply)
                }
            })
            .buffer_unordered(8);
        let mut answer = Answer::default();
        while let Some((host, reply)) = replies.next().await {
            match reply {
                Ok(mut remote) => {
                    for hit in &mut remote.hits {
                        hit.host.clone_from(&host);
                    }
                    answer.hits.extend(remote.hits);
                    answer.newest(limit);
                    answer
                        .incomplete
                        .extend(remote.incomplete.into_iter().map(|e| format!("{host}: {e}")));
                }
                Err(error) => answer.incomplete.push(format!("{host}: {error}")),
            }
        }
        let here = local.await.map_err(|e| RpcError::internal(e.to_string()))?;
        answer.hits.extend(here.hits);
        answer.incomplete.extend(here.incomplete);
        answer.newest(limit);
        Ok(json!(answer))
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "history_search_tests.rs"]
mod tests;
