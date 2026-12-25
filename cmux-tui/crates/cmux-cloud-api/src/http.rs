//! One request of `cmux cloud api`: the URL (path segments encoded, a base path kept), the
//! auth's headers, the deadline, and how a failure reads (the app's `CloudAPIError` cases).

use std::time::Duration;

use cmux_cloud_machine::error::{self, ApiError};
use cmux_cloud_machine::refusals;
use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::Request;

/// Which credentials and headers a call sends (the crate docs).
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Auth {
    Stack,
    Owner,
    Worker,
}

/// Why a call failed: the app's `CloudAPIError` cases (no `not_signed_in`, which the app's own
/// token read decides).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Failure {
    /// No answer by the deadline: the path that timed out.
    TimedOut(String),
    Transport(String),
    /// A loopback backend that is not running.
    NoBackend,
    Http {
        status: u16,
        code: Option<String>,
        message: Option<String>,
        action: Option<String>,
        trace_id: Option<String>,
        /// The body's own `retryable` (cmux-platform#1192 sends one on every Cloud refusal).
        retryable: Option<bool>,
        /// A rate limit's window: the body's `retryAfterSeconds`.
        retry_after_s: Option<u64>,
    },
    /// A refusal a paid plan lifts (`pro` or `max`).
    PlanRequired {
        message: Option<String>,
        upgrade_url: Option<String>,
        plan: String,
    },
    Decoding(String),
}

/// One line for a person or a log: the kind, and the status, code and message a refusal has.
impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Failure::TimedOut(path) => write!(f, "the Cloud API did not answer in time ({path})"),
            Failure::Transport(message) | Failure::Decoding(message) => f.write_str(message),
            Failure::NoBackend => f.write_str("the local Cloud backend is not running"),
            Failure::Http { status, code, message, .. } => {
                write!(f, "the Cloud API refused the call: {status}")?;
                if let Some(code) = code {
                    write!(f, " {code}")?;
                }
                match message {
                    Some(message) => write!(f, ": {message}"),
                    None => Ok(()),
                }
            }
            Failure::PlanRequired { plan, .. } => write!(f, "this needs the {plan} plan"),
        }
    }
}

impl Failure {
    /// The `kind` of [`Failure::json`].
    pub fn kind(&self) -> &'static str {
        match self {
            Failure::TimedOut(_) => "timed_out",
            Failure::Transport(_) => "transport",
            Failure::NoBackend => "no_backend",
            Failure::Http { .. } => "http",
            Failure::PlanRequired { .. } => "plan_required",
            Failure::Decoding(_) => "decoding",
        }
    }

    pub(crate) fn http(status: u16, code: Option<String>, message: Option<String>) -> Self {
        Failure::Http {
            status,
            code,
            message,
            action: None,
            trace_id: None,
            retryable: None,
            retry_after_s: None,
        }
    }

    pub fn json(&self) -> Value {
        match self {
            Failure::TimedOut(path) => json!({ "kind": "timed_out", "path": path }),
            Failure::Transport(message) => json!({ "kind": "transport", "message": message }),
            Failure::NoBackend => json!({ "kind": "no_backend" }),
            Failure::Http { status, code, message, action, trace_id, retryable, retry_after_s } => {
                let mut line = json!({
                    "kind": "http", "status": status, "code": code, "message": message,
                    "action": action, "trace_id": trace_id,
                });
                // Only when the refusal said: the app's error cases stay as they were otherwise.
                if let Value::Object(object) = &mut line {
                    if let Some(retryable) = retryable {
                        object.insert("retryable".into(), json!(retryable));
                    }
                    if let Some(seconds) = retry_after_s {
                        object.insert("retry_after_s".into(), json!(seconds));
                    }
                }
                line
            }
            Failure::PlanRequired { message, upgrade_url, plan } => json!({
                "kind": "plan_required", "message": message, "upgrade_url": upgrade_url, "plan": plan,
            }),
            Failure::Decoding(message) => json!({ "kind": "decoding", "message": message }),
        }
    }
}

/// A request body.
pub(crate) enum Body {
    Json(Value),
    /// Raw bytes and their content type (a keyed start's key line).
    /// Raw bytes (the keyed start's person key): the request's buffer is wiped when reqwest drops it.
    Bytes(Zeroizing<Vec<u8>>, &'static str),
}

/// What came back.
pub(crate) struct Reply {
    pub(crate) status: u16,
    /// `x-cmux-vm-error`, classic's code header.
    pub(crate) header_code: Option<String>,
    /// `Retry-After`: a rate limit's window, in seconds.
    pub(crate) retry_after: Option<String>,
    /// `Content-Type`, as sent.
    pub(crate) content_type: Option<String>,
    /// `X-Artifacts-Commit`: the commit an artifacts read resolved to.
    pub(crate) commit: Option<String>,
    pub(crate) body: Vec<u8>,
}

impl Reply {
    pub(crate) fn ok(&self) -> bool {
        (200..300).contains(&self.status)
    }

    pub(crate) fn json(&self) -> Option<Value> {
        serde_json::from_slice(&self.body).ok()
    }
}

/// The process's clients for one build space's headers, built once and shared by every call.
/// A client per call built a new connection pool, so every Cloud call paid a full TLS handshake
/// and certificate check (2026-11-29: `rustls` session config and `webpki` issuer checks were
/// the acpmux daemon's top frames). A shared client keeps its connections and TLS sessions.
/// Everything else the builder sets is per process: the egress gate reads the allow list and the
/// proxy environment per connection, so a host `allow_named` adds later still passes.
fn shared_clients(
    space: reqwest::header::HeaderMap,
) -> reqwest::Result<cmux_cloud_client::connect_retry::Clients> {
    let mut clients = SHARED_CLIENTS.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some((_, found)) = clients.iter().find(|(key, _)| *key == space) {
        return Ok(found.clone());
    }
    let built = cmux_cloud_client::connect_retry::Clients::build(|| {
        cmux_egress::client_builder("cmux_cloud_api::http")
            .default_headers(space.clone())
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(concat!("cmux/", env!("CARGO_PKG_VERSION")))
    })?;
    clients.push((space, built.clone()));
    Ok(built)
}

/// [`shared_clients`]' cache: one entry per distinct build-space header set (one in practice).
static SHARED_CLIENTS: std::sync::Mutex<
    Vec<(reqwest::header::HeaderMap, cmux_cloud_client::connect_retry::Clients)>,
> = std::sync::Mutex::new(Vec::new());

/// One call's session: the client, the base URL and the credentials.
pub struct Http {
    clients: cmux_cloud_client::connect_retry::Clients,
    base: reqwest::Url,
    pub(crate) auth: Auth,
    credential: String,
    refresh: String,
    pub(crate) team: Option<String>,
    app_version: String,
    local_only: bool,
    cloud_backend: Option<&'static str>,
    diagnostics: std::sync::Mutex<Option<crate::CloudBackendDiagnostics>>,
}

impl Http {
    pub fn new(request: &Request) -> Result<Self, Failure> {
        let base = base_url(&request.api).map_err(Failure::Transport)?;
        let _ = rustls::crypto::ring::default_provider().install_default();
        // A dev build's space on every request (`x-cmux-build-space`); a dev build
        // without a usable one calls nothing rather than nightly's backend.
        let space = cmux_build_space::headers().map_err(|e| Failure::Transport(e.to_string()))?;
        // A black-holed SYN costs 1 s per address, then a new socket (`connect_retry`); the last
        // try connects with no connect timeout. Both clients carry the space.
        // The API base is the person's (or the build's) setting, so the gate lets its host through.
        cmux_egress::allow_named(base.as_str());
        let clients = shared_clients(space).map_err(|e| Failure::Transport(e.to_string()))?;
        Ok(Http {
            clients,
            base,
            auth: request.auth,
            credential: request.credential.clone(),
            refresh: request.refresh.clone().unwrap_or_default(),
            team: request.team.clone().filter(|t| !t.is_empty()),
            app_version: request.app_version.clone().unwrap_or_else(|| "cmux-next".into()),
            local_only: request.local_only,
            cloud_backend: crate::effective_cloud_backend(
                request.cloud_backend.as_deref(),
                &request.api,
                &request.call,
            ),
            diagnostics: std::sync::Mutex::new(None),
        })
    }

    pub(crate) fn take_diagnostics(&self) -> Option<crate::CloudBackendDiagnostics> {
        self.diagnostics.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take()
    }

    /// The call's own credential: the bearer, which `owner.account` also hands on in its account
    /// token header ([`crate::account`]).
    pub(crate) fn credential(&self) -> &str {
        &self.credential
    }

    /// `base` and `segments` (each one percent-encoded, `/` included) with `query`.
    pub(crate) fn url(&self, segments: &[&str], query: &[(&str, String)]) -> reqwest::Url {
        let mut url = self.base.clone();
        if let Ok(mut path) = url.path_segments_mut() {
            path.pop_if_empty().extend(segments);
        }
        if !query.is_empty() {
            let mut pairs = url.query_pairs_mut();
            for (name, value) in query {
                pairs.append_pair(name, value);
            }
        }
        url
    }

    /// Sends one request. `path` names it in a timeout (the app shows it).
    pub(crate) async fn send(
        &self,
        method: reqwest::Method,
        url: reqwest::Url,
        body: Option<Body>,
        idempotency_key: Option<&str>,
        timeout: Duration,
        path: &str,
    ) -> Result<Reply, Failure> {
        self.send_named(method, url, body, (idempotency_key, &[]), timeout, path).await
    }

    /// [`Http::send`] with `named` headers beside the auth's own: the idempotency key, and
    /// headers that name the writer and hold no key (an Auto chat's chunk upload names its
    /// holder and epoch, `auto_sessions.rs`). The rule below still holds: never a secret.
    pub(crate) async fn send_named(
        &self,
        method: reqwest::Method,
        url: reqwest::Url,
        body: Option<Body>,
        named: (Option<&str>, &[(&'static str, String)]),
        timeout: Duration,
        path: &str,
    ) -> Result<Reply, Failure> {
        let (reply, _) =
            self.send_with(method, url, body, named, timeout, path, BodyMode::Refuse).await?;
        Ok(reply)
    }

    /// A GET whose body past `limit` bytes is counted, not kept: the reply's body is empty then,
    /// and the second value is the body's whole length either way (a declared length over `limit`
    /// is read no further).
    pub(crate) async fn send_counted(
        &self,
        url: reqwest::Url,
        timeout: Duration,
        path: &str,
        limit: usize,
    ) -> Result<(Reply, usize), Failure> {
        self.send_with(
            reqwest::Method::GET,
            url,
            None,
            (None, &[]),
            timeout,
            path,
            BodyMode::Count(limit),
        )
        .await
    }

    /// The request with every header [`Http::send`] adds and no body yet: what goes to the API,
    /// so a test can read it for an address no test may call.
    pub(crate) fn builder(
        &self,
        method: reqwest::Method,
        url: reqwest::Url,
        named: (Option<&str>, &[(&'static str, String)]),
        timeout: Duration,
    ) -> reqwest::RequestBuilder {
        let (idempotency_key, headers) = named;
        let mut builder = self.clients.fast.request(method, url).timeout(timeout);
        // An empty credential is `owner.flags` signed out (the daemon refuses one for every other
        // call): it sends no Authorization rather than an empty bearer.
        if !self.credential.is_empty() {
            builder = builder.bearer_auth(&self.credential);
        }
        for (name, value) in headers {
            builder = match named_value(name, value) {
                Ok(value) => builder.header(*name, value),
                // Not a header value: the builder records the same error, which the send answers.
                Err(_) => builder.header(*name, value),
            };
        }
        match self.auth {
            Auth::Stack => {
                builder = builder
                    .header("X-Cmux-Client", "cmux-mac")
                    .header("X-Cmux-App-Version", &self.app_version)
                    .header("X-Stack-Refresh-Token", &self.refresh);
                if let Some(team) = &self.team {
                    builder = builder.header("X-Cmux-Team-Id", team);
                }
            }
            // RULE (cx-kvmz, hq-84): Authorization, Content-Type, Content-Length and x-cmux-team
            // only, plus the client's x-cmux-build-space (a dev build's tag, no secret) and
            // `owner.op`'s x-cmux-client-version (the app's version, no secret) and
            // `vm.agent_key_create`'s x-cmux-team-id (a team id, no secret) and the keyed
            // start's x-cmux-acpmux-restart (the word `never`; owner.rs RESTART_HEADER). No other
            // header, no query and no path part that could hold a key is ever added. The API
            // Worker's invocation log records every header but Authorization; it is off in every
            // environment (backend/apps/api/wrangler.jsonc, cx-dgsp; #75768 turned off the last,
            // development and previews), and a log turned back on must find no key. One
            // exception, kept from the app's Swift: `owner.account`'s x-cmux-account-token is the
            // same token as Authorization, which the control plane's model route requires on
            // those four routes (cloud-ts MODEL_ROUTE_ACCOUNT_HEADER; account.rs); it is marked
            // sensitive like Authorization ([`named_value`]).
            Auth::Owner | Auth::Worker => {
                if let Some(team) = &self.team {
                    builder = builder.header(crate::session::TEAM_HEADER, team);
                }
            }
        }
        if let Some(key) = idempotency_key {
            builder = builder.header("Idempotency-Key", key);
        }
        if let Some(backend) = self.cloud_backend {
            builder = builder.header(crate::CLOUD_BACKEND_REQUEST_HEADER, backend);
        }
        builder
    }

    #[allow(clippy::too_many_arguments)]
    async fn send_with(
        &self,
        method: reqwest::Method,
        url: reqwest::Url,
        body: Option<Body>,
        named: (Option<&str>, &[(&'static str, String)]),
        timeout: Duration,
        path: &str,
        mode: BodyMode,
    ) -> Result<(Reply, usize), Failure> {
        let mut builder = self.builder(method, url, named, timeout);
        builder = match body {
            Some(Body::Json(value)) => builder.json(&value),
            Some(Body::Bytes(bytes, content_type)) => builder
                .header(reqwest::header::CONTENT_TYPE, content_type)
                .body(bytes::Bytes::from_owner(bytes)),
            None => builder,
        };
        // Sent again only when it did not connect: no byte of it reached the server.
        let send = cmux_cloud_client::connect_retry::send(&self.clients, builder);
        let response = match tokio::time::timeout(timeout, send).await {
            Err(_) => return Err(Failure::TimedOut(path.to_owned())),
            Ok(Err(e)) if e.is_timeout() => return Err(Failure::TimedOut(path.to_owned())),
            Ok(Err(e)) if self.local_only && e.is_connect() => return Err(Failure::NoBackend),
            Ok(Err(e)) => return Err(Failure::Transport(transport_text(e))),
            Ok(Ok(response)) => response,
        };
        let status = response.status().as_u16();
        let header = |name: &str| {
            response.headers().get(name).and_then(|v| v.to_str().ok()).map(str::to_owned)
        };
        let header_code = header("x-cmux-vm-error");
        let retry_after = header(reqwest::header::RETRY_AFTER.as_str());
        let content_type = header(reqwest::header::CONTENT_TYPE.as_str());
        let commit = header("x-artifacts-commit");
        if let Some(diag) = crate::diagnostics_from_headers(response.headers(), status) {
            let mut slot =
                self.diagnostics.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            *slot = Some(diag);
        }
        let read = async {
            match mode {
                BodyMode::Refuse => {
                    bounded_body(response, crate::MAX_ANSWER_BYTES).await.map(|b| {
                        let size = b.len();
                        (b, size)
                    })
                }
                BodyMode::Count(limit) => {
                    counted_body(response, limit).await.map_err(BodyError::Read)
                }
            }
        };
        let (body, size) = match tokio::time::timeout(timeout, read).await {
            Err(_) => return Err(Failure::TimedOut(path.to_owned())),
            Ok(Err(BodyError::Read(e))) if e.is_timeout() => {
                return Err(Failure::TimedOut(path.to_owned()));
            }
            Ok(Err(BodyError::Read(e))) => return Err(Failure::Transport(transport_text(e))),
            Ok(Err(BodyError::TooLarge(limit))) => {
                return Err(Failure::Transport(format!(
                    "{path}: the answer is larger than {limit} bytes"
                )));
            }
            Ok(Ok(read)) => read,
        };
        Ok((Reply { status, header_code, retry_after, content_type, commit, body }, size))
    }
}

/// How [`Http`] reads a body: refused past [`crate::MAX_ANSWER_BYTES`], or kept to a limit and
/// counted past it ([`counted_body`]).
#[derive(Clone, Copy)]
enum BodyMode {
    Refuse,
    Count(usize),
}

/// `response`'s body and its length: kept while it is at most `limit` bytes; past that, the bytes
/// are dropped and only counted (memory stays at `limit`). A declared length over `limit` is
/// answered at once, with no read.
pub(crate) async fn counted_body(
    mut response: reqwest::Response,
    limit: usize,
) -> Result<(Vec<u8>, usize), reqwest::Error> {
    let declared = response.content_length().and_then(|n| usize::try_from(n).ok());
    if let Some(declared) = declared.filter(|&n| n > limit) {
        return Ok((Vec::new(), declared));
    }
    let mut body = Vec::new();
    let mut size = 0_usize;
    while let Some(chunk) = response.chunk().await? {
        size = size.saturating_add(chunk.len());
        if size > limit {
            body = Vec::new();
        } else {
            body.extend_from_slice(&chunk);
        }
    }
    Ok((body, size))
}

/// Why [`bounded_body`] read no body.
#[derive(Debug)]
pub(crate) enum BodyError {
    /// The body is longer than this many bytes; reading stopped there.
    TooLarge(usize),
    Read(reqwest::Error),
}

/// `response`'s body, refused once it passes `limit` bytes (a declared length over it is
/// refused before any read), so a huge body never sits in memory.
pub(crate) async fn bounded_body(
    mut response: reqwest::Response,
    limit: usize,
) -> Result<Vec<u8>, BodyError> {
    let declared = response.content_length().and_then(|n| usize::try_from(n).ok());
    if declared.is_some_and(|n| n > limit) {
        return Err(BodyError::TooLarge(limit));
    }
    let mut body = Vec::with_capacity(declared.unwrap_or(0));
    while let Some(chunk) = response.chunk().await.map_err(BodyError::Read)? {
        if chunk.len() > limit.saturating_sub(body.len()) {
            return Err(BodyError::TooLarge(limit));
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

/// `response`'s body as JSON, `None` when it is not JSON or is longer than `limit` bytes.
pub(crate) async fn bounded_json(response: reqwest::Response, limit: usize) -> Option<Value> {
    let body = bounded_body(response, limit).await.ok()?;
    serde_json::from_slice(&body).ok()
}

/// A named header's value. The account token is the credential itself, so it is marked
/// sensitive as `bearer_auth` marks Authorization: HTTP/2 never indexes it in a header table and
/// a debug print of the request shows `Sensitive`.
fn named_value(
    name: &str,
    value: &str,
) -> Result<reqwest::header::HeaderValue, reqwest::header::InvalidHeaderValue> {
    let mut value = reqwest::header::HeaderValue::from_str(value)?;
    value.set_sensitive(name.eq_ignore_ascii_case(crate::account::ACCOUNT_TOKEN_HEADER));
    Ok(value)
}

fn transport_text(error: reqwest::Error) -> String {
    format!("the Cloud API did not answer: {}", error.without_url())
}

/// `/a/b` for the segments, as a timeout or decoding error names the route.
pub(crate) fn path_text(segments: &[&str]) -> String {
    segments.iter().fold(String::new(), |mut text, segment| {
        text.push('/');
        text.push_str(segment);
        text
    })
}

/// The base URL: absolute, no user, query or fragment; plain http only to a loopback host (a
/// credential never goes over plain http to another). A path prefix is kept.
pub(crate) fn base_url(raw: &str) -> Result<reqwest::Url, String> {
    let url = reqwest::Url::parse(raw.trim_end_matches('/'))
        .map_err(|_| "the Cloud API is not a URL".to_owned())?;
    if url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err("the Cloud API URL must have no user, query or fragment".into());
    }
    let local = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]" | "::1"));
    if url.scheme() != "https" && !(url.scheme() == "http" && local) {
        return Err("the Cloud API is not https: a credential never goes over plain http".into());
    }
    Ok(url)
}

/// Classic's refusal body, or the Worker's nested `{ok: false, error: {code, message}}`, read by
/// the app's own rule ([`cmux_cloud_machine::error::from_response`]); a refusal a paid plan lifts
/// is [`Failure::PlanRequired`].
pub(crate) fn vm_error(status: u16, body: &[u8], header_code: Option<&str>) -> Failure {
    match error::from_response(i64::from(status), body, header_code) {
        ApiError::PlanRequired { message, upgrade_url, plan } => {
            Failure::PlanRequired { message, upgrade_url, plan }
        }
        ApiError::Http { code, message, action, trace_id, .. } => Failure::Http {
            status,
            code,
            message,
            action,
            trace_id,
            retryable: None,
            retry_after_s: None,
        },
        // `from_response` reads a response, so it answers one of the two above.
        _ => Failure::http(status, None, None),
    }
}

/// The platform's refusal: `{_tag, code, message, retryable, retryAfterSeconds}` or the Worker's
/// `{error: {code, message}}`, with the answer's Retry-After header, a rate limit's window when the
/// body names none.
pub(crate) fn refusal_with(
    status: u16,
    body: Option<&Value>,
    retry_after: Option<&str>,
) -> Failure {
    let nested = body.and_then(|b| b.get("error")).filter(|e| e.is_object());
    let read = |name: &str| {
        body.and_then(|b| b.get(name))
            .and_then(Value::as_str)
            .or_else(|| nested.and_then(|e| e.get(name)).and_then(Value::as_str))
            .map(str::to_owned)
    };
    let facts = refusals::Facts::read(body, retry_after);
    match Failure::http(status, read("code"), read("message")) {
        Failure::Http { status, code, message, action, trace_id, .. } => Failure::Http {
            status,
            code,
            message,
            action,
            trace_id,
            retryable: facts.retryable,
            retry_after_s: facts.retry_after_s,
        },
        other => other,
    }
}

/// A Worker refusal: the one platform parser ([`refusal_with`]), so the flat
/// `{_tag, code, message, retryable}` a 503 can answer with keeps its code, message and
/// `retryable` like the nested `{error: {code, message}}`.
pub(crate) fn worker_error(status: u16, body: Option<&Value>) -> Failure {
    refusal_with(status, body, None)
}

#[cfg(test)]
mod worker_error_tests {
    use super::*;
    use serde_json::json;

    fn parts(f: Failure) -> (Option<String>, Option<String>, Option<bool>) {
        match f {
            Failure::Http { code, message, retryable, .. } => (code, message, retryable),
            other => panic!("not http: {other:?}"),
        }
    }

    /// A 429 whose window is only in its Retry-After header keeps that window; the body's own wins.
    #[test]
    fn a_rate_limits_window_is_the_bodys_or_the_headers() {
        let window =
            |body: Value, header: Option<&str>| match refusal_with(429, Some(&body), header) {
                Failure::Http { retryable, retry_after_s, .. } => (retryable, retry_after_s),
                other => panic!("not http: {other:?}"),
            };
        let bare =
            json!({"_tag": "MachineRateLimited", "code": "cloud.rate_limited", "retryable": true});
        assert_eq!(window(bare.clone(), Some("120")), (Some(true), Some(120)));
        let mut named = bare;
        named["retryAfterSeconds"] = json!(3);
        assert_eq!(window(named, Some("120")), (Some(true), Some(3)));
    }

    #[test]
    fn nested_and_flat_refusals_both_name_code_and_message() {
        let nested = json!({"ok": false, "error": {"code": "a.b", "message": "nested"}});
        assert_eq!(
            parts(worker_error(400, Some(&nested))),
            (Some("a.b".into()), Some("nested".into()), None)
        );
        let flat = json!({"_tag": "Unavailable", "code": "do.reset", "message": "cpu limit", "retryable": true});
        assert_eq!(
            parts(worker_error(503, Some(&flat))),
            (Some("do.reset".into()), Some("cpu limit".into()), Some(true))
        );
        assert_eq!(parts(worker_error(500, Some(&json!({"x": 1})))), (None, None, None));
        assert_eq!(parts(worker_error(500, None)), (None, None, None));
    }
}

#[cfg(test)]
#[path = "http_seeded_tests.rs"]
mod seeded_tests;
