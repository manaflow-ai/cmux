//! NEXT Cloud's API calls, one library for the cmux daemon's `cloud.*` ops (cmux-tui-core
//! `server/cloud_api.rs`) and the cmux CLI (`cmux cloud api`, which sends its request to the
//! daemon): a machine's SCP route, domains, publications, the person's hand-offs and acpmux
//! routes, previews and a machine's files and exec. The macOS app sent these from Swift
//! (`CloudDaemon`, `CloudOwnerAPIClient`); the requests, their deadlines, the hand-off paging
//! and every refusal's reading live here. Sandboxed Runs are the daemon's own ([`sandbox`]): a
//! Cloud chat on a machine made for the task, never classic Cloud's Run API.
//!
//! A call is a [`Request`]: its name (`call`, one of [`CALLS`]), the API's base URL, the auth
//! (`stack|owner|worker`), the caller's `credential` (and classic's `refresh`), the `team`, the
//! `app_version`, `local_only` and the call's `args`. Credentials come with each call and are
//! never kept, logged or put in a URL.
//!
//! `machine.io` is a machine's exec or file operation (its `args` are [`machine_io::Request`]'s
//! fields: `op`, `machine`, `path`, …): a Worker machine's runs [`machine_io`]'s logic; a `stack`
//! one is refused before any request. `machine.chat_access` and `machine.share_chat` are
//! cmux-platform's `/v1/machines/{id}/chat-access` and `/v1/machines/{id}/chat-grants/{user}`
//! (who may start app chats on a team machine, and Share with Me; [`chat`]); a `stack` call is
//! refused before any request. `vm.scp_endpoint` is cmux-platform's
//! `/v1/cloud/machines/{id}/ssh-endpoint` and `machine.setup_desktop` its
//! `/v1/cloud/machines/{id}/desktop` (a `stack` call of either is refused before any request).
//! `vm.agent_key_create` is the cmux VM API's agent key mint (`POST /v1/agent-keys`, [`vm_agent_key`]).
//!
//! Classic cmux.com's `/api/vm` is gone from NEXT: the tunnel and firewall calls
//! ([`NOT_ON_THIS_CLOUD`]) have no cmux-platform route yet, so each answers a 501
//! `cloud.not_available` at once and sends nothing.
//!
//! `owner.acpmux_keyed_start` takes the person key as raw bytes beside the request (exactly
//! `args.key_length` of them), so the key is never part of a JSON value here.
//!
//! `machine.chat_secrets` takes a chat's secrets the same way (exactly `args.body_length` bytes of
//! cmux-platform's `/v1/machines/{id}/chat-secrets` body), so a value is never part of a JSON value
//! here ([`chat_secrets`]); a `stack` call is refused before any request.
//!
//! `machine.fork` is cmux-platform's `POST /v1/machines/{id}/fork`: a running copy of a Cloud
//! machine, memory and disk, that a new session or sub-agent is placed on ([`machine_fork`]).
//!
//! `machine.chief_resize` moves a Chief's own machine up the Chief ladder over cmux-platform's
//! `cloud.machine.resize` ([`chief_resize`]).
//!
//! `owner.fork_run` is cmux-platform's fork runs (`args.verb`: `start`, `get` or `select`;
//! [`fork_runs`]): one machine captured once, one copy-on-write child per harness, one kept.
//!
//! [`auto_sessions`] is not a call of [`perform`]: it is Auto mode's store as the owner, a typed
//! client (`cmux_auto_session::AutoCloud`) the acpmux daemon holds while a chat has Auto on.
//!
//! `owner.op` is the feed's own `POST /v1/ops` or `/v1/read` (`args.route`) with `args.body` as
//! sent, as the person's session or this Mac's install token: it answers `{status, reply}` for
//! every status, and the app reads the reply (`FeedService`, `FeedInstallPrincipal`).
//!
//! `artifacts.read` is the Artifacts page's read of cmux-platform's `/v1/artifacts/{tree,history,file}`
//! as the person's session: it answers `{status, content_type, commit, size, body_base64}` for
//! every status ([`artifacts`]); a `stack` call is refused before any request.
//!
//! `owner.turn_checkpoint`, `owner.turn_rewind` and `owner.turns` are a Cloud chat's "back to
//! before this turn": whole-machine turn checkpoints on cmux-platform (`turns.rs`).
//!
//! `owner.slack` and `owner.slack_awake` are Settings' Slack page: the connection, its install
//! link, a bot of the person's own and a Chief's Slack awake time (`slack.rs`).
//!
//! `owner.account` is the Cloud control plane's four account routes (`args.method`, `args.path`:
//! the plan's included models, the data tier's switch, the account's usage and a credit pack's
//! payment page), on Cloud's mount of the API: it answers `{status, body}` for every status, and
//! the app reads a refusal ([`account`]).
//!
//! `owner.flags` is cmux-next's feature flags: the evaluation, its exposures and product events,
//! answered as `{status, body}`. It is the one call that runs signed out (an empty credential
//! sends no `Authorization`; [`flags`]).
//!
//! An answer is `Ok(body)` or a [`Failure`]; [`answer_line`] writes `{"ok": true, "body": B}` or
//! `{"ok": false, "error": E}`, where `E.kind` is `timed_out` (with `path`), `transport`
//! (`message`), `no_backend`, `http` (`status`, `code`, `message`, `action`, `trace_id`),
//! `plan_required` (`message`, `upgrade_url`, `plan`) or `decoding` (`message`): the app's
//! `CloudAPIError` cases one for one.
//!
//! Auth: `stack` is classic cmux.com's, which no call sends to any more (a call under it is
//! refused before any request): the Stack access token as the bearer, the refresh token in `X-Stack-Refresh-Token`, the team in `X-Cmux-Team-Id`. `owner` is
//! the cmux API Worker's person routes: `Authorization` and `x-cmux-team` only, plus `owner.op`'s
//! `x-cmux-client-version` (the app's version, no secret; the Worker's invocation log records
//! every other header and the URL, so nothing else may carry a key).
//! `worker` is the platform's machine routes through the generated client, `previews.*` and the
//! publication calls (`vm.domains`, `vm.publications`, `vm.provision_api`,
//! `vm.publication_api_keys`, `vm.revoke_publication_api_key`) among them. No redirect is followed
//! and nothing is cached.

#![cfg(unix)]

mod account;
mod artifacts;
pub mod background;
mod chat;
mod chat_secrets;
pub mod chief_machine;
pub mod chief_resize;
pub mod chief_turn;
mod flags;
mod fork_runs;
mod http;
mod machine;
pub mod machine_destroy;
pub mod machine_fork;
pub mod machine_io;
pub mod machine_resume;
mod machines_v3;
#[cfg(test)]
mod machines_v3_tests;
pub mod me_flags;
#[cfg(test)]
mod me_flags_tests;
mod network;
mod owner;
mod previews;
pub mod sandbox;
pub mod session;
mod slack;
mod turns;
mod vm_agent_key;

use serde_json::{Map, Value, json};
use zeroize::Zeroizing;

use http::Http;
pub use http::{Auth, Failure};

/// The largest answer body read from any service (a 2xx or a refusal), and the largest answer a
/// call gives. Larger is a transport failure, refused while reading, so a service that streams
/// a huge body costs at most this much memory.
pub const MAX_ANSWER_BYTES: usize = 16 * 1024 * 1024;
use session::redact;

pub const CLOUD_BACKEND_REQUEST_HEADER: &str = "X-Cmux-Cloud-Backend";
pub const CLOUD_BACKEND_RESOLVED_HEADER: &str = "X-Cmux-Resolved-Cloud-Backend";
pub const CLOUD_COHORT_REASON_HEADER: &str = "X-Cmux-Cloud-Cohort-Reason";

/// Parses `"v1"` or `"v3"` (case-insensitive); empty or unrecognized values fail closed to `None`.
pub fn parse_cloud_backend(raw: Option<&str>) -> Option<&'static str> {
    let trimmed = raw?.trim();
    if trimmed.eq_ignore_ascii_case("v1") {
        Some("v1")
    } else if trimmed.eq_ignore_ascii_case("v3") {
        Some("v3")
    } else {
        None
    }
}

pub fn is_cloud_vm_call(call: &str) -> bool {
    call.starts_with("machine.") || call.starts_with("vm.")
}

pub fn allows_debug_cloud_backend_override() -> bool {
    cfg!(debug_assertions) || matches!(cmux_build_space::process(), Ok(Some(_)))
}

/// The backend a machine call names to `api`. Only an address known as development or staging is
/// told one; production, and any address this build does not know, gets the request without it.
pub fn effective_cloud_backend_with_gate(
    raw: Option<&str>,
    api: &str,
    call: &str,
    allow_debug_override: bool,
) -> Option<&'static str> {
    // The API's address may carry a path prefix, which says nothing about the backend.
    let known = || {
        reqwest::Url::parse(api.trim()).is_ok_and(|url| {
            let origin = url.origin().ascii_serialization();
            cmux_cloud_environment::is_development_or_staging_origin(&origin)
        })
    };
    (allow_debug_override && is_cloud_vm_call(call) && known())
        .then(|| parse_cloud_backend(raw))
        .flatten()
}

pub fn effective_cloud_backend(raw: Option<&str>, api: &str, call: &str) -> Option<&'static str> {
    effective_cloud_backend_with_gate(raw, api, call, allows_debug_cloud_backend_override())
}

/// The machine calls with a route on Cloud v3: a call joins this list with its route.
const ON_CLOUD_V3: &[&str] = &[machines_v3::READ, machines_v3::CHANGE];

/// The refusal of a machine call that would not reach Cloud v3 though a development build chose it:
/// the call has no route there, or `api` is an address no backend is named to. Without it the call
/// runs on the default backend and nobody is told. None for a build that chose no backend, and for
/// a released build, which has no such choice.
pub fn refused_on_cloud_v3(raw: Option<&str>, api: &str, call: &str) -> Option<Failure> {
    refused_on_cloud_v3_with_gate(raw, api, call, allows_debug_cloud_backend_override())
}

/// The refusal of a call that copies files while an administrator turns file transfer off.
pub fn file_transfer_refused() -> Failure {
    Failure::http(
        403,
        Some("policy.file_transfer_disabled".to_owned()),
        Some("File transfer is turned off by your organization.".to_owned()),
    )
}

/// The refusal of a call that saves an AI provider key while an administrator turns that off.
pub fn credential_upload_refused() -> Failure {
    Failure::http(
        403,
        Some("policy.credential_upload_disabled".to_owned()),
        Some("Saving AI provider keys to cmux is turned off by your organization.".to_owned()),
    )
}

fn refused_on_cloud_v3_with_gate(
    raw: Option<&str>,
    api: &str,
    call: &str,
    allow_debug_override: bool,
) -> Option<Failure> {
    let chosen = allow_debug_override && parse_cloud_backend(raw) == Some("v3");
    if !chosen || !is_cloud_vm_call(call) {
        return None;
    }
    let (code, message) = if !ON_CLOUD_V3.contains(&call) {
        (
            "cloud.not_available",
            format!("This is not available on Cloud v3 yet ({call}). Nothing was sent."),
        )
    } else if effective_cloud_backend_with_gate(raw, api, call, allow_debug_override).is_none() {
        // The origin alone: an address may carry a name and password.
        let address = reqwest::Url::parse(api.trim())
            .map_or_else(|_| "this address".to_owned(), |url| url.origin().ascii_serialization());
        (
            "cloud.backend_not_for_address",
            format!(
                "Cloud v3 was chosen, but {address} is not an address a development build may name \
                 it to. Nothing was sent."
            ),
        )
    } else {
        return None;
    };
    Some(Failure::http(501, Some(code.to_owned()), Some(message)))
}

pub(crate) fn diagnostics_from_headers(
    headers: &reqwest::header::HeaderMap,
    status_code: u16,
) -> Option<CloudBackendDiagnostics> {
    let resolved = parse_cloud_backend(
        headers.get("x-cmux-resolved-cloud-backend").and_then(|v| v.to_str().ok()),
    )?;
    let cohort_reason = headers
        .get("x-cmux-cloud-cohort-reason")
        .and_then(|v| v.to_str().ok())
        .map(|r| r.trim().to_owned())
        .filter(|r| !r.is_empty());
    Some(CloudBackendDiagnostics {
        resolved_backend: resolved.to_owned(),
        cohort_reason,
        status_code,
    })
}

/// Server-reported Cloud backend resolution captured from response headers.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct CloudBackendDiagnostics {
    pub resolved_backend: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cohort_reason: Option<String>,
    pub status_code: u16,
}

/// One call as the app sends it.
#[derive(Debug, Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub call: String,
    pub api: String,
    pub auth: Auth,
    pub credential: String,
    #[serde(default)]
    pub refresh: Option<String>,
    #[serde(default)]
    pub team: Option<String>,
    #[serde(default)]
    pub app_version: Option<String>,
    /// The build points at a loopback backend: a refused connection is `no_backend`.
    #[serde(default)]
    pub local_only: bool,
    /// Debug-only Cloud VM backend cohort override (`"v1"` or `"v3"`). Unrecognized values fail closed.
    #[serde(default)]
    pub cloud_backend: Option<String>,
    #[serde(default)]
    pub args: Map<String, Value>,
}

/// The request object and, after its line, the raw bytes a keyed start sends.
pub fn parse(input: &[u8]) -> Result<(Request, Zeroizing<Vec<u8>>), String> {
    let mut parts = input.splitn(2, |&b| b == b'\n');
    let (head, tail) = (parts.next().unwrap_or_default(), parts.next().unwrap_or_default());
    let mut head: Map<String, Value> = serde_json::from_slice(head)
        .map_err(|_| "the request is not a cloud api request".to_owned())?;
    // An app built before classic Cloud's Runs were deleted still sends its classic session
    // (`classic`, `classic_unread`) beside a Runs call; no call reads it, so it is dropped here.
    head.remove("classic");
    head.remove("classic_unread");
    let mut request: Request = serde_json::from_value(Value::Object(head))
        .map_err(|_| "the request is not a cloud api request".to_owned())?;
    request.credential = request.credential.trim().to_owned();
    request.api = request.api.trim().to_owned();
    Ok((request, Zeroizing::new(tail.to_vec())))
}

/// Runs one call.
pub async fn perform(request: &Request, tail: Zeroizing<Vec<u8>>) -> Result<Value, Failure> {
    perform_with_diagnostics(request, tail).await.0
}

/// Runs one call and returns any valid `X-Cmux-Resolved-Cloud-Backend` diagnostic reported by the server.
pub async fn perform_with_diagnostics(
    request: &Request,
    tail: Zeroizing<Vec<u8>>,
) -> (Result<Value, Failure>, Option<CloudBackendDiagnostics>) {
    if let Some(refusal) =
        refused_on_cloud_v3(request.cloud_backend.as_deref(), &request.api, &request.call)
    {
        return (Err(refusal), None);
    }
    // The GitHub App status, repository list and clone token send Authorization alone: their team
    // is in the query or the body. The feature flags send no team: the app's flags are the
    // install's and the person's, never a team's. Connect GitHub names its team in the team header, as every op
    // does: `team` when given, else the request's.
    let http = match request.call.as_str() {
        "owner.github_app" | "owner.github_repos" | "owner.github_clone_token" | "owner.flags" => {
            Http::new(&Request { team: None, ..request.clone() })
        }
        "owner.github_connect" if request.args.contains_key("team") => {
            let team = match text(&request.args, "team").and_then(owner::team_id) {
                Ok(team) => team,
                Err(err) => return (Err(err), None),
            };
            Http::new(&Request { team: Some(team.to_owned()), ..request.clone() })
        }
        _ => Http::new(request),
    };
    let http = match http {
        Ok(http) => http,
        Err(err) => return (Err(err), None),
    };
    let args = &request.args;
    if request.call == "machine.io" {
        if request.auth == Auth::Stack {
            return (Err(not_on_this_cloud("machine.io")), None);
        }
        return machine::worker_with_diagnostics(request).await;
    }
    let result = match request.call.as_str() {
        "machine.chief_start" => chief_machine::perform(request, &http, &tail).await,
        "machine.chief_resize" => chief_resize::perform(request, &http).await,
        "machine.fork" if request.auth == Auth::Stack => Err(not_on_this_cloud("machine.fork")),
        "machine.fork" => machine_fork::fork_machine(request, args).await,
        call if chat::CALLS.contains(&call) && request.auth == Auth::Stack => {
            Err(not_on_this_cloud(call))
        }
        call if chat::CALLS.contains(&call) => chat::run(request, call, args).await,
        chat_secrets::CALL if request.auth == Auth::Stack => {
            Err(not_on_this_cloud(chat_secrets::CALL))
        }
        chat_secrets::CALL => chat_secrets::run(request, args, tail).await,
        "artifacts.read" if request.auth == Auth::Stack => Err(not_on_this_cloud("artifacts.read")),
        "artifacts.read" => artifacts::read(&http, args).await,
        machines_v3::READ => machines_v3::read(&http, args).await,
        machines_v3::CHANGE => machines_v3::change(&http, args).await,
        "vm.networks" => network::networks(&http, request.auth).await,
        "vm.scp_endpoint" => machine::scp_endpoint(&http, args).await,
        "vm.agent_key_create" => vm_agent_key::create(&http, args).await,
        "machine.setup_desktop" => machine::setup_desktop(&http, args).await,
        call if previews::PUBLICATION_CALLS.contains(&call) => {
            previews::publications(request, call, args).await
        }
        call if NOT_ON_THIS_CLOUD.contains(&call) => Err(not_on_this_cloud(call)),
        // The daemon's own Runs ([`sandbox::Engine`]): never an HTTP call.
        call if call.starts_with("runs.") => Err(Failure::Transport(format!(
            "{call} is the cmux daemon's own sandboxed Run; send it to the daemon"
        ))),
        "owner.acpmux_keyed_start" => owner::keyed_start(&http, args, tail).await,
        "owner.slack" => slack::slack(&http, args).await,
        "owner.slack_awake" => slack::slack_awake(&http, args).await,
        "owner.account" => account::run(&http, args).await,
        "owner.flags" => flags::run(&http, args).await,
        "owner.turn_checkpoint" | "owner.turn_rewind" | "owner.turns" => {
            turns::run(&http, request.call.as_str(), args).await
        }
        call if call.starts_with("owner.") => owner::run(&http, call, args).await,
        call if call.starts_with("previews.") => previews::run(request, call, args).await,
        other => Err(Failure::Transport(format!("no cloud api call {other:?}"))),
    };
    (result, http.take_diagnostics())
}

/// The calls classic cmux.com's `/api/vm` served that cmux-platform does not yet: each answers
/// [`not_on_this_cloud`] before any request.
pub const NOT_ON_THIS_CLOUD: [&str; 9] = [
    "vm.tunnel_enroll",
    "vm.tunnel_revoke",
    "vm.tunnel_attach",
    "vm.tunnel_detach",
    "vm.tunnel_rotate_key",
    "vm.firewall_list",
    "vm.firewall_get",
    "vm.firewall_create",
    "vm.firewall_delete",
];

/// The refusal of a call this Cloud does not serve: a 501 the caller shows at once.
fn not_on_this_cloud(call: &str) -> Failure {
    Failure::http(
        501,
        Some("cloud.not_available".to_owned()),
        Some(format!("{call} is not available on this Cloud yet")),
    )
}

/// The answer line.
pub fn answer_line(result: &Result<Value, Failure>) -> String {
    answer_line_with_diagnostics(result, None)
}

/// The answer line, optionally attaching server-reported Cloud backend diagnostics when present.
pub fn answer_line_with_diagnostics(
    result: &Result<Value, Failure>,
    diagnostics: Option<&CloudBackendDiagnostics>,
) -> String {
    let mut line = match result {
        Ok(body) => json!({ "ok": true, "body": body }),
        Err(failure) => json!({ "ok": false, "error": failure.json() }),
    };
    if let (Some(diagnostics), Value::Object(object)) = (diagnostics, &mut line) {
        object.insert("cloud_backend_diagnostics".into(), json!(diagnostics));
    }
    line.to_string()
}

/// Every call [`perform`] answers.
pub const CALLS: [&str; 58] = [
    "vm.scp_endpoint",
    "vm.agent_key_create",
    "vm.tunnel_enroll",
    "vm.tunnel_revoke",
    "vm.tunnel_attach",
    "vm.tunnel_detach",
    "vm.tunnel_rotate_key",
    "vm.firewall_list",
    "vm.firewall_get",
    "vm.firewall_create",
    "vm.firewall_delete",
    "vm.networks",
    "vm.domains",
    "vm.publications",
    "vm.provision_api",
    "vm.publication_api_keys",
    "vm.revoke_publication_api_key",
    "runs.create",
    "runs.start",
    "runs.wait",
    "runs.cancel",
    "runs.sandbox",
    "owner.acpmux_person_holds",
    "owner.acpmux_keyed_start",
    "owner.fork_run",
    "owner.handoff_wait",
    "owner.handoffs",
    "owner.handoff_open",
    "owner.handoff_begin_turn",
    "owner.harness_login_copy",
    "owner.github_app",
    "owner.github_repos",
    "owner.github_connect",
    "owner.op",
    "owner.github_complete",
    "owner.github_list",
    "owner.github_clone_token",
    "owner.slack",
    "owner.slack_awake",
    "owner.account",
    "owner.flags",
    "owner.turn_checkpoint",
    "owner.turn_rewind",
    "owner.turns",
    "previews.refresh",
    "previews.create_link",
    "previews.revoke_link",
    "machine.io",
    "machine.chat_access",
    "machine.share_chat",
    "machine.chat_secrets",
    "machine.chief_start",
    "machine.chief_resize",
    "machine.setup_desktop",
    "machine.fork",
    "machine.personal_read",
    "machine.personal_change",
    "artifacts.read",
];

/// A bound past every fixed deadline of a call (the longest, a staged machine read's, is about
/// 330 s; this was classic's snapshot delete, 960 s, and stays as the margin a waiting caller has).
const LONGEST_FIXED_MS: u64 = 960_000;

/// The longest `request` can take before its own deadlines answer it: the bound for a caller that
/// waits on its answer (the CLI on the daemon's reply), which adds its own margin.
pub fn longest(request: &Request) -> std::time::Duration {
    let ms = |name: &str, default: i64| {
        u64::try_from(optional_int(&request.args, name).unwrap_or(default)).unwrap_or(0)
    };
    let call_ms = match request.call.as_str() {
        "runs.sandbox" => ms("timeoutMs", sandbox::DEFAULT_TIMEOUT_MS)
            .saturating_add(ms("teardownMs", sandbox::DEFAULT_TEARDOWN_MS))
            .saturating_add(ms("callsMarginMs", sandbox::DEFAULT_CALLS_MARGIN_MS)),
        "machine.io" => ms("timeout_ms", 0).saturating_add(5_000),
        // A machine's boot, its pairing and its host: each wait is bounded in chief_machine.
        "machine.chief_start" => 1_500_000,
        _ => 0,
    };
    std::time::Duration::from_millis(call_ms.max(LONGEST_FIXED_MS))
}

/// Whether `token` is an install token (`FeedInstallPrincipal.install(ofToken:)`: a JWT whose
/// payload has an `inst` claim), not a person's session. Owner auth carries either (the app's
/// feed sends this Mac's install token); `team.device.policy` answers for the install principal
/// only, and `owner.account` refuses one ([`account`]).
pub fn is_install_token(token: &str) -> bool {
    use base64::Engine as _;
    let mut parts = token.split('.');
    let (Some(_), Some(payload), Some(_), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return false;
    };
    base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload.trim_end_matches('='))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|claims| claims.get("inst").and_then(|inst| inst.as_str()).map(str::len))
        .is_some_and(|len| len > 0)
}

/// A refusal never carries the caller's credentials back (a server or proxy that echoed one).
pub fn scrub(line: String, request: &Request) -> String {
    let ok = serde_json::from_str::<Value>(&line)
        .is_ok_and(|answer| answer.get("ok") == Some(&Value::Bool(true)));
    if ok {
        return line;
    }
    let refresh = request.refresh.as_deref().unwrap_or_default();
    redact(&line, refresh, &request.credential)
}

// MARK: argument readers

/// `value[name]`, or a decoding failure naming `path`.
pub(crate) fn field(mut value: Value, name: &str, path: &str) -> Result<Value, Failure> {
    value
        .get_mut(name)
        .map(Value::take)
        .filter(|v| !v.is_null())
        .ok_or_else(|| Failure::Decoding(format!("{path}: no {name}")))
}

pub(crate) fn text<'a>(args: &'a Map<String, Value>, name: &str) -> Result<&'a str, Failure> {
    args.get(name)
        .and_then(Value::as_str)
        .ok_or_else(|| Failure::Transport(format!("the call needs {name}")))
}

pub(crate) fn optional_text<'a>(args: &'a Map<String, Value>, name: &str) -> Option<&'a str> {
    args.get(name).and_then(Value::as_str)
}

pub(crate) fn optional_int(args: &Map<String, Value>, name: &str) -> Option<i64> {
    args.get(name).and_then(Value::as_i64)
}

#[cfg(test)]
mod cloud_backend_tests;

#[cfg(test)]
mod tests;
