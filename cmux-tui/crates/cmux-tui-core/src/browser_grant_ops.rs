//! Browser grants over `cmux.protocol/2` (RFD 0125 D9): the rows of
//! "Agents on this site" in the site-info popover and the agent rows of
//! the profile menu read one table, `browser_grants` (D7.2), at two
//! scopes.
//!
//! - `browser.grant.list {site}` lists the live leases on one site
//!   (a host, a URL or a registrable domain), across profiles unless
//!   `profile` narrows it; `browser.grant.list {profile}` lists the live
//!   leases of one profile. Each row carries its agent (`holder` in its
//!   `agent_scope`), tier and `expires_in_ms` (the time left), so the app
//!   draws the row and does no lease math. A revoked or expired grant is
//!   not a row.
//! - `browser.grant.revoke {id}` ends one lease (the row's Revoke).
//!   Revoking a revoked grant answers it with `changed` false.
//!
//! The site's default (Never, Ask, Read) rides the site answer as
//! `site_default`. No per-site default is stored yet, so it is the one
//! every site has today: an agent without a lease asks at the wall
//! (D7.3), `ask`.

use std::sync::Arc;

use serde_json::{Value, json};

use crate::history_ops::ledger;
use crate::resource::{ResourceError, ResourceOperation};
use crate::resource_router::ParsedResourceRequest;
use crate::workspace_registry::BrowserGrant;
use crate::{Mux, ResourceTarget};

/// A site's default for an agent that holds no lease on it.
pub(crate) const SITE_DEFAULT: &str = "ask";

pub(crate) fn handles(operation: ResourceOperation) -> bool {
    matches!(operation, ResourceOperation::BrowserGrantList | ResourceOperation::BrowserGrantRevoke)
}

pub(crate) fn dispatch(
    mux: &Arc<Mux>,
    request: ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    debug_assert!(handles(request.envelope.operation));
    mux.resolve_resource_path(ResourceTarget::Session, &request.selectors)?;
    if request.envelope.operation == ResourceOperation::BrowserGrantList {
        return list(mux, &request, now_ms());
    }
    let operation = request.envelope.operation.wire_name();
    let key = request.envelope.idempotency_key.as_deref().ok_or_else(|| {
        ResourceError::validation_invalid(Some("idempotency_key"), "mutations need a key")
    })?;
    let mut fingerprint_fields = request.fields.clone();
    fingerprint_fields.insert("selectors".into(), json!(request.selectors));
    let fingerprint = ledger::fingerprint(operation, &fingerprint_fields);
    if ledger::seen(mux, key, operation)? {
        return ledger::commit(mux, key, operation, &fingerprint, &Value::Null, &request.actor);
    }
    let value = revoke(mux, &request, now_ms())?;
    ledger::commit(mux, key, operation, &fingerprint, &value, &request.actor)
}

fn field<'a>(request: &'a ParsedResourceRequest, name: &str) -> Option<&'a str> {
    request
        .fields
        .get(name)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn list(
    mux: &Arc<Mux>,
    request: &ParsedResourceRequest,
    now_ms: u64,
) -> Result<Value, ResourceError> {
    let site = field(request, "site");
    let profile = field(request, "profile");
    let failed = |error: anyhow::Error| ResourceError::validation_invalid(None, error.to_string());
    let (grants, site_name) = match (site, profile) {
        (Some(site), profile) => {
            let site = cmux_browser_grants::grant_site(site).map_err(|error| {
                ResourceError::validation_invalid(Some("site"), error.to_string())
            })?;
            let mut grants = read(mux, |registry| registry.list_browser_grants_by_site(&site))
                .map_err(failed)?;
            if let Some(profile) = profile {
                let id = read(mux, |registry| registry.resolve_browser_profile_id(profile))
                    .map_err(|error| {
                        ResourceError::validation_invalid(Some("profile"), error.to_string())
                    })?;
                grants.retain(|grant| grant.profile_id == id);
            }
            (grants, Some(site))
        }
        (None, Some(profile)) => (
            read(mux, |registry| registry.list_browser_grants_by_profile(profile)).map_err(
                |error| ResourceError::validation_invalid(Some("profile"), error.to_string()),
            )?,
            None,
        ),
        (None, None) => {
            return Err(ResourceError::validation_invalid(
                Some("site"),
                "name a site (site scope) or a profile (profile scope)",
            ));
        }
    };
    let mut answer = json!({"grants": live_rows(grants, now_ms)});
    if let Some(site) = site_name {
        answer["site"] = json!(site);
        answer["site_default"] = json!(SITE_DEFAULT);
    }
    Ok(answer)
}

/// The live grants as rows, the one that ends first on top.
pub(crate) fn live_rows(grants: Vec<BrowserGrant>, now_ms: u64) -> Vec<Value> {
    let mut live: Vec<BrowserGrant> =
        grants.into_iter().filter(|grant| grant.live_at(now_ms)).collect();
    live.sort_by(|a, b| a.expires_at.cmp(&b.expires_at).then_with(|| a.id.cmp(&b.id)));
    live.into_iter()
        .map(|grant| {
            json!({
                "id": grant.id,
                "profile_id": grant.profile_id,
                "agent_scope": grant.agent_scope,
                "holder": grant.holder,
                "site": grant.site,
                "tier": grant.tier,
                // `decimal` on the wire (uint64 as a decimal string, resource-operations-v2).
                "expires_at": grant.expires_at.to_string(),
                "expires_in_ms": grant.expires_at.saturating_sub(now_ms).to_string(),
                "granted_via": grant.granted_via,
            })
        })
        .collect()
}

fn revoke(
    mux: &Arc<Mux>,
    request: &ParsedResourceRequest,
    now_ms: u64,
) -> Result<Value, ResourceError> {
    let id = field(request, "id")
        .ok_or_else(|| ResourceError::validation_invalid(Some("id"), "name the grant to revoke"))?;
    let (grant, changed) = mux
        .personal_mutation(|registry| registry.revoke_browser_grant(id, now_ms))
        .map_err(|error| ResourceError::validation_invalid(Some("id"), error.to_string()))?;
    Ok(
        json!({"id": grant.id, "site": grant.site, "revoked_at": grant.revoked_at.map(|at| at.to_string()), "changed": changed}),
    )
}

/// A read through the one registry entry point; it changes nothing, so it
/// wakes no reader.
fn read<T>(
    mux: &Arc<Mux>,
    read: impl FnOnce(&mut crate::workspace_registry::WorkspaceRegistry) -> anyhow::Result<T>,
) -> anyhow::Result<T> {
    mux.personal_mutation(|registry| Ok((read(registry)?, false))).map(|(value, _)| value)
}

fn now_ms() -> u64 {
    u64::try_from(crate::history_ops::now_ms()).unwrap_or(0)
}

#[cfg(test)]
#[path = "browser_grant_ops_tests.rs"]
mod tests;
