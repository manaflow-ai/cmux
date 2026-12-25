//! Server-verified 3-tier feature flags (`/v1/me/flags`): `GET`, `PATCH`, and `DELETE`.

use std::{collections::BTreeMap, time::Duration};

use reqwest::Method;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::session::redact;

const MAX_BODY: usize = 256 * 1024;
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MeFlagDefinition {
    pub key: String,
    #[serde(rename = "type")]
    pub flag_type: String,
    #[serde(default)]
    pub allowed_values: Vec<String>,
    pub default_value: Value,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub staff_overridable: bool,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MeFlagsResponse {
    pub effective: BTreeMap<String, Value>,
    pub staff_eligible: bool,
    #[serde(default)]
    pub personal_overrides: BTreeMap<String, Value>,
    #[serde(default)]
    pub definitions: Vec<MeFlagDefinition>,
    #[serde(default)]
    pub sources: Option<BTreeMap<String, String>>,
}
impl MeFlagsResponse {
    pub fn normalized(mut self) -> Self {
        if !self.staff_eligible {
            self.personal_overrides.clear();
            self.sources = None;
        }
        self
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MeFlagsError {
    pub status: u16,
    pub code: String,
    pub message: String,
}
impl MeFlagsError {
    pub fn from_http(status: u16, body: &str, bearer: &str) -> Self {
        let v = serde_json::from_str::<Value>(body).ok();
        let e = v.as_ref().and_then(|x| x.get("error").filter(|y| y.is_object())).or(v.as_ref());
        let code = e.and_then(|x| x.get("code")).and_then(Value::as_str).map(str::to_owned);
        let raw = e.and_then(|x| x.get("message")).and_then(Value::as_str);
        let message = match (status, code.as_deref(), raw) {
            (403, Some("flags.staff_required"), None) => "requires verified @cmux.com staff".into(),
            (401, _, None) => "sign-in rejected; run `cmux login`".into(),
            (404, _, _) => "feature flags unavailable on this deployment (404)".into(),
            (_, _, Some(m)) => redact(m, "", bearer),
            _ => format!("HTTP {status}"),
        };
        Self { status, code: code.unwrap_or_else(|| format!("flags.http_{status}")), message }
    }
    pub fn is_staff_required(&self) -> bool {
        self.status == 403 && self.code == "flags.staff_required"
    }
}
pub type MeFlagsResult = Result<MeFlagsResponse, MeFlagsError>;
pub async fn fetch_me_flags(origin: &str, bearer: &str, team: Option<&str>) -> MeFlagsResult {
    send(Method::GET, origin, bearer, team, None).await
}
pub async fn patch_me_flags(
    origin: &str,
    bearer: &str,
    team: Option<&str>,
    ov: &BTreeMap<String, Value>,
) -> MeFlagsResult {
    send(Method::PATCH, origin, bearer, team, Some(json!({ "overrides": ov }))).await
}
pub async fn reset_me_flags(origin: &str, bearer: &str, team: Option<&str>) -> MeFlagsResult {
    send(Method::DELETE, origin, bearer, team, None).await
}
async fn send(
    m: Method,
    origin: &str,
    bearer: &str,
    team: Option<&str>,
    body: Option<Value>,
) -> MeFlagsResult {
    let base = origin.trim().trim_end_matches('/');
    let mk =
        |s, c: &str, msg: &str| MeFlagsError { status: s, code: c.into(), message: msg.into() };
    let u = (!base.bytes().any(|b| b.is_ascii_control()))
        .then(|| reqwest::Url::parse(base).ok())
        .flatten()
        .ok_or_else(|| mk(400, "flags.invalid", "invalid origin"))?;
    let host = u.host_str().unwrap_or("").trim_end_matches('.');
    let local = matches!(host, "127.0.0.1" | "localhost" | "::1" | "[::1]");
    let ok = !host.is_empty()
        && matches!(u.path(), "" | "/")
        && u.username().is_empty()
        && u.password().is_none()
        && u.query().is_none()
        && u.fragment().is_none()
        && (u.scheme() == "https" || (u.scheme() == "http" && local));
    if !ok {
        return Err(mk(400, "flags.invalid", "origin must be bare https (or loopback http)"));
    }
    cmux_egress::allow_named(base);
    let te = |s: String| mk(0, "flags.transport", &redact(&s, "", bearer));
    let sp = cmux_build_space::headers().map_err(|e| te(e.to_string()))?;
    let http = cmux_egress::client_builder("cmux_cloud_api::me_flags")
        .default_headers(sp)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(|e| te(e.to_string()))?;
    let mut req = http
        .request(m, format!("{base}/v1/me/flags"))
        .bearer_auth(bearer)
        .header("accept", "application/json");
    if let Some(t) = team.map(str::trim).filter(|t| !t.is_empty()) {
        req = req.header("x-cmux-team", t);
    }
    if let Some(p) = body {
        req = req.json(&p);
    }
    let mut res = req.send().await.map_err(|e| te(e.to_string()))?;
    let status = res.status().as_u16();
    if res.content_length().is_some_and(|n| n > MAX_BODY as u64) {
        return Err(te("response too large".into()));
    }
    let mut bytes = Vec::new();
    while let Some(c) = res.chunk().await.map_err(|e| te(e.to_string()))? {
        if bytes.len() + c.len() > MAX_BODY {
            return Err(te("response too large".into()));
        }
        bytes.extend_from_slice(&c);
    }
    let text = String::from_utf8_lossy(&bytes);
    if !(200..300).contains(&status) {
        return Err(MeFlagsError::from_http(status, &text, bearer));
    }
    serde_json::from_str::<MeFlagsResponse>(&text)
        .map(MeFlagsResponse::normalized)
        .map_err(|e| te(e.to_string()))
}
