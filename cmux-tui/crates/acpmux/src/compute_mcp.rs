//! The compute contract as MCP tools: `compute_create`, `compute_list`, `compute_exec`,
//! `compute_destroy`, `compute_status`, each checked against the caller's grant by
//! `cmux-compute-contract` before anything runs.
//!
//! cmuxterm-hq RFD draft `portable-agents-mcp-compute`, step 1 (Leo, 2026-12-04: "additional work
//! with mcps and remote work"). The caller and its grant come from how this server was started
//! (its own authentication), never from tool arguments; an argument that looks like a credential
//! is refused by the contract. A write names an `idempotency_key`; the receipt is saved before the
//! answer, so a retry after a crash answers the first time.
//!
//! The executor is the contract's fake one: this module is not in [`crate::tools_mcp::SERVERS`]
//! and no agent is offered it. The VM API executor (step 2) replaces the fake behind the same
//! [`Executor`] trait, and registering the server is that step's decision.

use std::path::Path;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use cmux_compute_contract::fake::FakeExecutor;
use cmux_compute_contract::{Call, Caller, Executor, Grant, Refusal, Service, parse_call};
use serde_json::{Value, json};

pub const SERVER_NAME: &str = "cmux-compute";

/// Tool name, the contract operation it runs, whether it writes.
const TOOLS: [(&str, &str, bool); 5] = [
    ("compute_create", "create", true),
    ("compute_list", "list", false),
    ("compute_exec", "exec", true),
    ("compute_destroy", "release", true),
    ("compute_status", "status", false),
];

/// One caller's compute tools over one service.
pub struct ComputeMcp<E: Executor + Send> {
    service: Mutex<Service<E>>,
    caller: Caller,
}

impl ComputeMcp<FakeExecutor> {
    /// A server on the fake executor with `grant`, receipts kept at `ledger`. The caller is the
    /// grant's own principal, tenant, workspace and epoch.
    pub fn fake(ledger: &Path, grant: Grant) -> std::io::Result<Self> {
        let caller = Caller {
            principal: grant.principal.clone(),
            tenant: grant.tenant.clone(),
            grant_id: grant.grant_id.clone(),
            workspace: grant.workspace.clone(),
            epoch: grant.epoch,
        };
        let mut service = Service::open(FakeExecutor::default(), ledger)?;
        service.set_grant(grant);
        Ok(Self::new(service, caller))
    }
}

impl<E: Executor + Send> ComputeMcp<E> {
    pub fn new(service: Service<E>, caller: Caller) -> Self {
        Self { service: Mutex::new(service), caller }
    }

    /// `tools/list`.
    pub fn tools() -> Value {
        let key = json!({"type": "string", "description": "Names this change; a retry with the same key answers the first time and never makes a second computer or job."});
        let compute = json!({"type": "string", "description": "A compute id from compute_create or compute_list."});
        let tool = |name: &str, desc: &str, props: Value, required: &[&str]| {
            json!({"name": name, "description": desc,
                "inputSchema": {"type": "object", "properties": props, "required": required,
                    "additionalProperties": false}})
        };
        json!([
            tool(
                "compute_create",
                "Make a computer for a repo in your grant. Reserves vcpu x minutes of budget.",
                json!({"repo": {"type": "string", "description": "owner/name, in your grant's scope"},
                    "vcpu": {"type": "integer", "minimum": 1}, "minutes": {"type": "integer", "minimum": 1},
                    "retain": {"type": "boolean", "description": "Keep its data when the grant lapses."},
                    "idempotency_key": key}),
                &["repo", "vcpu", "minutes", "idempotency_key"]
            ),
            tool(
                "compute_list",
                "List the computers of your grant and the budget left.",
                json!({}),
                &[]
            ),
            tool(
                "compute_exec",
                "Run a command on a computer; returns a job id.",
                json!({"compute": compute, "argv": {"type": "array", "items": {"type": "string"}, "minItems": 1},
                    "idempotency_key": key}),
                &["compute", "argv", "idempotency_key"]
            ),
            tool(
                "compute_destroy",
                "Release a computer.",
                json!({"compute": compute, "idempotency_key": key}),
                &["compute", "idempotency_key"]
            ),
            tool(
                "compute_status",
                "A computer and its jobs.",
                json!({"compute": compute}),
                &["compute"]
            ),
        ])
    }

    /// `tools/call` at the current time.
    pub fn call(&self, name: &str, args: &Value) -> Value {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
        self.call_at(name, args, now)
    }

    /// `tools/call` at `now_ms`: an MCP tool result, an error one carrying the refusal's code.
    pub fn call_at(&self, name: &str, args: &Value, now_ms: u64) -> Value {
        match self.run(name, args, now_ms) {
            Ok(value) => json!({
                "content": [{"type": "text", "text": value.to_string()}],
                "structuredContent": value,
            }),
            Err(r) => crate::secret_mcp::error_result(format!("{}: {r:?}", r.code())),
        }
    }

    fn run(&self, name: &str, args: &Value, now_ms: u64) -> Result<Value, Refusal> {
        let (_, op, write) = TOOLS
            .iter()
            .find(|(n, ..)| *n == name)
            .ok_or_else(|| Refusal::BadArguments(format!("unknown tool {name}")))?;
        let mut args = match args {
            Value::Object(map) => map.clone(),
            Value::Null => serde_json::Map::new(),
            _ => return Err(Refusal::BadArguments("arguments are not an object".to_owned())),
        };
        let key = match args.remove("idempotency_key") {
            Some(Value::String(k)) => Some(k),
            Some(_) => return Err(Refusal::BadArguments("idempotency_key is a string".to_owned())),
            None => None,
        };
        let mut service = self.service.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if *op == "list" {
            return service.list(&self.caller, now_ms);
        }
        // A key that is not a credential is stripped; a credential anywhere else is refused.
        let key_text = key.as_deref();
        args.insert("op".to_owned(), json!(op));
        let call: Call = parse_call(&Value::Object(args))?;
        debug_assert_eq!(call.is_read(), !*write);
        service.call(&self.caller, &call, key_text, now_ms)
    }

    /// Destroy the computers of lapsed or revoked grants (teardown on expiry).
    pub fn sweep(&self, now_ms: u64) -> Vec<String> {
        self.service.lock().unwrap_or_else(std::sync::PoisonError::into_inner).sweep(now_ms)
    }
}

#[cfg(test)]
#[path = "compute_mcp_tests.rs"]
mod tests;
