//! The cmux API origin and the caller's credential, checked the way every Cloud call of the
//! CLI checks them (kept from the Cloud machine client session, `cmux vm access`, when Cloud
//! machines were removed).

use std::path::PathBuf;

const API_ENV: &str = "CMUX_CLOUD_API_URL";
const TOKEN_ENV: &str = "CMUX_CLOUD_ACCESS_TOKEN";

/// `https://…`, or `http://` only to this machine (a local API in development); no trailing slash.
/// Errors never echo the URL (it could hold a secret someone pasted into it).
pub(crate) fn secure_origin(raw: &str) -> Result<String, String> {
    let url = reqwest::Url::parse(raw).map_err(|_| "the cmux API is not a URL".to_owned())?;
    if url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || !matches!(url.path(), "" | "/")
    {
        return Err(
            "the cmux API URL must be a bare origin (no user, path, query or fragment)".into()
        );
    }
    let local = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"));
    if url.scheme() != "https" && !(url.scheme() == "http" && local) {
        return Err("the cmux API is not https: a credential never goes over plain http".into());
    }
    Ok(url.origin().ascii_serialization())
}

/// The cmux API origin and the caller's credential, from `--cloud-api` / `CMUX_CLOUD_API_URL`
/// and `--cloud-token-file` / `CMUX_CLOUD_ACCESS_TOKEN` / `CMUX_TOKEN`.
pub(super) fn resolve(
    api: Option<&str>,
    credential_file: Option<&PathBuf>,
    env: impl Fn(&str) -> Option<String>,
) -> Result<(String, String), String> {
    let api = api
        .map(str::to_owned)
        .or_else(|| env(API_ENV))
        .filter(|a| !a.trim().is_empty())
        .ok_or_else(|| format!("name the cmux API with --cloud-api URL or {API_ENV}"))?;
    let credential = match credential_file {
        // The error names neither the path nor the file's contents (a pasted secret could be in either).
        Some(path) => std::fs::read_to_string(path)
            .map_err(|e| format!("the --cloud-token-file could not be read ({:?})", e.kind()))?,
        None => super::api_tokens::env_credential(&env).ok_or_else(|| {
            format!(
                "give your cmux credential with --cloud-token-file PATH, {TOKEN_ENV} or CMUX_TOKEN"
            )
        })?,
    };
    let credential = credential.trim().to_owned();
    if credential.is_empty() {
        return Err("the cmux credential is empty".into());
    }
    // The person named this API (--cloud-api or the env), and it passed the origin check; a
    // redirect off it is still checked.
    let origin = secure_origin(api.trim())?;
    cmux_egress::allow_named(&origin);
    Ok((origin, credential))
}

/// The plan id in a `cloud.plan.get` answer (`/v1/read` answers `{value}`; the plan is its
/// `plan_id`): `plan_id`, `planId` or `id`, at the top, under `value` or under `plan`, or `plan`
/// itself as text.
pub(super) fn plan_of(answer: &serde_json::Value) -> Option<String> {
    use serde_json::Value;
    let answer = answer.get("value").filter(|value| value.is_object()).unwrap_or(answer);
    let inner = answer.get("plan");
    [answer, inner.unwrap_or(&Value::Null)]
        .iter()
        .flat_map(|value| [value.get("plan_id"), value.get("planId"), value.get("id")])
        .flatten()
        .chain(inner.filter(|plan| plan.is_string()))
        .find_map(Value::as_str)
        .map(str::to_owned)
}

/// The raw `cloud.plan.get` answer for the app's current team (what `cmux billing status` shows
/// as the Cloud plan). None when the token or the read fails.
pub(super) fn read_plan_answer() -> Option<serde_json::Value> {
    let token = super::auth_token::app_token_in(None).ok()?;
    let platform = super::Platform::new(
        token.api_origin,
        token.token.to_string(),
        std::time::Duration::from_secs(5),
    )
    .ok()?
    .with_team(Some(token.team));
    platform.post("/v1/read", serde_json::json!({"op": "cloud.plan.get", "params": {}})).ok()
}
