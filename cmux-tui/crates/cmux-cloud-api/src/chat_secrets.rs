//! `machine.chat_secrets` (`machine`, `body_length`): a Cloud chat's secret variables for its
//! machine, cmux-platform's `POST /v1/machines/{id}/chat-secrets` (vault/ChatSecrets.ts). Each
//! value goes into the vault pinned to its hosts, and the machine's network adds it to requests
//! toward them: the value never reaches the machine, which gets a placeholder. Answers the
//! platform's `{env, routes}` (placeholders and hosts, never a value).
//!
//! The body (`{"secrets": [{name, value, hosts?, header?}]}`) holds the values, so it comes as the
//! request's raw tail, exactly `args.body_length` bytes, never inside a JSON value here, in argv or
//! in a log. A refusal keeps the platform's code and status; its text is dropped when it carries
//! any value sent (a proxy that echoed the body), so a value never comes back.
//!
//! The send is this file's own and not the generated client's: the secrets are wiped from memory
//! after sending, and a generated request's body is not. Method and path come from the same spec
//! (`cmux_cloud_routes`).

use std::time::Duration;

use reqwest::Method;
use serde_json::{Map, Value};
use zeroize::Zeroizing;

use super::chat::is_path_id;
use super::http::{Body, Http};
use super::{Failure, Request, optional_int, text};

pub(crate) const CALL: &str = "machine.chat_secrets";
const TIMEOUT: Duration = Duration::from_secs(60);
/// The platform takes at most 32 values of 16 KiB each; past this the body is refused unsent.
const MAX_BODY: usize = 1024 * 1024;

pub(crate) async fn run(
    request: &Request,
    args: &Map<String, Value>,
    body: Zeroizing<Vec<u8>>,
) -> Result<Value, Failure> {
    let machine = text(args, "machine")?;
    if !is_path_id(machine) {
        return Err(Failure::Transport("not a machine id".into()));
    }
    let length = optional_int(args, "body_length").and_then(|n| usize::try_from(n).ok());
    if length != Some(body.len()) || body.is_empty() || body.len() > MAX_BODY {
        return Err(Failure::Transport("the secrets did not reach the request body".into()));
    }
    let values = sent_values(&body)?;
    let mut on_platform = request.clone();
    on_platform.api =
        cmux_cloud_client::backend::platform_for(&request.api, |key| std::env::var(key).ok());
    let http = Http::new(&on_platform)?;
    // A machine id has only characters a path keeps as they are (`is_path_id`).
    let route = cmux_cloud_routes::machines_chat_secrets(machine);
    let method = Method::from_bytes(route.method.as_bytes())
        .map_err(|_| Failure::Transport("not a method".into()))?;
    let segments: Vec<&str> = route.path.split('/').skip(1).collect();
    let path = route.path.as_str();
    let reply = http
        .send(
            method,
            http.url(&segments, &[]),
            Some(Body::Bytes(body, "application/json")),
            None,
            TIMEOUT,
            path,
        )
        .await?;
    let object = reply.json();
    if reply.ok() {
        return match object {
            Some(answer) if answer.get("env").is_some_and(Value::is_object) => {
                Ok(without_values(answer, &values))
            }
            _ => Err(Failure::Decoding(format!("{path}: no env"))),
        };
    }
    Err(refusal(reply.status, object.as_ref(), &values))
}

/// The values in `body`, to keep them out of anything answered; a body that is not the platform's
/// shape is refused before anything is sent.
fn sent_values(body: &[u8]) -> Result<Zeroizing<Vec<String>>, Failure> {
    let refused = || Failure::Transport("the secrets are not a chat-secrets body".into());
    let parsed: Value = serde_json::from_slice(body).map_err(|_| refused())?;
    let secrets = parsed.get("secrets").and_then(Value::as_array).ok_or_else(refused)?;
    let mut values = Zeroizing::new(Vec::with_capacity(secrets.len()));
    for secret in secrets {
        let value = secret.get("value").and_then(Value::as_str).ok_or_else(refused)?;
        values.push(value.to_owned());
    }
    Ok(values)
}

fn carries(text: &str, values: &[String]) -> bool {
    values.iter().any(|v| !v.is_empty() && text.contains(v.as_str()))
}

/// `answer`, or an empty one when any text in it carries a value sent.
fn without_values(answer: Value, values: &[String]) -> Value {
    if carries(&answer.to_string(), values) {
        return serde_json::json!({ "env": {}, "routes": {} });
    }
    answer
}

/// The platform's refusal (`{_tag, code, message}`, or `{error: {code, message}}` from a Worker in
/// front): its code always, its text only when it carries no value sent.
fn refusal(status: u16, body: Option<&Value>, values: &[String]) -> Failure {
    let field = |name: &str| {
        body.and_then(|b| b.get(name).or_else(|| b.get("error").and_then(|e| e.get(name))))
            .and_then(Value::as_str)
            .map(str::to_owned)
    };
    let message = field("message").filter(|m| !carries(m, values));
    Failure::http(status, field("code").filter(|c| !carries(c, values)), message)
}

#[cfg(test)]
#[path = "chat_secrets_tests.rs"]
mod tests;
