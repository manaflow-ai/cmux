//! Shared cmux platform HTTP client, credential reading, and refusal formatting
//! used by `cmux-tui-lib`, `cmux-tui-link`, `cmux-tui-remote-host`, and `cmux-tui-devices`.

use std::io::BufRead;
use std::path::PathBuf;
use std::time::Duration;

use cmux_cloud_machine::refusals;
use serde_json::{Value, json};

pub const DEFAULT_ORIGIN: &str = cmux_cloud_environment::PRODUCTION_PLATFORM;
pub const API_TOKEN_ENV: &str = "CMUX_TOKEN";
pub const ACCESS_TOKEN_ENV: &str = "CMUX_CLOUD_ACCESS_TOKEN";

/// The caller's own cmux credential from the environment: `CMUX_CLOUD_ACCESS_TOKEN`, else
/// `CMUX_TOKEN` (an API token, or an access token exported from `cmux auth token`). `None` when
/// neither holds one; the command then asks the signed-in app.
pub fn env_credential(env: impl Fn(&str) -> Option<String>) -> Option<String> {
    [ACCESS_TOKEN_ENV, API_TOKEN_ENV]
        .into_iter()
        .find_map(|key| env(key).map(|v| v.trim().to_owned()).filter(|v| !v.is_empty()))
}

/// One `auth.token` answer for a process of this cmux (the link's Cloud tunnel):
/// the token, the team it acts in and the cmux API that issued it.
pub struct AppToken {
    pub token: zeroize::Zeroizing<String>,
    pub team: String,
    pub api_origin: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Auth {
    pub platform: Option<String>,
    pub token_file: Option<PathBuf>,
    pub token_stdin: bool,
    /// Sign in with the app's session (`auth.token`, the token `cmux auth token` prints) even on a
    /// plain `machine add`, which otherwise opens the app's Add Machine card.
    pub app_session: bool,
}

/// A failed verb: a stable code and a message that holds no secret.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    pub code: &'static str,
    pub message: String,
    pub exit: i32,
}

impl Failure {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self { code, message: message.into(), exit: 1 }
    }

    pub fn usage(message: impl Into<String>) -> Self {
        Self { code: "usage.invalid", message: message.into(), exit: 2 }
    }

    pub fn naming_server(mut self, origin: &str) -> Self {
        if self.code.ends_with(".unavailable") && self.message.contains(" on this server") {
            self.message = self.message.replacen(" on this server", &format!(" on {origin}"), 1);
        }
        self
    }
}

/// The caller's cmux credential: stdin, then the file, then the environment.
/// `None` when no way names one. Errors name neither the file's path nor its
/// contents (a pasted secret could be in either).
pub fn read_credential(
    auth: &Auth,
    env: &dyn Fn(&str) -> Option<String>,
    stdin: &mut dyn BufRead,
) -> Result<Option<String>, String> {
    let raw = if auth.token_stdin {
        let mut line = String::new();
        stdin
            .read_line(&mut line)
            .map_err(|e| format!("the credential on stdin could not be read ({:?})", e.kind()))?;
        line
    } else if let Some(path) = &auth.token_file {
        std::fs::read_to_string(path)
            .map_err(|e| format!("the --cloud-token-file could not be read ({:?})", e.kind()))?
    } else {
        return Ok(env_credential(env));
    };
    let credential = raw.trim().to_owned();
    if credential.is_empty() {
        return Err("the cmux credential is empty".into());
    }
    Ok(Some(credential))
}

/// The cmux credential `cmux device …` signs in with: `--cloud-token-stdin`, else
/// `--cloud-token-file`, else `CMUX_CLOUD_ACCESS_TOKEN`; `None` when none is given.
pub fn device_credential(
    token_file: Option<PathBuf>,
    token_stdin: bool,
) -> Result<Option<String>, String> {
    let auth = Auth { platform: None, token_file, token_stdin, app_session: false };
    read_credential(&auth, &|key: &str| std::env::var(key).ok(), &mut std::io::stdin().lock())
}

/// `--platform`, else `CMUX_PLATFORM_ORIGIN` (or its alias `CMUX_PLATFORM_URL`), else the
/// production platform; https only.
pub fn platform_origin(
    flag: Option<&str>,
    env: &dyn Fn(&str) -> Option<String>,
) -> Result<String, String> {
    let raw = flag
        .map(str::to_owned)
        .filter(|raw| !raw.trim().is_empty())
        .or_else(|| cmux_cloud_client::backend::platform_origin_from(env))
        .unwrap_or_else(|| DEFAULT_ORIGIN.to_owned());
    cmux_cloud_api::session::secure_origin(raw.trim())
        .map_err(|message| message.replace("the cmux API", "the cmux platform"))
}

/// The cmux platform, as one signed-in caller.
pub struct Platform {
    pub origin: String,
    pub credential: String,
    team: Option<String>,
    client: reqwest::Client,
    runtime: tokio::runtime::Runtime,
    timeout: Duration,
}

/// Why a platform call failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CallError {
    Status { status: u16, code: &'static str, facts: Option<refusals::Facts> },
    Unreachable(String),
    Unreadable(u16),
}

impl CallError {
    /// The failure for a call on `what`; a 404 on the join routes means they are off here.
    pub fn failure(&self, what: &str) -> Failure {
        match self {
            Self::Status { status: 404, .. } => Failure::new(
                "machine_join.unavailable",
                "joining isn't available on this server yet (it answered 404)",
            ),
            Self::Status { status: 503, code: "machine.join.unavailable", .. } => Failure::new(
                "machine_join.unavailable",
                "joining isn't available on this server yet (it answered 503)",
            ),
            Self::Status { status: 401, code, .. } => Failure::new(
                "machine_join.unauthorized",
                format!(
                    "the cmux platform did not accept your sign-in ({})",
                    format!("401 {code}").trim_end()
                ),
            ),
            Self::Status { status, code, facts } => Failure::new(
                "machine_join.refused",
                format!(
                    "the cmux platform refused {what}: {}{}",
                    format!("{status} {code}").trim_end(),
                    refusal_reason(code, facts.as_ref())
                ),
            ),
            Self::Unreachable(reason) => Failure::new(
                "machine_join.unreachable",
                format!("the cmux platform did not answer: {reason}"),
            ),
            Self::Unreadable(status) => Failure::new(
                "machine_join.unreadable",
                format!("the cmux platform answered {status} with no readable body"),
            ),
        }
    }
}

impl Platform {
    pub fn new(origin: String, credential: String, timeout: Duration) -> Result<Self, Failure> {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let internal = |e: &dyn std::fmt::Display| Failure::new("internal", e.to_string());
        let mut rt = tokio::runtime::Builder::new_current_thread();
        let runtime = rt.enable_all().build().map_err(|e| internal(&e))?;
        let space =
            cmux_build_space::headers().map_err(|e| Failure::new("build_space", e.to_string()))?;
        let client = cmux_egress::client_builder("cmux_tui::cli::machine_join")
            .connect_timeout(timeout.min(Duration::from_secs(10)))
            .default_headers(space)
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(concat!("cmux/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|e| internal(&e))?;
        Ok(Self { origin, credential, team: None, client, runtime, timeout })
    }

    /// Pin session-authenticated requests to the team selected by the native app.
    pub fn with_team(mut self, team: Option<String>) -> Self {
        self.team = team;
        self
    }

    pub fn origin(&self) -> &str {
        &self.origin
    }

    pub fn runtime(&self) -> &tokio::runtime::Runtime {
        &self.runtime
    }

    pub async fn call(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Value>,
    ) -> Result<Value, CallError> {
        self.call_with_timeout(method, path, body, self.timeout).await
    }

    pub async fn call_with_timeout(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Value>,
        timeout: Duration,
    ) -> Result<Value, CallError> {
        let mut request = self
            .client
            .request(method, format!("{}{path}", self.origin))
            .bearer_auth(&self.credential)
            .header(reqwest::header::ACCEPT, "application/json")
            .timeout(timeout);
        if let Some(body) = body {
            request = request.json(&body);
        }
        if let Some(team) = &self.team {
            request = request.header("x-cmux-team", team.as_str());
        }
        let response = request
            .send()
            .await
            .map_err(|e| CallError::Unreachable(e.without_url().to_string()))?;
        let status = response.status().as_u16();
        let retry_after = response
            .headers()
            .get(reqwest::header::RETRY_AFTER)
            .and_then(|value| value.to_str().ok())
            .map(str::to_owned);
        let bytes = response.bytes().await.map_err(|_| CallError::Unreadable(status))?;
        let parsed: Option<Value> = if bytes.iter().all(u8::is_ascii_whitespace) {
            Some(Value::Null)
        } else {
            serde_json::from_slice(&bytes).ok()
        };
        if (200..300).contains(&status) {
            return parsed.ok_or(CallError::Unreadable(status));
        }
        let parsed = parsed.unwrap_or_default();
        let code = parsed
            .get("code")
            .or_else(|| parsed.get("error").and_then(|e| e.get("code")))
            .and_then(Value::as_str);
        let code = known_code(code);
        let facts = Some(refusals::Facts::read(Some(&parsed), retry_after.as_deref()));
        Err(CallError::Status { status, code, facts })
    }

    pub async fn credentials_async(&self) -> Result<Vec<Value>, CallError> {
        let body = self.call(reqwest::Method::GET, "/v1/machines/credentials", None).await?;
        entries(body).ok_or(CallError::Unreadable(200))
    }

    pub fn mesh_daemons(&self, daemon_id: &str) -> Result<Vec<String>, CallError> {
        let path = format!("/v1/mesh/sessions?daemonId={daemon_id}");
        let body = self.runtime.block_on(self.call(reqwest::Method::GET, &path, None))?;
        let daemons =
            body.get("daemons").and_then(Value::as_array).ok_or(CallError::Unreadable(200))?;
        Ok(daemons
            .iter()
            .filter_map(|d| d.get("daemonId").and_then(Value::as_str))
            .map(str::to_owned)
            .collect())
    }

    pub fn request(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Value>,
    ) -> Result<Value, CallError> {
        self.runtime.block_on(self.call(method, path, body))
    }

    pub fn post(&self, path: &str, body: Value) -> Result<Value, CallError> {
        self.runtime.block_on(self.call(reqwest::Method::POST, path, Some(body)))
    }

    pub fn delete(&self, path: &str) -> Result<Value, CallError> {
        self.runtime.block_on(self.call(reqwest::Method::DELETE, path, None))
    }

    pub fn get_with_timeout(&self, path: &str, timeout: Duration) -> Result<Value, CallError> {
        self.runtime.block_on(self.call_with_timeout(reqwest::Method::GET, path, None, timeout))
    }

    pub fn credentials(&self) -> Result<Vec<Value>, CallError> {
        self.runtime.block_on(self.credentials_async())
    }

    pub fn mint(&self, body: Value) -> Result<Value, CallError> {
        self.runtime.block_on(self.call(
            reqwest::Method::POST,
            "/v1/machines/join-tokens",
            Some(body),
        ))
    }

    pub fn act(&self, machine_id: &str, action: &str) -> Result<Value, CallError> {
        let path = format!("/v1/machines/credentials/{machine_id}/{action}");
        self.runtime.block_on(self.call(reqwest::Method::POST, &path, Some(json!({}))))
    }
}

/// The list in a credentials answer: an array, or one under `credentials`, `machines` or `items`.
pub fn entries(body: Value) -> Option<Vec<Value>> {
    match body {
        Value::Array(rows) => Some(rows),
        Value::Object(mut object) => {
            ["credentials", "machines", "items"].iter().find_map(|key| match object.remove(*key) {
                Some(Value::Array(rows)) => Some(rows),
                _ => None,
            })
        }
        _ => None,
    }
}

const KNOWN_CODES: &[&str] = &[
    "lease.not_found",
    "reservation.expired",
    "reservation.terminal",
    "reservation.bound",
    "reservation.not_ready",
    "reservation.unavailable",
    "reservation.owner",
    "auth.unauthenticated",
    "auth.forbidden",
    "auth.sso_required",
    "team.not_member",
    "policy.refused",
    "validation.invalid",
    "machine.not_found",
    "machine.unauthorized",
    "machines.not_found",
    "machine.revoked",
    "join.expired",
    "join.used",
    "join.malformed",
    "join.rate_limited",
    "owner.unreachable",
    "rate_limited",
    "machine.join.unavailable",
    "machine.join.not_found",
    "machine.vault_personal_only",
    "vault.not_found",
    "vault.invalid",
    "vault.too_large",
    "vault.no_entry",
    "vault.invalid_hosts",
    "vault.model_key_proxy_only",
    "vault.tailnet_node_missing",
    "vault.tailnet_node_conflict",
    "vault.tailnet_node_open_failed",
    "vault.tailnet_holder_conflict",
    "vault.invalid_holder",
    "cloud_environment.not_found",
    "machine.conflict",
    "machine.unavailable",
    "machine.placement_unavailable",
    "machine.provider_unavailable",
    "workspace_machine.unconfigured",
    "workspace_machine.not_admitted",
    "workspace_machine.machine_taken",
    "workspace_machine.machine_gone",
    "cloud.plan.required",
    "machine.turn_machine_conflict",
    "machine.turn_generation_conflict",
    "machine.turn_busy",
    "workspace_machine.fleet_machine",
    "cloud.carrier_unavailable",
    "cloud.machine.not_found",
    "cloud.carrier_mismatch",
    "trigger.invalid",
    "trigger.unauthorized",
    "trigger.forbidden",
    "trigger.not_found",
    "trigger.conflict",
    "trigger.unavailable",
    "trigger.workspace_mismatch",
    "bad_request",
    "unauthorized",
    "not_found",
    "gone",
    "conflict",
    "unavailable",
    "forbidden",
];

/// `: <why>` for a refusal of the platform's Cloud table that has a reason of its own.
pub fn refusal_reason(code: &str, facts: Option<&refusals::Facts>) -> String {
    facts
        .and_then(|facts| refusals::reason(code, facts))
        .map(|reason| format!(": {reason}"))
        .unwrap_or_default()
}

pub fn known_code(code: Option<&str>) -> &'static str {
    code.and_then(|c| {
        KNOWN_CODES.iter().copied().find(|known| *known == c).or_else(|| refusals::platform_code(c))
    })
    .unwrap_or("")
}
