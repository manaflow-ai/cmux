//! The compute contract an agent calls through MCP: create a computer, run a job on it, read its
//! output in bounded pages, cancel the job, release the computer.
//!
//! cmuxterm-hq RFD draft `docs/rfd/drafts/portable-agents-mcp-compute.md` (Leo, 2026-12-04: "I want
//! you to move out."), first slice: "fake executor MCP authorization, budgeted
//! provision/job/cancel/release, durable receipts; then existing VM API and GitHub App, actual
//! external MCP client dogfood."
//!
//! Every call is checked against its grant (principal, tenant, repo scope, workspace, placement
//! epoch, budget, expiry, revocation) before anything runs. A call that changes something names an
//! idempotency key; its receipt is written and synced before the answer, so a retry after a crash
//! gets the first answer and never a second computer. The executor is a trait: [`fake`] is the
//! in-memory one the acceptance tests drive; the VM API adapter is the next slice. No call
//! carries a credential: a bearer token, API key or cookie anywhere in the arguments is refused.

pub mod fake;
pub mod ledger;
pub mod scope;
pub mod service;

use serde::{Deserialize, Serialize};
use serde_json::Value;

pub use service::{Executor, JobState, Service};

/// Largest output page one call returns, whatever `limit` asks.
pub const MAX_OUTPUT_PAGE: usize = 64 * 1024;

/// What cmux lets one principal do with compute: the third authority, beside the model provider
/// (inference) and the GitHub App (repos).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Grant {
    pub grant_id: String,
    pub principal: String,
    pub tenant: String,
    /// `owner/name` repos a computer made under this grant may be for.
    pub repos: Vec<String>,
    pub workspace: String,
    /// The placement epoch; a move's commit bumps it, so a writer from before the move is refused.
    pub epoch: u64,
    /// vCPU-minutes this grant may spend.
    pub budget: u64,
    pub expires_at_ms: u64,
    pub revoked: bool,
}

/// Who is calling, as the MCP server's own auth established it (never from tool arguments).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Caller {
    pub principal: String,
    pub tenant: String,
    pub grant_id: String,
    pub workspace: String,
    pub epoch: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Call {
    Create {
        repo: String,
        vcpu: u32,
        minutes: u32,
        #[serde(default)]
        retain: bool,
    },
    Exec {
        compute: String,
        argv: Vec<String>,
    },
    Cancel {
        job: String,
    },
    Release {
        compute: String,
    },
    Status {
        compute: String,
    },
    Output {
        job: String,
        #[serde(default)]
        cursor: u64,
        #[serde(default)]
        limit: Option<u32>,
    },
}

impl Call {
    /// Reads change nothing, need no idempotency key and are allowed from a stale epoch.
    pub fn is_read(&self) -> bool {
        matches!(self, Self::Status { .. } | Self::Output { .. })
    }
}

/// Why a call was refused. `code()` is the stable string an MCP tool result carries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Refusal {
    UnknownGrant,
    WrongPrincipal,
    CrossTenant,
    WrongWorkspace,
    GrantExpired,
    GrantRevoked,
    StaleEpoch { current: u64 },
    RepoOutOfScope(String),
    OverBudget { left: u64, asked: u64 },
    NeedsIdempotencyKey,
    IdempotencyConflict,
    CredentialInArguments(String),
    BadArguments(String),
    UnknownCompute,
    UnknownJob,
    Released,
    Executor(String),
    Ledger(String),
}

impl Refusal {
    pub fn code(&self) -> &'static str {
        match self {
            Self::UnknownGrant => "grant.unknown",
            Self::WrongPrincipal => "grant.wrong_principal",
            Self::CrossTenant => "grant.cross_tenant",
            Self::WrongWorkspace => "grant.wrong_workspace",
            Self::GrantExpired => "grant.expired",
            Self::GrantRevoked => "grant.revoked",
            Self::StaleEpoch { .. } => "placement.stale_epoch",
            Self::RepoOutOfScope(_) => "grant.repo_out_of_scope",
            Self::OverBudget { .. } => "budget.exceeded",
            Self::NeedsIdempotencyKey => "call.needs_idempotency_key",
            Self::IdempotencyConflict => "call.idempotency_conflict",
            Self::CredentialInArguments(_) => "call.credential_in_arguments",
            Self::BadArguments(_) => "call.bad_arguments",
            Self::UnknownCompute => "compute.unknown",
            Self::UnknownJob => "job.unknown",
            Self::Released => "compute.released",
            Self::Executor(_) => "executor.failed",
            Self::Ledger(_) => "ledger.failed",
        }
    }
}

/// Check a caller against a grant at `now_ms`. Reads pass a stale epoch; writes do not.
pub fn authorize(grant: &Grant, caller: &Caller, write: bool, now_ms: u64) -> Result<(), Refusal> {
    if caller.tenant != grant.tenant {
        return Err(Refusal::CrossTenant);
    }
    if caller.principal != grant.principal {
        return Err(Refusal::WrongPrincipal);
    }
    if caller.workspace != grant.workspace {
        return Err(Refusal::WrongWorkspace);
    }
    if grant.revoked {
        return Err(Refusal::GrantRevoked);
    }
    if now_ms >= grant.expires_at_ms {
        return Err(Refusal::GrantExpired);
    }
    if write && caller.epoch != grant.epoch {
        return Err(Refusal::StaleEpoch { current: grant.epoch });
    }
    Ok(())
}

/// Parse a tool call's arguments, refusing any credential-shaped key at any depth first, so a
/// bearer token is never passed through to an executor or written to a receipt.
pub fn parse_call(args: &Value) -> Result<Call, Refusal> {
    if let Some(key) = credential_key(args) {
        return Err(Refusal::CredentialInArguments(key));
    }
    serde_json::from_value(args.clone()).map_err(|e| Refusal::BadArguments(e.to_string()))
}

fn credential_key(value: &Value) -> Option<String> {
    const WORDS: &[&str] =
        &["authorization", "bearer", "token", "api_key", "apikey", "cookie", "password", "secret"];
    match value {
        Value::Object(map) => map.iter().find_map(|(key, v)| {
            let lower = key.to_ascii_lowercase();
            if WORDS.iter().any(|w| lower.contains(w)) {
                Some(key.clone())
            } else {
                credential_key(v)
            }
        }),
        Value::Array(items) => items.iter().find_map(credential_key),
        Value::String(s) => {
            let lower = s.trim_start().to_ascii_lowercase();
            lower.starts_with("bearer ").then(|| "a Bearer value".to_owned())
        }
        _ => None,
    }
}

/// The durable operation id of a write: the same principal, grant and idempotency key always name
/// the same operation, so an executor that keys its effects by it never acts twice.
pub fn op_id(principal: &str, grant_id: &str, key: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for part in [principal, grant_id, key] {
        for byte in part.bytes().chain([0u8]) {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    format!("op_{hash:016x}")
}
