//! `owner.account`: the Cloud control plane's account routes as the signed-in person, for
//! Settings > Cloud > Included models, the billing card's usage and Buy credits (the app's
//! `CloudAccountAPI`, which `CloudIncludedInference` reads). The app's Swift built these requests
//! (cmux#75292); the request, its headers and its deadline live here now.
//!
//! `api` is Cloud's mount on the API the sign-in names (`<api origin>/v1/cloud/v2`, or the
//! `CMUX_CLOUD_V2_URL` the app reads), a path prefix kept. `args.method` and `args.path` name one
//! of [`ROUTES`], and nothing else is sent:
//!
//! - `GET v1/model-route/inference`: the plan's included models (cloud-ts `InferenceStatus`);
//! - `PUT v1/model-route/retention`: the data tier's switch (`InferenceRetentionChange`);
//! - `GET v1/account/usage`: the billing area's usage (`AccountUsage`);
//! - `POST v1/model-route/credits/checkout`: a credit pack's payment page;
//! - `GET v1/machines`: the person's Cloud machines (cloud-ts `MachineInfo`), for the app's machine
//!   list and New Cloud Workspace's last usable machine;
//! - `POST v1/machines`: New Cloud Machine, `{size, name?}` (the Cloud bridge's own `createMachine`,
//!   with the control plane's plan check).
//!
//! A write takes its JSON object body as `args.body`, or as `args.body_json` (the same object as
//! the app's JSON text); a read takes none. Owner auth with the person's session only: another
//! auth, or this Mac's install token (which owner auth also carries, for the app's feed), is
//! refused before any request. The session goes as the bearer and again in
//! [`ACCOUNT_TOKEN_HEADER`] (cloud-ts `MODEL_ROUTE_ACCOUNT_HEADER`: a caller with no live
//! connection hands its account token on these routes, and the control plane keeps it as the
//! account's and reads the plan with it), the team in `x-cmux-team` when one is named,
//! `accept: application/json` and the build's space. The refresh token is never sent.
//!
//! The call has one deadline, its answer's body included: `args.timeout_ms` (the app's 15 s when
//! absent, 1 to 60 s). It answers `{status, body}` for every HTTP status, `body` the answer as
//! text: a refusal is an answer, which the app reads in the backend's own words, with the call's
//! credential replaced by `[redacted]` should the server echo it. No answer by the deadline is
//! `timed_out`, a connection that failed `transport`. A request that never connected is sent again
//! on a new connection within that deadline ([`Http`]'s connect retry: no byte of it reached the
//! server); nothing else is retried, and nothing is cached or logged.
//!
//! No redirect is followed ([`Http`]), where the app's URLSession followed one: a 3xx is answered
//! as `{status, body}` like any other status, which the app reads as a refusal. A redirect would
//! carry [`ACCOUNT_TOKEN_HEADER`] to the address it names (an HTTP client drops `Authorization` on
//! a redirect to another host, not a header of the caller's own), and none of these routes
//! answers one: a credit pack's payment page comes back as a URL in a 2xx body.

use std::time::Duration;

use reqwest::Method;
use serde_json::{Map, Value, json};

use super::http::{Body, Http, path_text};
use super::{Auth, Failure, optional_int, optional_text, text};

/// The account token's header on the model route's calls (cloud-ts `MODEL_ROUTE_ACCOUNT_HEADER`).
pub(crate) const ACCOUNT_TOKEN_HEADER: &str = "x-cmux-account-token";

/// The routes this call sends, by method and path under `api`.
pub(crate) const ROUTES: [(&str, &str); 6] = [
    ("GET", "v1/model-route/inference"),
    ("PUT", "v1/model-route/retention"),
    ("GET", "v1/account/usage"),
    ("POST", "v1/model-route/credits/checkout"),
    ("GET", "v1/machines"),
    ("POST", "v1/machines"),
];

/// The app's deadline when the call names none (`CloudAccountAPI`'s 15 s).
const DEFAULT_TIMEOUT_MS: i64 = 15_000;
/// The deadlines a call may name.
const TIMEOUT_MS: std::ops::RangeInclusive<i64> = 1_000..=60_000;
/// The longest body sent: a retention change or a checkout is a few hundred bytes.
const MAX_BODY_BYTES: usize = 64 * 1024;

/// `owner.account`.
pub(crate) async fn run(http: &Http, args: &Map<String, Value>) -> Result<Value, Failure> {
    // Only the person's own session: the account token header hands on the call's credential,
    // and the control plane keeps it as the account's token (cloud-ts setAccountToken). Owner
    // auth also carries this Mac's install token (the app's feed, `CloudDaemon.owner`).
    if http.auth != Auth::Owner || super::is_install_token(http.credential()) {
        return Err(Failure::Transport(
            "owner.account takes the person's session (owner auth, not an install token)".into(),
        ));
    }
    let (name, path) = route(text(args, "method")?, text(args, "path")?)?;
    let body = body(args)?;
    let method = match (name, &body) {
        ("GET", None) => Method::GET,
        ("PUT", Some(_)) => Method::PUT,
        ("POST", Some(_)) => Method::POST,
        ("GET", Some(_)) => return Err(Failure::Transport(format!("{name} {path} takes no body"))),
        _ => return Err(Failure::Transport(format!("{name} {path} needs a JSON object body"))),
    };
    let millis = optional_int(args, "timeout_ms")
        .unwrap_or(DEFAULT_TIMEOUT_MS)
        .clamp(*TIMEOUT_MS.start(), *TIMEOUT_MS.end());
    let timeout = Duration::from_millis(u64::try_from(millis).unwrap_or(15_000));
    let segments: Vec<&str> = path.split('/').collect();
    let named = [
        (ACCOUNT_TOKEN_HEADER, http.credential().to_owned()),
        ("accept", "application/json".to_owned()),
    ];
    let route = path_text(&segments);
    let send = http.send_named(
        method,
        http.url(&segments, &[]),
        body.map(Body::Json),
        (None, &named),
        timeout,
        &route,
    );
    // One deadline for the whole call, as the app's had. The send's own request timeout covers
    // the body but starts again with each connect try, so a call whose first try did not connect
    // could end past `timeout`; this one holds the call, body included, to it.
    let reply = match tokio::time::timeout(timeout, send).await {
        Ok(reply) => reply?,
        Err(_) => return Err(Failure::TimedOut(route)),
    };
    let text = String::from_utf8_lossy(&reply.body);
    // A refusal's body goes back to the caller as it came, unlike a failure's (`scrub` redacts only
    // those): a server that echoes the token it was sent must not hand it on.
    let body = if reply.ok() {
        text.into_owned()
    } else {
        crate::session::redact(&text, "", http.credential())
    };
    Ok(json!({ "status": reply.status, "body": body }))
}

/// The route `method` and `path` name (one leading `/` allowed), or a refusal before any request.
fn route(method: &str, path: &str) -> Result<(&'static str, &'static str), Failure> {
    let path = path.strip_prefix('/').unwrap_or(path);
    ROUTES
        .iter()
        .find(|(m, p)| *m == method && *p == path)
        .copied()
        .ok_or_else(|| Failure::Transport("not a Cloud account route".into()))
}

/// The write's body: `body` as JSON, or `body_json` as the app's text; one of them, an object of at
/// most [`MAX_BODY_BYTES`]. None when neither is given.
fn body(args: &Map<String, Value>) -> Result<Option<Value>, Failure> {
    let body = match (args.get("body"), optional_text(args, "body_json")) {
        (None, None) => return Ok(None),
        (Some(body), None) => body.clone(),
        (None, Some(text)) if text.len() <= MAX_BODY_BYTES => {
            serde_json::from_str(text).unwrap_or(Value::Null)
        }
        _ => Value::Null,
    };
    if !body.is_object() || body.to_string().len() > MAX_BODY_BYTES {
        return Err(Failure::Transport("the body is not one JSON object".into()));
    }
    Ok(Some(body))
}
