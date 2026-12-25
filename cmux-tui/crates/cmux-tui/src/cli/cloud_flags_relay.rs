//! `cmux cloud flags-relay`: one Staff Flags call as the signed-in person, for the app's Staff Flags
//! window (Help > Feature Flags). The app runs this with its own session: one JSON request on stdin
//! (the credential never goes in argv), one JSON line out, always `{ok: true, value}` or
//! `{ok: false, error: {code, message, status}}` (`status` 0: no answer from the server). The calls and
//! their rules (a bare https origin, no redirect, the token kept out of errors) are
//! `cmux_cloud_api::me_flags`, the ones `cmux flags` uses.
//!
//! ```json
//! {"api": "https://…", "credential": "…", "team": "…"|null, "request": {"op": "list"}}
//! ```
//!
//! `request` is `{"op": "list"}`, `{"op": "set", "overrides": {KEY: value|null}}` (null takes the
//! person's own value away) or `{"op": "reset"}`.

use std::collections::BTreeMap;
use std::io::{Read as _, Write as _};

use cmux_cloud_api::me_flags::{fetch_me_flags, patch_me_flags, reset_me_flags};
use serde::Deserialize;
use serde_json::{Value, json};

#[derive(Deserialize)]
struct Envelope {
    api: String,
    credential: String,
    #[serde(default)]
    team: Option<String>,
    request: Request,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Request {
    List,
    Set { overrides: BTreeMap<String, Value> },
    Reset,
}

fn refusal(code: &str, message: &str, status: u16) -> Value {
    json!({ "ok": false, "error": { "code": code, "message": message, "status": status } })
}

/// `Some(exit code)` when `args` is `cloud flags-relay`.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (_global, command_args) = super::parse_globals(args).ok()?;
    let [cloud, noun, rest @ ..] = command_args.as_slice() else { return None };
    if cloud != "cloud" || noun != "flags-relay" {
        return None;
    }
    let mut input = Vec::new();
    let answer = if rest.is_empty() && std::io::stdin().read_to_end(&mut input).is_ok() {
        relay_blocking(&input)
    } else {
        refusal("invalid_params", "cmux cloud flags-relay takes its request as JSON on stdin", 0)
    };
    let mut stdout = std::io::stdout().lock();
    let written = writeln!(stdout, "{answer}").and_then(|()| stdout.flush());
    Some(if written.is_ok() && answer.get("ok") == Some(&Value::Bool(true)) { 0 } else { 1 })
}

fn relay_blocking(input: &[u8]) -> Value {
    let _ = rustls::crypto::ring::default_provider().install_default();
    match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime.block_on(relay(input)),
        Err(error) => refusal("internal", &error.to_string(), 0),
    }
}

/// Sends one stdin request.
async fn relay(input: &[u8]) -> Value {
    // The parse error is not shown: it can quote the request, which holds the credential.
    let Ok(Envelope { api, credential, team, request }) = serde_json::from_slice(input) else {
        return refusal("invalid_params", "the request is not a flags request", 0);
    };
    let credential = zeroize::Zeroizing::new(credential);
    let (bearer, team) = (credential.trim(), team.as_deref());
    if bearer.is_empty() {
        return refusal("not_signed_in", "sign in to cmux first", 401);
    }
    let answer = match request {
        Request::List => fetch_me_flags(&api, bearer, team).await,
        Request::Set { overrides } => patch_me_flags(&api, bearer, team, &overrides).await,
        Request::Reset => reset_me_flags(&api, bearer, team).await,
    };
    match answer {
        Ok(flags) => json!({ "ok": true, "value": flags }),
        Err(error) => refusal(&error.code, &error.message, error.status),
    }
}

#[cfg(test)]
#[path = "cloud_flags_relay_tests.rs"]
mod tests;
