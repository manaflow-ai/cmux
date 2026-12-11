//! `owner.flags`: cmux-next's feature flags (`CmuxFeatureFlagsStore`): the evaluation the app reads
//! its flags from, and the exposure and product events it reports. The app's Swift built these
//! requests (cmux#76616, cmux#78100); the request, its headers and its deadline live here now.
//!
//! `api` is the API origin the app's flags read (`CloudConfiguration.ownerAPIBaseURL`), a path
//! prefix kept. `args.route` names one of [`ROUTES`], and nothing else is sent:
//!
//! - `evaluate`: `POST v1/flags/evaluate`, the install's flag snapshot;
//! - `exposures`: `POST v1/flags/exposures`, a flag a screen read;
//! - `events`: `POST v1/flags/events`, a closed-schema product event.
//!
//! The body is a JSON object, `args.body` or `args.body_json` (the same object as the app's JSON
//! text), sent as given. `args.client_version` goes as `x-cmux-client-version` (the app's version,
//! no secret), as `owner.op` sends it.
//!
//! Flags are read before sign-in (first-launch onboarding is gated by them), so this is the one
//! call that runs signed out: an empty credential sends no `Authorization` at all, and the server
//! answers the install's defaults. Signed in, the person's session goes as the bearer so the
//! server can target the person; this Mac's install token, which owner auth also carries, is
//! refused before any request. Owner auth only, no team header and never the refresh token.
//!
//! The call has one deadline: `args.timeout_ms` (the app's 5 s when absent, 1 to 15 s). It answers
//! `{status, body}` for every HTTP status, `body` the answer as text (the app decodes the
//! snapshot), with the call's credential replaced by `[redacted]` in a refusal that echoes it. No
//! answer by the deadline is `timed_out`, a connection that failed `transport`. Nothing is
//! retried past a connect retry, cached or logged.

use std::time::Duration;

use reqwest::Method;
use serde_json::{Map, Value, json};

use super::http::{Body, Http, path_text};
use super::{Auth, Failure, optional_int, optional_text, text};

/// The routes this call sends, by `args.route` and path under `api`. Every one is a POST.
pub(crate) const ROUTES: [(&str, &str); 3] = [
    ("evaluate", "v1/flags/evaluate"),
    ("exposures", "v1/flags/exposures"),
    ("events", "v1/flags/events"),
];

/// The app's deadline when the call names none (the Swift requests' 5 s).
const DEFAULT_TIMEOUT_MS: i64 = 5_000;
/// The deadlines a call may name.
const TIMEOUT_MS: std::ops::RangeInclusive<i64> = 1_000..=15_000;
/// The longest body sent: an evaluation, an exposure or an event batch is a few kilobytes.
const MAX_BODY_BYTES: usize = 64 * 1024;
/// The longest a client version is (`owner.op`'s limit).
const CLIENT_VERSION_LIMIT: usize = 64;

/// `owner.flags`.
pub(crate) async fn run(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    if http.auth != Auth::Owner || super::is_install_token(http.credential()) {
        return Err(Failure::Transport(
            "owner.flags takes the person's session or none (owner auth, not an install token)"
                .into(),
        ));
    }
    let path = route(text(args, "route")?)?;
    let body = body(args)?;
    let mut headers = Vec::new();
    if let Some(version) = optional_text(args, "client_version") {
        if version.is_empty()
            || version.len() > CLIENT_VERSION_LIMIT
            || !version.bytes().all(|b| b.is_ascii_graphic() || b == b' ')
        {
            return Err(Failure::Transport("not a client version".into()));
        }
        headers.push(("x-cmux-client-version", version.to_owned()));
    }
    let millis = optional_int(args, "timeout_ms")
        .unwrap_or(DEFAULT_TIMEOUT_MS)
        .clamp(*TIMEOUT_MS.start(), *TIMEOUT_MS.end());
    let timeout = Duration::from_millis(u64::try_from(millis).unwrap_or(5_000));
    let segments: Vec<&str> = path.split('/').collect();
    let route = path_text(&segments);
    let send = http.send_named(
        Method::POST,
        http.url(&segments, &[]),
        Some(Body::Json(body)),
        (None, &headers),
        timeout,
        &route,
    );
    // One deadline for the whole call, body included (the request timeout starts again with each
    // connect try).
    let reply = match tokio::time::timeout(timeout, send).await {
        Ok(reply) => reply?,
        Err(_) => return Err(Failure::TimedOut(route)),
    };
    let text = String::from_utf8_lossy(&reply.body);
    let body = if reply.ok() {
        text.into_owned()
    } else {
        crate::session::redact(&text, "", http.credential())
    };
    Ok(json!({ "status": reply.status, "body": body }))
}

/// The path `route` names, or a refusal before any request.
fn route(route: &str) -> Result<&'static str, Failure> {
    ROUTES
        .iter()
        .find(|(name, _)| *name == route)
        .map(|(_, path)| *path)
        .ok_or_else(|| Failure::Transport("not a feature flag route".into()))
}

/// The body: `body` as JSON, or `body_json` as the app's text; exactly one, an object of at most
/// [`MAX_BODY_BYTES`].
fn body(args: &Map<String, Value>) -> Result<Value, Failure> {
    let body = match (args.get("body"), optional_text(args, "body_json")) {
        (Some(body), None) => body.clone(),
        (None, Some(text)) if text.len() <= MAX_BODY_BYTES => {
            serde_json::from_str(text).unwrap_or(Value::Null)
        }
        _ => Value::Null,
    };
    if !body.is_object() || body.to_string().len() > MAX_BODY_BYTES {
        return Err(Failure::Transport("the body is not one JSON object".into()));
    }
    Ok(body)
}
