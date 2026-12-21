//! `cmux machine preview PORT` on a Cloud machine (sans I/O but `share`): the agent socket line
//! `{"machine_preview": {"port"}}` and the two platform routes it becomes, both as this machine's
//! own `vm` install with the machine filled in here, never by the caller:
//!
//! 1. `POST /v1/cloud/machines/{machine}/previews/refresh`: the platform finds the ports
//!    listening on the machine and gives each a preview hostname;
//! 2. `POST /v1/cloud/machines/{machine}/previews/{port}/links` with `{}`: a one-day link anyone
//!    can open (cmux-platform `docs/cloud-previews.md`, "Share by link without an account").
//!
//! The platform takes a `vm-self` install for its own machine only, acting as that machine's
//! creator (`previews/Caller.ts`), so an agent shares only this machine's ports.

use serde_json::{Value, json};

#[cfg(feature = "daemon")]
use super::apps_call::AppsCall;
use super::github::refusal;

/// The socket line's key.
pub const REQUEST_KEY: &str = "machine_preview";

/// One checked ask: the port.
pub fn check_ask(value: &Value) -> Result<u16, String> {
    match value.get("port").and_then(Value::as_u64) {
        Some(port) if (1..=65535).contains(&port) => Ok(port as u16),
        _ => Err("machine_preview needs port: 1 to 65535".to_owned()),
    }
}

/// The refresh route for `machine`.
pub fn refresh_path(machine: &str) -> String {
    format!("/v1/cloud/machines/{machine}/previews/refresh")
}

/// The share-link route for `port` of `machine`.
pub fn links_path(machine: &str, port: u16) -> String {
    format!("/v1/cloud/machines/{machine}/previews/{port}/links")
}

/// One POST as this machine, through the same send the apps routes use.
#[cfg(feature = "daemon")]
fn post(path: String) -> AppsCall {
    AppsCall { method: "POST".to_owned(), path, body: Some(json!({})), idempotency_key: None }
}

/// The calls, in order.
#[cfg(feature = "daemon")]
pub fn calls(machine: &str, port: u16) -> [AppsCall; 2] {
    [post(refresh_path(machine)), post(links_path(machine, port))]
}

/// The status and body of an apps-shaped reply, or the refusal it carries.
fn answered(reply: &Value) -> Result<(u64, &Value), Value> {
    if reply.get("ok") != Some(&json!(true)) {
        return Err(reply.clone());
    }
    let status = reply.get("status").and_then(Value::as_u64).unwrap_or(0);
    Ok((status, reply.get("body").unwrap_or(&Value::Null)))
}

fn platform_said(body: &Value) -> Option<String> {
    body.pointer("/error/message")
        .or_else(|| body.get("message"))
        .and_then(Value::as_str)
        .map(str::to_owned)
}

/// The reply line for the two answers (the refresh's, then the link's when the refresh worked):
/// `{ok: true, outcome: "shared", port, url, expires_at?, message}`, or a refusal.
pub fn reply_for(port: u16, refresh: &Value, link: Option<&Value>) -> Value {
    let (status, body) = match answered(refresh) {
        Ok(answer) => answer,
        Err(refused) => return refused,
    };
    if !(200..300).contains(&status) {
        let why = platform_said(body).unwrap_or_else(|| format!("status {status}"));
        return refusal(
            "preview.refresh",
            &format!("cmux Cloud could not list this machine's ports: {why}"),
        );
    }
    let Some(link) = link else {
        return refusal("preview.refresh", "no link was asked for");
    };
    let (status, body) = match answered(link) {
        Ok(answer) => answer,
        Err(refused) => return refused,
    };
    if !(200..300).contains(&status) {
        let why = platform_said(body).unwrap_or_else(|| format!("status {status}"));
        return refusal(
            "preview.port",
            &format!(
                "no link for port {port}: {why}. Start a server listening on {port} on this \
machine, then ask again."
            ),
        );
    }
    let Some(url) = body.get("url").and_then(Value::as_str) else {
        return refusal("preview.bad_answer", "cmux Cloud answered with no link");
    };
    let expires = body.pointer("/link/expiresAt").cloned().unwrap_or(Value::Null);
    json!({
        "ok": true,
        "outcome": "shared",
        "port": port,
        "url": url,
        "expires_at": expires,
        "message": format!(
            "Port {port} is shared for one day: anyone with the link opens it. Give the link to the person; do not paste it into logs or issues."
        ),
    })
}

#[cfg(all(test, feature = "daemon"))]
#[path = "machine_preview_tests.rs"]
mod tests;
