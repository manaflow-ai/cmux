//! `credential.verify`, `credential.mint` and `credential.rotate`
//! (plans/cmux-next/identity.md section 2). The connection gate already
//! refused a non-owner for mint and rotate (`server/origin_gate.rs`); every
//! operation here refuses a connection from another machine.

use std::sync::Arc;

use serde_json::{Value, json};

use super::{ParsedResourceRequest, ensure_session_route, optional_string, required_string};
use crate::resource::{ResourceError, ResourceOperation};
use crate::{Actor, Mux};

pub(super) fn dispatch(
    mux: &Arc<Mux>,
    request: ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    ensure_session_route(mux, &request.selectors)?;
    if matches!(request.actor, Actor::Peer { .. } | Actor::Legacy | Actor::Daemon) {
        return Err(crate::request_origin::forbidden(
            "launch credentials are checked on this machine only",
            json!({"derived": "agent", "required": "user", "reason": "credential_not_local"}),
        ));
    }
    match request.envelope.operation {
        ResourceOperation::CredentialVerify => {
            Ok(mux.verify_launch_credential(required_string(&request.fields, "credential")?))
        }
        ResourceOperation::CredentialMint => mint(mux, &request),
        ResourceOperation::CredentialRotate => {
            mux.rotate_launch_keys(request.envelope.idempotency_key.as_deref().unwrap_or_default())
        }
        operation => Err(ResourceError::operation_failed(
            operation.wire_name(),
            "credential router received an operation it does not own",
            json!({}),
        )),
    }
}

/// `credential.mint`: exactly one of `acp_session` (a credential for an
/// acpmux ACP session) and `helper` (a helper app's access and credential,
/// with `pid`, the helper's own process).
fn mint(mux: &Arc<Mux>, request: &ParsedResourceRequest) -> Result<Value, ResourceError> {
    let invalid =
        |field: &str, reason: &str| ResourceError::validation_invalid(Some(field), reason);
    let acp_session = optional_string(&request.fields, "acp_session")?;
    let helper = optional_string(&request.fields, "helper")?;
    let agent = optional_string(&request.fields, "agent")?;
    let access = optional_string(&request.fields, "access")?;
    let name = optional_string(&request.fields, "name")?;
    let pid = match request.fields.get("pid") {
        None => None,
        Some(pid) => Some(
            pid.as_u64()
                .and_then(|pid| u32::try_from(pid).ok())
                .ok_or_else(|| invalid("pid", "pid_is_a_process_id"))?,
        ),
    };
    match (acp_session, helper) {
        (Some(acp_session), None) => {
            if access.is_some() || name.is_some() || pid.is_some() {
                return Err(invalid("helper", "access_and_name_need_helper"));
            }
            mux.mint_acp_session_credential(&acp_session, agent.as_deref())
        }
        (None, Some(helper)) => {
            if agent.is_some() {
                return Err(invalid("agent", "agent_needs_acp_session"));
            }
            let access = match access.as_deref() {
                Some("none") => None,
                Some(level) => Some(
                    crate::launch_credential::HelperAccess::from_wire(level)
                        .ok_or_else(|| invalid("access", "unknown_access"))?,
                ),
                None => return Err(invalid("access", "access_required")),
            };
            mux.grant_helper(&helper, access, name.as_deref(), pid)
        }
        _ => Err(invalid("acp_session", "exactly_one_of_acp_session_and_helper")),
    }
}
