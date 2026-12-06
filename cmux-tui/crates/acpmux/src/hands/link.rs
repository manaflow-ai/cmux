//! The asking side of a remote hands call: one `hands.*` action on another of the person's
//! machines, over the hub carrier's machine-call service (`machine_call_service.rs`), which that
//! machine's daemon answers in-process under its own grant and policy (`hands/target.rs`).
//!
//! [`call`] is the one entry point, the same from anywhere in this binary:
//!
//! - In the daemon (the hands MCP, `hands/mcp.rs`, once [`install`] ran at carrier start-up),
//!   it opens one stream on the target's kept carrier circuit and waits for the answer: no
//!   process and no socket hop per call.
//! - Elsewhere (a CLI such as `acpmux run-on`), it sends `_acpmux/hands_call` to this machine's
//!   daemon over its unix socket, which does the above (`server/machine_files_relay.rs`).
//!
//! Each call has its own stream: the wire's request id is per stream, so concurrent calls never
//! share one, and calls are numbered here for the log. A call ends at its `bound`; dropping the
//! call (cancel, or the bound) ends its stream, and the target stops the run with it (it drops the
//! run, and a command's process group is killed). A link that is down fails the call with the
//! carrier's reason; nothing ever runs here instead.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock, Weak};
use std::time::{Duration, Instant};

use anyhow::{Result, anyhow};
use serde_json::{Value, json};

use crate::hub::Hub;
use crate::rpc::RpcError;

/// The local socket method a CLI sends a call with (`server/machine_files_relay.rs` answers).
pub const METHOD: &str = "_acpmux/hands_call";
/// The longest bound a call may have: the longest command a target runs (ten minutes), and the
/// way there and back.
pub const MAX_BOUND: Duration = Duration::from_secs(630);
/// The bound of a call that names none, through the socket.
pub const DEFAULT_BOUND: Duration = Duration::from_secs(130);
/// What a `hands.bash` with no `timeout_ms` of its own may leave of the bound for the way.
const WAY: Duration = Duration::from_secs(5);

static HUB: OnceLock<Weak<Hub>> = OnceLock::new();
static CALLS: AtomicU64 = AtomicU64::new(1);

/// Lets [`call`] in this process reach the carrier directly: the daemon calls this once its hub
/// carrier is set up.
pub fn install(hub: &Arc<Hub>) {
    let _ = HUB.set(Arc::downgrade(hub));
}

fn refused(code: &str, message: impl Into<String>) -> RpcError {
    RpcError::invalid_params(message).with_data(json!({"code": code}))
}

/// `params` with a command's own timeout inside `bound`: a `hands.bash` that names none runs at
/// most the bound less the way, and one that names a longer one is cut to that too.
pub fn bounded_params(action: &str, mut params: Value, bound: Duration) -> Value {
    if action == "hands.bash" {
        if let Some(map) = params.as_object_mut() {
            let most = bound.saturating_sub(WAY).max(Duration::from_secs(1)).as_millis() as u64;
            let asked = map.get("timeout_ms").and_then(Value::as_u64).unwrap_or(most);
            map.insert("timeout_ms".into(), json!(asked.min(most)));
        }
    }
    params
}

/// The socket request for one call (`_acpmux/hands_call`).
pub fn socket_request(machine: &str, action: &str, params: Value, bound: Duration) -> Value {
    json!({
        "machine": machine,
        "action": action,
        "params": params,
        "bound_ms": bound.as_millis() as u64,
    })
}

/// One `hands.*` action on `machine` (its name in the hub's book, or its id): the target's answer,
/// or why there is none (its refusal and code, the link down, or no answer within `bound`).
pub async fn call(machine: &str, action: &str, params: Value, bound: Duration) -> Result<Value> {
    if crate::hands::target::files_action(action).is_none() {
        return Err(anyhow!("unknown hands action {action:?}"));
    }
    let bound = bound.min(MAX_BOUND);
    let params = bounded_params(action, params, bound);
    let id = CALLS.fetch_add(1, Ordering::Relaxed);
    let started = Instant::now();
    let answer = match HUB.get().and_then(Weak::upgrade) {
        Some(hub) => far(&hub, machine, action, params, bound).await.map_err(|e| described(&e)),
        None => {
            let ask = async {
                let client = crate::daemon::connect(true).await?;
                client.request(METHOD, socket_request(machine, action, params, bound)).await
            };
            match tokio::time::timeout(bound + WAY, ask).await {
                Ok(answer) => answer,
                Err(_) => Err(anyhow!("{machine}: no answer within {}s", bound.as_secs())),
            }
        }
    };
    tracing::debug!(
        id,
        machine,
        action,
        ms = started.elapsed().as_millis() as u64,
        ok = answer.is_ok(),
        "hands call"
    );
    answer
}

/// An error as the caller reads it: the message, and the target's reason code when it gave one.
fn described(e: &RpcError) -> anyhow::Error {
    match e.data.as_ref().and_then(|d| d.get("code")).and_then(Value::as_str) {
        Some(code) => anyhow!("{} ({code})", e.message),
        None => anyhow!("{}", e.message),
    }
}

/// One call over this daemon's carrier, waited for at most `bound`. A target whose acpmux is
/// older than hands calls says so.
#[cfg(feature = "hub-carrier")]
pub(crate) async fn far(
    hub: &Hub,
    machine: &str,
    action: &str,
    params: Value,
    bound: Duration,
) -> Result<Value, RpcError> {
    use crate::machine_call_service::{HANDS_CALL, machine_key, request};
    let Some(key) = machine_key(&hub.mesh_book_machines(), machine) else {
        return Err(refused(
            "unknown_machine",
            format!("no signed-in machine named {machine:?}; `cmux machines` lists them"),
        ));
    };
    let params = json!({"action": action, "params": params});
    request(hub, &key, HANDS_CALL, params, bound.min(MAX_BOUND)).await.map_err(|e| {
        if e.code == -32601 {
            refused(
                "target_outdated",
                format!(
                    "{machine}'s acpmux does not take hands calls yet; it updates on its own \
                     within the hour"
                ),
            )
        } else {
            e
        }
    })
}

#[cfg(not(feature = "hub-carrier"))]
pub(crate) async fn far(
    _hub: &Hub,
    _machine: &str,
    _action: &str,
    _params: Value,
    _bound: Duration,
) -> Result<Value, RpcError> {
    Err(refused("carrier.off", "this acpmux was built without the hub carrier"))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "link_tests.rs"]
mod tests;
