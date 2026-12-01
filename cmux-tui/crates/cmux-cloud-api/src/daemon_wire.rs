//! One `cmux cloud api` request as the daemon's `cmux.protocol/2` operation `cloud.<call>`
//! (cmux-tui-core `server/cloud_api.rs`), and the daemon's reply as the answer line: the
//! translation the `cmux` CLI (`cli/cloud_api.rs`) and the macOS app (cmux-app-ffi
//! `cloud_api.rs`, over its long-lived control connection) share, so the app sends its Cloud
//! calls on the connection it already holds instead of starting a `cmux` child per call.
//!
//! No I/O: [`envelope`] turns the request bytes (`cmux cloud api`'s stdin) into the operation,
//! its params and, for a mutation, a fresh idempotency key; [`answer`] turns the daemon's
//! `result` or `error` into the same line the CLI prints, credentials scrubbed.

use base64::Engine as _;
use serde_json::{Map, Value, json};
use zeroize::Zeroizing;

use crate::{CALLS, Failure, Request, answer_line, parse, scrub};

/// The `cloud.<call>` operations that are reads (`spec/resource-operations-v2.json` class
/// `read`, idempotency `forbidden`); every other call of [`CALLS`] is a mutation, which takes an
/// idempotency key. cmux-tui's `cloud_api_tests.rs` checks this against the daemon's catalog.
pub const READS: [&str; 16] = [
    "artifacts.read",
    "machine.chat_access",
    "owner.github_app",
    "owner.github_list",
    "owner.github_repos",
    "owner.handoff_wait",
    "owner.handoffs",
    "owner.harness_login_copy",
    "owner.turns",
    "runs.wait",
    "vm.domains",
    "vm.firewall_get",
    "vm.firewall_list",
    "vm.networks",
    "vm.publication_api_keys",
    "vm.publications",
];

/// Whether `call` (one of [`CALLS`]) is a mutation on the daemon.
pub fn is_mutation(call: &str) -> bool {
    !READS.contains(&call)
}

/// The operation's params for `request`: the route, then the call's fields (module docs of
/// cmux-tui-core `server/cloud_api.rs`). `key`: the keyed start's person key, sent as base64.
pub fn params(request: &Request, key: &[u8], session: Option<&str>) -> Map<String, Value> {
    let mut params = Map::new();
    params.insert("machine".into(), json!("current"));
    params.insert("session".into(), json!(session.unwrap_or("current")));
    params.insert("api".into(), json!(request.api));
    params.insert("auth".into(), json!(request.auth));
    params.insert("access_token".into(), json!(request.credential));
    params.insert("local_only".into(), json!(request.local_only));
    params.insert("args".into(), Value::Object(request.args.clone()));
    for (name, value) in [
        ("refresh_token", &request.refresh),
        ("team", &request.team),
        ("app_version", &request.app_version),
    ] {
        if let Some(value) = value {
            params.insert(name.to_owned(), json!(value));
        }
    }
    if !key.is_empty() {
        let encoded = Zeroizing::new(base64::engine::general_purpose::STANDARD.encode(key));
        params.insert("key_base64".into(), json!(encoded.as_str()));
    }
    params
}

/// A daemon resource error as the call's failure: the library's own failure when the daemon
/// ran the call (`details.extra.failure`), else a transport failure with its message.
pub fn from_error(error: &Value) -> Failure {
    error.pointer("/details/extra/failure").cloned().and_then(failure).unwrap_or_else(|| {
        Failure::Transport(
            error
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("the cmux daemon refused the call")
                .to_owned(),
        )
    })
}

/// A `Failure::json` object read back.
fn failure(value: Value) -> Option<Failure> {
    let text = |name: &str| value.get(name).and_then(Value::as_str).map(str::to_owned);
    Some(match value.get("kind")?.as_str()? {
        "timed_out" => Failure::TimedOut(text("path").unwrap_or_default()),
        "transport" => Failure::Transport(text("message").unwrap_or_default()),
        "no_backend" => Failure::NoBackend,
        "http" => Failure::Http {
            status: value
                .get("status")
                .and_then(Value::as_u64)
                .and_then(|s| u16::try_from(s).ok())?,
            code: text("code"),
            message: text("message"),
            action: text("action"),
            trace_id: text("trace_id"),
            retryable: value.get("retryable").and_then(Value::as_bool),
            retry_after_s: value.get("retry_after_s").and_then(Value::as_u64),
        },
        "plan_required" => Failure::PlanRequired {
            message: text("message"),
            upgrade_url: text("upgrade_url"),
            plan: text("plan")?,
        },
        "decoding" => Failure::Decoding(text("message").unwrap_or_default()),
        _ => return None,
    })
}

/// A checked request: what to send the daemon. `idempotency_key` is set for a mutation only.
#[derive(Debug, Clone, PartialEq)]
pub struct Envelope {
    pub operation: String,
    pub params: Map<String, Value>,
    pub idempotency_key: Option<String>,
}

/// `input` (`cmux cloud api`'s stdin: the request JSON, and for a keyed start one `\n` and the
/// key bytes) as the daemon operation to send; else the answer line that refuses it, as the CLI
/// prints for a request that is not one.
pub fn envelope(input: &[u8]) -> Result<Envelope, String> {
    let refuse = |message: &str| answer_line(&Err(Failure::Transport(message.into())));
    let (request, tail) = parse(input).map_err(|message| refuse(&message))?;
    if !CALLS.contains(&request.call.as_str()) {
        return Err(refuse(&format!("no cloud api call {:?}", request.call)));
    }
    let idempotency_key =
        is_mutation(&request.call).then(|| format!("mutation-{}", uuid::Uuid::new_v4().simple()));
    Ok(Envelope {
        operation: format!("cloud.{}", request.call),
        params: params(&request, &tail, None),
        idempotency_key,
    })
}

/// The daemon's reply to [`envelope`]'s operation as `request`'s answer line: `Ok(result)` is the
/// reply's `result` (a mutation's `{value, …}` gives its `value`), `Err(error)` its `error`
/// object. A refusal's line never carries the request's credentials.
pub fn answer(input: &[u8], reply: Result<Value, Value>) -> String {
    let Ok((request, _)) = parse(input) else {
        return answer_line(&Err(Failure::Transport(
            "the request is not a cloud api request".into(),
        )));
    };
    let result = match reply {
        Ok(mut result) if is_mutation(&request.call) => {
            Ok(result.get_mut("value").map(Value::take).unwrap_or(Value::Null))
        }
        Ok(result) => Ok(result),
        Err(error) => Err(from_error(&error)),
    };
    scrub(answer_line(&result), &request)
}

/// [`answer`] for a caller that holds the request as bytes (a keyed start's tail follows its JSON):
/// `{"input": <the request bytes, base64>, "result": v}` or `{…, "error": v}`, the daemon reply's
/// `result` or `error`. A body that is not one answers a refusal line.
pub fn answer_body(body: &[u8]) -> String {
    use base64::Engine;
    let refuse = || answer_line(&Err(Failure::Transport("the answer body is not one".into())));
    let Ok(Value::Object(mut body)) = serde_json::from_slice::<Value>(body) else {
        return refuse();
    };
    let input = match body.get("input").and_then(Value::as_str) {
        Some(text) => match base64::engine::general_purpose::STANDARD.decode(text) {
            Ok(input) => zeroize::Zeroizing::new(input),
            Err(_) => return refuse(),
        },
        None => return refuse(),
    };
    let reply = match (body.remove("result"), body.remove("error")) {
        (_, Some(error)) => Err(error),
        (result, None) => Ok(result.unwrap_or(Value::Null)),
    };
    answer(&input, reply)
}

#[cfg(test)]
#[path = "daemon_wire_tests.rs"]
mod tests;
