//! The error codes each backend Cloud op declares in its catalog row
//! (`backend/catalog/cloud-operations.json`, owner `cloud:CloudDO`). A
//! backend op answers only these codes (backend answer a1c6283b256 (b));
//! the client maps them and turns any other code into
//! `cmux.cloud.protocol_error`. `tests/manifest.rs` checks this table
//! against the backend catalog.

/// Every read: the Worker's own refusals and gates (SSO, client version),
/// an unreachable owner, and an unknown selector.
const READ: &[&str] = &[
    "auth.forbidden",
    "auth.sso_required",
    "auth.unauthenticated",
    "client.too_old",
    "owner.unreachable",
    "selector.not_found",
    "validation.invalid",
];

/// Every mutation: the shared mutation errors (`op-def.ts` `mutationErrors`),
/// the Worker's gates and an unreachable owner.
const MUTATION: &[&str] = &[
    "auth.forbidden",
    "auth.sso_required",
    "auth.unauthenticated",
    "client.too_old",
    "idempotency.conflict",
    "owner.unreachable",
    "revision.conflict",
    "validation.invalid",
];

/// `cloud.machine.link_token`: a mutation with no key and no revision input.
const LINK_TOKEN: &[&str] = &[
    "auth.forbidden",
    "auth.sso_required",
    "auth.unauthenticated",
    "client.too_old",
    "owner.unreachable",
    "validation.invalid",
];

/// The ops a VM calls about itself (`cloud.vm.*`, a VM install principal):
/// no SSO or client-version gate and no idempotency or revision input.
const VM_SELF: &[&str] = &["auth.forbidden", "auth.unauthenticated", "validation.invalid"];

/// Codes a provider call can add: it may fail for now or be cut off.
const PROVIDER: &[&str] = &["cloud.provider.unavailable", "mutation.indeterminate"];

/// `(op, class base, the op's own codes)`.
const OPS: &[(&str, &[&str], &[&str])] = &[
    ("cloud.machine.list", READ, &[]),
    ("cloud.machine.board", READ, &[]),
    ("cloud.machine.get", READ, &["cloud.machine.not_found"]),
    (
        "cloud.machine.create",
        MUTATION,
        &[
            "cloud.machine.not_found",
            "cloud.no_snapshot_configured",
            "cloud.plan.required",
            "cloud.quota.exceeded",
            "cloud.rate_limited",
            "cloud.size.locked",
            "cloud.snapshot.not_found",
        ],
    ),
    (
        "cloud.machine.place",
        MUTATION,
        &[
            "cloud.environment.not_found",
            "cloud.machine.not_found",
            "cloud.no_snapshot_configured",
            "cloud.plan.required",
            "cloud.quota.exceeded",
            "cloud.rate_limited",
            "cloud.size.locked",
            "cloud.snapshot.not_found",
        ],
    ),
    ("cloud.machine.rename", MUTATION, &["cloud.machine.not_found"]),
    (
        "cloud.machine.start",
        MUTATION,
        &[
            "cloud.machine.not_bound",
            "cloud.machine.not_found",
            "cloud.machine.not_paused",
            "cloud.plan.required",
            "cloud.quota.exceeded",
            "cloud.rate_limited",
        ],
    ),
    (
        "cloud.machine.pause",
        MUTATION,
        &["cloud.machine.not_found", "cloud.machine.not_running", "cloud.rate_limited"],
    ),
    (
        "cloud.machine.resize",
        MUTATION,
        &[
            "cloud.machine.busy",
            "cloud.machine.not_found",
            "cloud.machine.not_running",
            "cloud.plan.required",
            "cloud.rate_limited",
            "cloud.size.grow_only",
            "cloud.size.locked",
        ],
    ),
    ("cloud.machine.delete", MUTATION, &["cloud.machine.not_found", "cloud.rate_limited"]),
    ("cloud.machine.idle_policy.set", MUTATION, &["cloud.machine.not_found"]),
    ("cloud.machine.keep", MUTATION, &["cloud.machine.not_found"]),
    (
        "cloud.machine.archive_delete",
        MUTATION,
        &["cloud.machine.not_found", "cloud.machine.not_paused"],
    ),
    ("cloud.retention.set", MUTATION, &[]),
    ("cloud.machine.connect_info", READ, &["cloud.machine.not_bound", "cloud.machine.not_found"]),
    ("cloud.machine.board", READ, &[]),
    // Only `cmux link` calls it; this server never does (listed so the table
    // is the whole CloudDO catalog).
    (
        "cloud.machine.link_token",
        LINK_TOKEN,
        &[
            "cloud.link.install_refused",
            "cloud.machine.not_bound",
            "cloud.machine.not_found",
            "cloud.machine.paused",
            "cloud.rate_limited",
        ],
    ),
    (
        "cloud.machine.upgrade",
        MUTATION,
        &["cloud.machine.not_classic", "cloud.machine.not_found", "cloud.upgrade.failed"],
    ),
    ("cloud.snapshot.list", READ, &["cloud.machine.not_found"]),
    (
        "cloud.snapshot.create",
        MUTATION,
        &[
            "cloud.machine.not_found",
            "cloud.machine.not_running",
            "cloud.plan.required",
            "cloud.quota.exceeded",
            "cloud.rate_limited",
        ],
    ),
    (
        "cloud.snapshot.restore",
        MUTATION,
        &[
            "cloud.no_snapshot_configured",
            "cloud.plan.required",
            "cloud.quota.exceeded",
            "cloud.rate_limited",
            "cloud.size.locked",
            "cloud.snapshot.not_found",
        ],
    ),
    (
        "cloud.snapshot.delete",
        MUTATION,
        &["cloud.machine.busy", "cloud.rate_limited", "cloud.snapshot.not_found"],
    ),
    // Cloud environments (plans/cmux-next/cloud-environments-DESIGN.md).
    ("cloud.environment.list", READ, &[]),
    (
        "cloud.environment.set",
        MUTATION,
        &["cloud.environment.invalid", "cloud.environment.not_found", "cloud.quota.exceeded"],
    ),
    (
        "cloud.environment.delete",
        MUTATION,
        &["cloud.environment.busy", "cloud.environment.not_found", "cloud.rate_limited"],
    ),
    (
        "cloud.environment.build",
        MUTATION,
        &[
            "cloud.environment.busy",
            "cloud.environment.not_found",
            "cloud.environment.secrets_unavailable",
            "cloud.plan.required",
            "cloud.quota.exceeded",
            "cloud.rate_limited",
        ],
    ),
    (
        "cloud.environment.boot",
        MUTATION,
        &[
            "cloud.environment.not_found",
            "cloud.environment.secrets_unavailable",
            "cloud.no_snapshot_configured",
            "cloud.plan.required",
            "cloud.quota.exceeded",
            "cloud.rate_limited",
            "cloud.size.locked",
            "cloud.snapshot.not_found",
        ],
    ),
    ("cloud.plan.get", READ, &[]),
    ("cloud.allotment.get", READ, &["cloud.allotment.off"]),
    ("cloud.allotment.set", MUTATION, &["cloud.allotment.off"]),
    ("cloud.usage.current", READ, &[]),
    ("cloud.billing.checkout", MUTATION, &["cloud.billing.off"]),
    ("cloud.shell.open", MUTATION, &["cloud.machine.not_found", "cloud.machine.paused"]),
    ("cloud.migration.status", READ, &[]),
    ("cloud.migration.start", MUTATION, &["cloud.migration.unavailable"]),
    // A bounded capacity burst through the team's provider (#49766).
    ("cloud.surge.preview", READ, &[]),
    ("cloud.surge.create", MUTATION, &["cloud.surge.capacity", "cloud.surge.unavailable"]),
    // A VM calls these about itself; this server never does (listed so the
    // table is the whole CloudDO catalog).
    ("cloud.vm.self.get", VM_SELF, &["cloud.machine.not_found", "cloud.rate_limited"]),
    ("cloud.vm.status.report", VM_SELF, &["cloud.machine.not_found", "cloud.rate_limited"]),
    ("cloud.vm.event.emit", VM_SELF, &["cloud.machine.not_found", "cloud.rate_limited"]),
    (
        "cloud.vm.attention.emit",
        VM_SELF,
        &[
            "cloud.machine.not_found",
            "cloud.rate_limited",
            "idempotency.conflict",
            "owner.unreachable",
        ],
    ),
    // `cmux machine request` from the agent on the machine (agent-work-placement RFD 9, 13).
    (
        "cloud.vm.machine.request",
        VM_SELF,
        &["cloud.machine.not_found", "cloud.rate_limited", "validation.invalid"],
    ),
    // `cmux machine keep-warm` from the agent on the machine (RFD 0214 sections 9, 13).
    (
        "cloud.vm.machine.keep_warm",
        VM_SELF,
        &["cloud.machine.not_found", "cloud.rate_limited", "validation.invalid"],
    ),
    // The Native guest receiver (#28947): its network policy read and its
    // lifecycle report, which carries a revision.
    ("cloud.vm.network_policy", VM_SELF, &["cloud.machine.not_found", "cloud.rate_limited"]),
    (
        "cloud.vm.receiver.lifecycle",
        VM_SELF,
        &["cloud.machine.not_found", "cloud.rate_limited", "revision.conflict"],
    ),
];

/// Codes the G8 approval path adds (cx-wb5.65): an install's money or
/// destructive op waits for the person's approval in the feed.
const APPROVAL: &[&str] =
    &["approval.denied", "approval.expired", "approval.pending", "approval.too_many_pending"];

/// Ops the approval gate holds for an install (backend `domains/cloud.ts`
/// `CLOUD_APPROVAL_OPS`).
const APPROVAL_OPS: &[&str] = &[
    "cloud.machine.create",
    "cloud.machine.place",
    "cloud.machine.resize",
    "cloud.machine.delete",
    "cloud.snapshot.create",
    "cloud.snapshot.delete",
    "cloud.snapshot.restore",
    "cloud.environment.delete",
    "cloud.environment.build",
    "cloud.environment.boot",
];

/// Ops whose provider call can fail for now or be cut off.
const PROVIDER_OPS: &[&str] = &[
    "cloud.machine.create",
    "cloud.machine.place",
    "cloud.machine.start",
    "cloud.machine.pause",
    "cloud.machine.resize",
    "cloud.machine.delete",
    "cloud.machine.upgrade",
    "cloud.snapshot.create",
    "cloud.snapshot.restore",
    "cloud.snapshot.delete",
    "cloud.shell.open",
    "cloud.environment.build",
    "cloud.environment.boot",
];

/// Codes the team's spending cap adds (cmux-platform SpendCap.ts): a member's
/// start at the team's cap, or over their own monthly budget.
const SPEND_CAP: &[&str] = &["cloud.member_budget.reached", "cloud.spend_cap.reached"];

/// The provider's VM limit for the team, paused machines included (cmux-platform#1192): any op
/// that makes or starts a VM can meet it, the same ops the spending cap refuses.
const VM_LIMIT: &[&str] = &["cloud.quota.vm_limit"];

/// Ops that start a machine for a member, which the spending cap refuses.
const SPEND_CAP_OPS: &[&str] = &[
    "cloud.machine.create",
    "cloud.machine.place",
    "cloud.machine.start",
    "cloud.snapshot.restore",
    "cloud.environment.build",
    "cloud.environment.boot",
];

/// The backend Cloud ops this table describes, in catalog order.
pub fn backend_ops() -> impl Iterator<Item = &'static str> {
    OPS.iter().map(|(name, _, _)| *name)
}

/// The codes backend op `op` declares, sorted; `None` for an op that is not
/// a backend Cloud op.
pub fn declared_errors(op: &str) -> Option<&'static [&'static str]> {
    static TABLE: std::sync::OnceLock<Vec<(&'static str, Vec<&'static str>)>> =
        std::sync::OnceLock::new();
    let table = TABLE.get_or_init(|| {
        OPS.iter()
            .map(|(name, base, own)| {
                let provider: &[&str] = if PROVIDER_OPS.contains(name) { PROVIDER } else { &[] };
                let approval: &[&str] = if APPROVAL_OPS.contains(name) { APPROVAL } else { &[] };
                let cap: &[&str] = if SPEND_CAP_OPS.contains(name) { SPEND_CAP } else { &[] };
                let vm_limit: &[&str] = if SPEND_CAP_OPS.contains(name) { VM_LIMIT } else { &[] };
                let mut codes: Vec<&'static str> = base
                    .iter()
                    .chain(own.iter())
                    .chain(provider.iter())
                    .chain(approval.iter())
                    .chain(cap.iter())
                    .chain(vm_limit.iter())
                    .copied()
                    .collect();
                codes.sort_unstable();
                codes.dedup();
                (*name, codes)
            })
            .collect()
    });
    table.iter().find(|(name, _)| *name == op).map(|(_, codes)| codes.as_slice())
}
