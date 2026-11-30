//! Typed op errors. Codes are `cmux.cloud.<reason>`; `message` is display
//! text. A backend error keeps its `cmux.wire/1` code in `upstream_code`
//! and its `details` (for example `{limit, used}` of a quota).

use super::control_plane::WireError;
use serde::Serialize;
use serde_json::Value;

/// Every error code the server answers.
pub mod codes {
    pub const AUTH_REQUIRED: &str = "cmux.cloud.auth_required";
    pub const FORBIDDEN: &str = "cmux.cloud.forbidden";
    pub const NOT_FOUND: &str = "cmux.cloud.not_found";
    pub const CONFLICT: &str = "cmux.cloud.conflict";
    /// `cloud.plan.required`: the op needs a paid plan.
    pub const PLAN_REQUIRED: &str = "cmux.cloud.plan_required";
    /// `cloud.quota.exceeded`: `details` carries `{limit, used}`.
    pub const QUOTA_EXCEEDED: &str = "cmux.cloud.quota_exceeded";
    /// `cloud.quota.vm_limit` (cmux-platform#1192): the team holds its provider's VM limit, paused
    /// machines included; `details` carries `{limit, team_vms, orphans, oldest_vm_age_s}`. Final
    /// until a machine is deleted.
    pub const VM_LIMIT: &str = "cmux.cloud.vm_limit";
    /// `cloud.size.locked`: the size needs another plan.
    pub const SIZE_LOCKED: &str = "cmux.cloud.size_locked";
    /// `cloud.spend_cap.reached`: the team reached its spending cap; `details`
    /// carries `{spent_usd, cap_usd, period_end, pause_at}`. An admin raises it.
    pub const SPEND_CAP_REACHED: &str = "cmux.cloud.spend_cap_reached";
    /// `cloud.member_budget.reached`: the member spent their monthly budget;
    /// `details` carries `{spent_usd, limit_usd}`. An admin raises it.
    pub const MEMBER_BUDGET_REACHED: &str = "cmux.cloud.member_budget_reached";
    /// `cloud.provider.unavailable` (retryable).
    pub const PROVIDER_UNAVAILABLE: &str = "cmux.cloud.provider_unavailable";
    /// `cloud.machine.not_bound`: still provisioning, no host yet.
    pub const NOT_BOUND: &str = "cmux.cloud.not_bound";
    /// `cloud.machine.paused`.
    pub const MACHINE_PAUSED: &str = "cmux.cloud.machine_paused";
    /// `cloud.allotment.off`: team allotments are off in this deployment.
    pub const ALLOTMENT_OFF: &str = "cmux.cloud.allotment_off";
    /// `cloud.billing.off`: payments are not open for this deployment.
    pub const BILLING_OFF: &str = "cmux.cloud.billing_off";
    /// `cloud.migration.unavailable`.
    pub const MIGRATION_UNAVAILABLE: &str = "cmux.cloud.migration_unavailable";
    /// `cloud.machine.not_classic`.
    pub const NOT_CLASSIC: &str = "cmux.cloud.not_classic";
    /// `cloud.upgrade.failed`: the classic machine still works.
    pub const UPGRADE_FAILED: &str = "cmux.cloud.upgrade_failed";
    /// `cloud.machine.not_running`: the op needs a running machine.
    pub const NOT_RUNNING: &str = "cmux.cloud.not_running";
    /// `cloud.machine.not_paused`: start needs a paused machine.
    pub const NOT_PAUSED: &str = "cmux.cloud.not_paused";
    /// `cloud.machine.busy`: another change of the machine runs; retry
    /// after it ends.
    pub const MACHINE_BUSY: &str = "cmux.cloud.machine_busy";
    /// `cloud.size.grow_only`: a resize only grows.
    pub const SIZE_GROW_ONLY: &str = "cmux.cloud.size_grow_only";
    /// `cloud.surge.unavailable`: the team's Cloud provider takes no surge
    /// (not enabled for the team, or the provider has no burst path).
    pub const SURGE_UNAVAILABLE: &str = "cmux.cloud.surge_unavailable";
    /// `cloud.surge.capacity`: the provider has no room for the burst now.
    pub const SURGE_CAPACITY: &str = "cmux.cloud.surge_capacity";
    /// `cloud.link.install_refused`: this install kind may not mint link
    /// tokens (only the cli, Mac and iOS installs may).
    pub const LINK_INSTALL_REFUSED: &str = "cmux.cloud.link_install_refused";
    /// `mutation.indeterminate`: the backend cannot tell whether the call
    /// acted. Retry with the SAME key; never make a new one.
    pub const INDETERMINATE: &str = "cmux.cloud.indeterminate";
    /// `cloud.no_snapshot_configured`: no machine image is configured for
    /// this deployment yet, so create and restore cannot run.
    pub const NO_SNAPSHOT_CONFIGURED: &str = "cmux.cloud.no_snapshot_configured";
    /// `cloud.rate_limited`: the team's create or delete budget is spent.
    pub const RATE_LIMITED: &str = "cmux.cloud.rate_limited";
    /// `approval.pending`: an install's money or destructive op waits for
    /// the person's approval in the feed; `details.request` names it. Retry
    /// with the SAME key after the approval.
    pub const APPROVAL_PENDING: &str = "cmux.cloud.approval_pending";
    /// `approval.denied`: the person denied the request.
    pub const APPROVAL_DENIED: &str = "cmux.cloud.approval_denied";
    /// `approval.expired`: no answer in time; ask again with a new key.
    pub const APPROVAL_EXPIRED: &str = "cmux.cloud.approval_expired";
    /// `approval.too_many_pending`: too many requests wait (retryable).
    pub const APPROVAL_TOO_MANY_PENDING: &str = "cmux.cloud.approval_too_many_pending";
    /// `cloud.environment.invalid`: the repo, script or variables were refused (`details.field`).
    pub const ENVIRONMENT_INVALID: &str = "cmux.cloud.environment_invalid";
    /// `cloud.environment.busy`: a build of the environment is still running.
    pub const ENVIRONMENT_BUSY: &str = "cmux.cloud.environment_busy";
    /// `cloud.environment.secrets_unavailable`: secret variables wait for the hosted vault.
    pub const SECRETS_UNAVAILABLE: &str = "cmux.cloud.secrets_unavailable";
    pub const UNSUPPORTED: &str = "cmux.cloud.unsupported";
    pub const UPSTREAM: &str = "cmux.cloud.upstream_error";
    pub const BAD_RESPONSE: &str = "cmux.cloud.bad_response";
    pub const INVALID_ARGS: &str = "cmux.cloud.invalid_args";
    pub const UNKNOWN_OP: &str = "cmux.cloud.unknown_op";
    pub const ORIGIN_REFUSED: &str = "cmux.cloud.origin_refused";
    pub const IDEMPOTENCY_KEY_REQUIRED: &str = "cmux.cloud.idempotency_key_required";
    pub const IDEMPOTENCY_KEY_FORBIDDEN: &str = "cmux.cloud.idempotency_key_forbidden";
    pub const IDEMPOTENCY_CONFLICT: &str = "cmux.cloud.idempotency_conflict";
    pub const RELAY_UNAVAILABLE: &str = "cmux.cloud.relay_unavailable";
    /// An op line arrived while a relay call waited and the queue of
    /// waiting lines was full (`api::RELAY_QUEUE_LINES`): retry it.
    pub const RELAY_BUSY: &str = "cmux.cloud.relay_busy";
    /// The backend answered an error code its op does not declare
    /// (`upstream_code` keeps it): a protocol break, never guessed at.
    pub const PROTOCOL_ERROR: &str = "cmux.cloud.protocol_error";
}

/// `cmux.wire/1` codes and the server code each maps to. Any other code is
/// `upstream_error` with the wire code kept in `upstream_code`.
const WIRE_CODES: &[(&str, &str)] = &[
    ("auth.unauthenticated", codes::AUTH_REQUIRED),
    ("auth.forbidden", codes::FORBIDDEN),
    ("auth.sso_required", codes::FORBIDDEN),
    ("client.too_old", codes::FORBIDDEN),
    ("policy.denied", codes::FORBIDDEN),
    ("validation.invalid", codes::INVALID_ARGS),
    ("selector.not_found", codes::NOT_FOUND),
    ("cloud.machine.not_found", codes::NOT_FOUND),
    ("cloud.snapshot.not_found", codes::NOT_FOUND),
    ("cloud.environment.not_found", codes::NOT_FOUND),
    ("cloud.environment.invalid", codes::ENVIRONMENT_INVALID),
    ("cloud.environment.busy", codes::ENVIRONMENT_BUSY),
    ("cloud.environment.secrets_unavailable", codes::SECRETS_UNAVAILABLE),
    ("idempotency.conflict", codes::IDEMPOTENCY_CONFLICT),
    ("revision.conflict", codes::CONFLICT),
    ("mutation.indeterminate", codes::INDETERMINATE),
    // The relay gave up waiting; the create may still have acted: retry with the same key.
    ("owner.timed_out", codes::INDETERMINATE),
    ("owner.unreachable", codes::UPSTREAM),
    ("cloud.plan.required", codes::PLAN_REQUIRED),
    ("cloud.quota.exceeded", codes::QUOTA_EXCEEDED),
    ("cloud.quota.vm_limit", codes::VM_LIMIT),
    ("cloud.size.locked", codes::SIZE_LOCKED),
    ("cloud.spend_cap.reached", codes::SPEND_CAP_REACHED),
    ("cloud.member_budget.reached", codes::MEMBER_BUDGET_REACHED),
    ("cloud.provider.unavailable", codes::PROVIDER_UNAVAILABLE),
    ("cloud.machine.not_bound", codes::NOT_BOUND),
    ("cloud.machine.paused", codes::MACHINE_PAUSED),
    ("cloud.allotment.off", codes::ALLOTMENT_OFF),
    ("cloud.migration.unavailable", codes::MIGRATION_UNAVAILABLE),
    ("cloud.billing.off", codes::BILLING_OFF),
    ("cloud.machine.not_classic", codes::NOT_CLASSIC),
    ("cloud.upgrade.failed", codes::UPGRADE_FAILED),
    ("cloud.rate_limited", codes::RATE_LIMITED),
    ("cloud.no_snapshot_configured", codes::NO_SNAPSHOT_CONFIGURED),
    ("cloud.machine.not_running", codes::NOT_RUNNING),
    ("cloud.machine.not_paused", codes::NOT_PAUSED),
    ("cloud.machine.busy", codes::MACHINE_BUSY),
    ("cloud.size.grow_only", codes::SIZE_GROW_ONLY),
    ("cloud.surge.unavailable", codes::SURGE_UNAVAILABLE),
    ("cloud.surge.capacity", codes::SURGE_CAPACITY),
    ("cloud.link.install_refused", codes::LINK_INSTALL_REFUSED),
    ("approval.pending", codes::APPROVAL_PENDING),
    ("approval.denied", codes::APPROVAL_DENIED),
    ("approval.expired", codes::APPROVAL_EXPIRED),
    ("approval.too_many_pending", codes::APPROVAL_TOO_MANY_PENDING),
];

/// A typed op failure.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct CloudError {
    pub code: &'static str,
    pub message: String,
    /// The upstream's own code (a `cmux.wire/1` code, or a daemon `fs.*` code).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub upstream_code: Option<String>,
    /// The backend's `details` (for example `{limit, used}` of a quota).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub details: Option<Value>,
    pub retryable: bool,
    /// The step of a longer op that failed (`start`: a resume's provider
    /// call, crate::ops::start_retry), so a caller can say where it stopped.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step: Option<&'static str>,
}

impl CloudError {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            upstream_code: None,
            details: None,
            retryable: false,
            step: None,
        }
    }

    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new(codes::INVALID_ARGS, message)
    }

    /// Maps a typed `cmux.wire/1` error of backend op `op`. A code `op`
    /// does not declare (`crate::ops::declared_errors`) is
    /// [`codes::PROTOCOL_ERROR`]; an op the table does not know maps as is.
    pub fn from_wire_for(op: &str, error: &WireError) -> Self {
        let declared = crate::ops::declared_errors(op);
        if declared.is_some_and(|d| !d.contains(&error.code.as_str())) {
            return Self {
                upstream_code: Some(error.code.clone()),
                details: error.details.clone(),
                ..Self::new(
                    codes::PROTOCOL_ERROR,
                    format!(
                        "{op} answered {}, which it does not declare: {}",
                        error.code, error.message
                    ),
                )
            };
        }
        Self::from_wire(error)
    }

    /// Maps a typed `cmux.wire/1` error. `mutation.indeterminate` is
    /// retryable here (with the same key), whatever the backend says;
    /// `cloud.provider.unavailable`, `cloud.machine.busy` and
    /// `owner.unreachable` are too.
    pub fn from_wire(error: &WireError) -> Self {
        let code = WIRE_CODES
            .iter()
            .find(|(wire, _)| *wire == error.code)
            .map_or(codes::UPSTREAM, |(_, code)| code);
        let retryable = error.retryable
            || matches!(
                code,
                codes::INDETERMINATE | codes::PROVIDER_UNAVAILABLE | codes::MACHINE_BUSY
            )
            || error.code == "owner.timed_out"
            || error.code == "owner.unreachable";
        Self {
            code,
            message: error.message.clone(),
            upstream_code: Some(error.code.clone()),
            details: error.details.clone(),
            retryable,
            step: None,
        }
    }
}

impl std::fmt::Display for CloudError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // Put the actionable server message first; the stable code is useful
        // for logs and automation but is not a person's next step.
        write!(f, "{} ({})", self.message, self.code)
    }
}

impl std::error::Error for CloudError {}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// The team's spending cap refuses a member's start (cmux-platform
    /// SpendCap.ts): each op that starts a machine declares both codes, which
    /// map to their own server codes with the backend's details kept.
    #[test]
    fn spend_refusals_keep_their_code_and_details() {
        let details =
            json!({ "spent_usd": 503.1, "cap_usd": 500.0, "period_end": 1, "pause_at": null });
        for op in [
            "cloud.machine.create",
            "cloud.machine.start",
            "cloud.snapshot.restore",
            "cloud.environment.build",
            "cloud.environment.boot",
        ] {
            let cap = CloudError::from_wire_for(
                op,
                &WireError {
                    code: "cloud.spend_cap.reached".into(),
                    message: "this team has reached its spending cap; an admin can raise it".into(),
                    details: Some(details.clone()),
                    retryable: false,
                },
            );
            assert_eq!(cap.code, codes::SPEND_CAP_REACHED, "{op}");
            assert_eq!(cap.details.as_ref(), Some(&details), "{op}");
            assert!(!cap.retryable, "{op}");
            let budget = CloudError::from_wire_for(
                op,
                &WireError {
                    code: "cloud.member_budget.reached".into(),
                    message: "you have spent your monthly budget".into(),
                    details: None,
                    retryable: false,
                },
            );
            assert_eq!(budget.code, codes::MEMBER_BUDGET_REACHED, "{op}");
        }
    }

    /// The team's VM limit (cmux-platform#1192) keeps its own code, final, with the held VMs.
    #[test]
    fn the_vm_limit_keeps_its_code_and_details() {
        let details = json!({ "limit": 20, "team_vms": 20, "orphans": 3, "oldest_vm_age_s": 60 });
        let error = CloudError::from_wire(&WireError {
            code: "cloud.quota.vm_limit".into(),
            message: "this team has its limit of 20 machines (paused ones count)".into(),
            details: Some(details.clone()),
            retryable: false,
        });
        assert_eq!(error.code, codes::VM_LIMIT);
        assert_eq!(error.upstream_code.as_deref(), Some("cloud.quota.vm_limit"));
        assert_eq!(error.details.as_ref(), Some(&details));
        assert!(!error.retryable);
        // On the /v1/ops path each op that makes or starts a VM declares it, so it is never a
        // protocol error there.
        for op in [
            "cloud.machine.create",
            "cloud.machine.start",
            "cloud.snapshot.restore",
            "cloud.environment.build",
            "cloud.environment.boot",
        ] {
            let error = CloudError::from_wire_for(
                op,
                &WireError {
                    code: "cloud.quota.vm_limit".into(),
                    message: "this team has its limit of 20 machines (paused ones count)".into(),
                    details: Some(details.clone()),
                    retryable: false,
                },
            );
            assert_eq!(error.code, codes::VM_LIMIT, "{op}");
            assert_eq!(error.details.as_ref(), Some(&details), "{op}");
        }
    }

    /// 2026-11-25: `cmux vm new` failed with "cloud.machine.create answered
    /// cloud.machine.not_found, which it does not declare". A create whose machine is gone
    /// before it answers is a typed not-found now, never a protocol error.
    #[test]
    fn a_create_whose_machine_is_gone_is_a_typed_not_found() {
        let error = CloudError::from_wire_for(
            "cloud.machine.create",
            &WireError {
                code: "cloud.machine.not_found".into(),
                message: "machine vm_57a7e6bc0337b978d609 not found".into(),
                details: None,
                retryable: false,
            },
        );
        assert_eq!(error.code, codes::NOT_FOUND);
        assert!(!error.message.contains("does not declare"), "{}", error.message);
    }

    /// Launch canary lw#15194: the credential relay's own 25 s bound answers `owner.timed_out` on a
    /// create the server was still finishing (67 s on the spare path). It is declared and retryable.
    #[test]
    fn a_relay_timeout_on_create_is_declared_and_retryable() {
        let error = CloudError::from_wire_for(
            "cloud.machine.create",
            &serde_json::from_value(serde_json::json!({
                "code": "owner.timed_out",
                "message": "the credential relay gave up on cloud.machine.create after 25.0 seconds",
                "retryable": true,
            }))
            .expect("a wire error"),
        );
        assert_eq!(error.code, codes::INDETERMINATE);
        assert!(error.retryable);
        assert!(!error.message.contains("does not declare"), "{}", error.message);
    }
}
