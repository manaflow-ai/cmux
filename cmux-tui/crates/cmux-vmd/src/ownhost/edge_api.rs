//! The TLS edge's part of the ownhost API (edge.rs does the serving): start it with the daemon,
//! set a new VM's rules and guest trust at create, and replace one rule (the hourly token refresh).

use std::collections::BTreeMap;
use std::sync::Arc;

use axum::Json;
use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::IntoResponse;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use serde::Deserialize;
use serde_json::json;

use super::{OwnHost, St, backend, bad, not_found};
use crate::edge::{self, Edge};
use crate::host::{ExecRequest, Host};
use crate::server::{ApiError, ApiResult};

/// Open the edge's CA and rules under `<root>/edge` and serve it on [`edge::EDGE_PORT`]; each
/// connection's VM is the one in the slot whose veth address it comes from.
pub(super) async fn start_edge(
    host: &Arc<Host>,
    scope: &cmux_scope::Scope,
) -> anyhow::Result<Arc<Edge>> {
    let e = Edge::open(host.config().root.join("edge"))?;
    let listener = tokio::net::TcpListener::bind(edge::listen_addr()).await?;
    let weak = Arc::downgrade(host);
    let lookup: edge::PeerLookup = Arc::new(move |ip| {
        let slot = edge::slot_of_peer(ip)?;
        let host = weak.upgrade()?;
        host.list().into_iter().find(|m| m.slot == slot).map(|m| m.id)
    });
    scope.spawn_until_cancelled("edge", Arc::clone(&e).serve(listener, lookup));
    Ok(e)
}

/// Make the new VM use its edge rules: keep them, then point its domains at the gateway and
/// trust the host CA in the guest. The guest gets the domains and the CA, never a header.
pub(super) async fn install_edge(
    own: &OwnHost,
    vm: &str,
    rules: Vec<edge::Rule>,
) -> Result<(), ApiError> {
    let Some(e) = &own.edge else { return Err(bad("this host has no TLS edge")) };
    let domains: Vec<String> = rules.iter().map(|r| r.domain.clone()).collect();
    e.set(vm, rules).map_err(backend)?;
    let req = ExecRequest {
        program: "/bin/sh".into(),
        args: vec!["-s".into()],
        stdin: B64.encode(edge::guest_setup(&domains, e.ca_pem())),
        timeout_ms: 30_000,
        ..ExecRequest::default()
    };
    match own.host.exec(vm, req).await {
        Ok((0, _, _)) => Ok(()),
        Ok((code, _, stderr)) => Err(backend(anyhow::anyhow!(
            "guest edge setup exited {code}: {}",
            String::from_utf8_lossy(&stderr).trim()
        ))),
        Err(e) => Err(e.into()),
    }
}

#[derive(Deserialize)]
pub(super) struct EdgeRuleBody {
    destination: edge::Destination,
    #[serde(default)]
    headers: BTreeMap<String, String>,
}

/// The platform's replace (cmux-platform ownhost `replaceTlsRule`): the rule names its domain.
/// `request_id` is accepted; a replace is idempotent on its own.
#[derive(Deserialize)]
pub(super) struct ReplaceBody {
    #[serde(default, rename = "request_id")]
    _request_id: Option<String>,
    rule: NamedRule,
}

#[derive(Deserialize)]
struct NamedRule {
    domain: String,
    destination: edge::Destination,
    #[serde(default)]
    headers: BTreeMap<String, String>,
}

/// What this host can do, for the platform to read before it routes a feature here.
pub(super) fn capabilities(edge_on: bool) -> serde_json::Value {
    json!({"edge_rules": edge_on, "edge_rule_replace": edge_on, "max_edge_rules": edge::MAX_RULES})
}

pub(super) async fn get_capabilities(State(own): St) -> ApiResult {
    Ok(Json(capabilities(own.edge.is_some())).into_response())
}

/// `PUT /v1/vms/{id}/edge-rules` with `{request_id, rule: {domain, destination, headers}}`.
pub(super) async fn replace_named_edge_rule(
    State(own): St,
    Path(id): Path<String>,
    Json(b): Json<ReplaceBody>,
) -> ApiResult {
    let NamedRule { domain, destination, headers } = b.rule;
    replace(&own, id, domain, destination, headers)
}

/// Replace the VM's rule for `domain` (vmapi's PUT .../https-proxies/{hostname}): 404 when the VM
/// has no rule for it.
pub(super) async fn replace_edge_rule(
    State(own): St,
    Path((id, domain)): Path<(String, String)>,
    Json(b): Json<EdgeRuleBody>,
) -> ApiResult {
    replace(&own, id, domain, b.destination, b.headers)
}

fn replace(
    own: &OwnHost,
    id: String,
    domain: String,
    destination: edge::Destination,
    headers: BTreeMap<String, String>,
) -> ApiResult {
    own.host.get(&id).map_err(|_| not_found())?;
    let rule = edge::Rule::new(&domain, destination, headers).map_err(|e| bad(format!("{e:#}")))?;
    let Some(e) = &own.edge else { return Err(bad("this host has no TLS edge")) };
    if !e.replace(&id, rule).map_err(backend)? {
        return Err(ApiError(
            StatusCode::NOT_FOUND,
            "rule_not_found",
            "no edge rule for that domain".into(),
        ));
    }
    Ok(Json(json!({"vm_id": id, "domain": domain.to_ascii_lowercase(), "replaced": true}))
        .into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn capabilities_report_the_edge_only_when_it_runs() {
        assert_eq!(capabilities(true)["edge_rules"], json!(true));
        assert_eq!(capabilities(true)["edge_rule_replace"], json!(true));
        assert_eq!(capabilities(false)["edge_rules"], json!(false));
    }

    #[test]
    fn the_platforms_replace_body_parses() {
        let b: ReplaceBody = serde_json::from_value(json!({
            "request_id": "r-1",
            "rule": {"domain": "platform.cmux.internal",
                     "destination": {"host": "api.example.com", "port": 443},
                     "headers": {"authorization": "Bearer x"}},
        }))
        .unwrap();
        let rule = edge::Rule::new(&b.rule.domain, b.rule.destination, b.rule.headers).unwrap();
        assert_eq!(rule.domain, "platform.cmux.internal");
        assert_eq!(rule.headers["authorization"], "Bearer x");
        assert!(serde_json::from_value::<ReplaceBody>(json!({"request_id": "r"})).is_err());
    }
}
