//! Stubbed `cloud.*` operations (Cloud VM crates removed).

use super::{MessageWriter, Mux, ResourceError, ResourceOperation, send_resource_response};
use crate::resource_router::ParsedResourceRequest;
use std::sync::Arc;

use ResourceOperation as Op;

pub(super) const CAPABILITY: &str = "cloud-api-v1";

pub(super) const fn handles(operation: ResourceOperation) -> bool {
    matches!(
        operation,
        Op::CloudVmScpEndpoint
            | Op::CloudVmTunnelEnroll
            | Op::CloudVmTunnelRevoke
            | Op::CloudVmTunnelAttach
            | Op::CloudVmTunnelDetach
            | Op::CloudVmTunnelRotateKey
            | Op::CloudVmFirewallList
            | Op::CloudVmFirewallGet
            | Op::CloudVmFirewallCreate
            | Op::CloudVmFirewallDelete
            | Op::CloudVmNetworks
            | Op::CloudVmDomains
            | Op::CloudVmPublications
            | Op::CloudVmProvisionApi
            | Op::CloudVmPublicationApiKeys
            | Op::CloudVmRevokePublicationApiKey
            | Op::CloudVmAgentKeyCreate
            | Op::CloudRunsCreate
            | Op::CloudRunsStart
            | Op::CloudRunsWait
            | Op::CloudRunsCancel
            | Op::CloudRunsSandbox
            | Op::CloudOwnerAcpmuxPersonHolds
            | Op::CloudOwnerAcpmuxKeyedStart
            | Op::CloudOwnerForkRun
            | Op::CloudOwnerHandoffWait
            | Op::CloudOwnerHandoffs
            | Op::CloudOwnerHandoffOpen
            | Op::CloudOwnerHandoffBeginTurn
            | Op::CloudOwnerHarnessLoginCopy
            | Op::CloudOwnerGithubApp
            | Op::CloudOwnerGithubRepos
            | Op::CloudOwnerGithubConnect
            | Op::CloudOwnerOp
            | Op::CloudOwnerGithubComplete
            | Op::CloudOwnerGithubList
            | Op::CloudOwnerGithubCloneToken
            | Op::CloudOwnerSlack
            | Op::CloudOwnerSlackAwake
            | Op::CloudOwnerTurnCheckpoint
            | Op::CloudOwnerTurnRewind
            | Op::CloudOwnerTurns
            | Op::CloudPreviewsRefresh
            | Op::CloudPreviewsCreateLink
            | Op::CloudPreviewsRevokeLink
            | Op::CloudArtifactsRead
            | Op::CloudMachineIo
            | Op::CloudMachineChatAccess
            | Op::CloudMachineShareChat
            | Op::CloudMachineChiefStart
            | Op::CloudMachineChiefResize
            | Op::CloudMachineSetupDesktop
            | Op::CloudMachineFork
    )
}

pub(super) fn handle(
    mux: &Arc<Mux>,
    client: u64,
    request: ParsedResourceRequest,
    writer: &MessageWriter,
) -> bool {
    let id = request.envelope.id.clone();
    let operation = request.envelope.operation;
    if let Err(error) = super::resource_trust::trusted_local_resource_client(mux, client, operation)
    {
        return send_resource_response(writer, id, operation, Err(error));
    }
    let error = ResourceError::operation_failed(
        operation.wire_name(),
        "unsupported",
        serde_json::json!({"reason": "cloud API is not enabled"}),
    );
    send_resource_response(writer, id, operation, Err(error))
}

#[cfg(unix)]
#[allow(dead_code)]
pub(super) fn learn_team_policy(
    mux: &Arc<Mux>,
    args: &serde_json::Map<String, serde_json::Value>,
    answer: &serde_json::Value,
) -> bool {
    let schema = cmux_config::Schema::embedded();
    let Some(layer) = cmux_config::TeamPolicyLayer::from_owner_op(args, answer, schema) else {
        return false;
    };
    mux.settings_apply(cmux_config::Op::TeamPolicySet { layer }).is_ok()
}

#[cfg(unix)]
#[allow(dead_code)]
pub(super) const TEAM_POLICY_EVERY_SECS: u64 = 15 * 60;

#[cfg(unix)]
#[allow(dead_code)]
pub(super) fn team_policy_due(clock: &std::sync::atomic::AtomicU64, now: u64) -> bool {
    use std::sync::atomic::Ordering;
    clock
        .fetch_update(Ordering::AcqRel, Ordering::Acquire, |last| {
            (last == 0 || now.saturating_sub(last) >= TEAM_POLICY_EVERY_SECS).then_some(now.max(1))
        })
        .is_ok()
}

#[cfg(unix)]
#[allow(dead_code)]
pub(super) fn is_install_token(token: &str) -> bool {
    use base64::Engine as _;
    let mut parts = token.split('.');
    let (Some(_), Some(payload), Some(_), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return false;
    };
    base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload.trim_end_matches('='))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .and_then(|claims| claims.get("inst").and_then(|inst| inst.as_str()).map(str::len))
        .is_some_and(|len| len > 0)
}

#[cfg(unix)]
#[allow(dead_code)]
pub(super) fn team_policy_read_args(
    client_version: Option<&serde_json::Value>,
) -> serde_json::Map<String, serde_json::Value> {
    let mut args = serde_json::Map::new();
    args.insert("route".into(), "read".into());
    args.insert("body".into(), serde_json::json!({"op": "team.device.policy", "params": {}}));
    if let Some(version) = client_version {
        args.insert("client_version".into(), version.clone());
    }
    args
}
