//! A Claude login's plan usage at rest: Anthropic's OAuth usage read (`GET
//! api.anthropic.com/api/oauth/usage`), the numbers Claude Code's own `/usage` shows, as acpmux's
//! `usageLimits` (`claude_stdio/usage_limits.rs`).
//!
//! The token is the login's own: its folder's `.credentials.json` when Claude keeps one there, else
//! the Keychain item's text the signed app passes for this one read (`claudeCredentials`). acpmux
//! never asks the login keychain on its own (cx-hh0vu); the app reads it only while the person
//! has Settings or the model picker open. The token goes to `api.anthropic.com` only, is never
//! kept, logged or returned, and is never refreshed here: Claude Code rotates its refresh token,
//! so a second refresher could spend it and sign the person out. A token past its expiry that
//! Claude can renew sends nothing: its usage updates after the next Claude message.

use std::path::Path;
use std::time::Duration;

use serde_json::{Value, json};
use zeroize::Zeroizing;

const USAGE_URL: &str = "https://api.anthropic.com/api/oauth/usage";
const OAUTH_BETA: &str = "oauth-2025-04-20";
// timeout: a usage read that never answers fails this read, not the page.
const READ_TIMEOUT: Duration = Duration::from_secs(10);
/// The Keychain service Claude Code keeps its default login under.
const KEYCHAIN_SERVICE: &str = "Claude Code-credentials";

/// The person-facing reason a usage read did not answer.
pub(super) const RENEWS: &str = "Claude usage updates after your next Claude message";
pub(super) const EXPIRED: &str = "Claude sign-in expired";

/// The parts of a Claude login's OAuth credentials a usage read needs.
pub(super) struct Credentials {
    token: Zeroizing<String>,
    expires_at_ms: Option<i64>,
    renewable: bool,
    /// The login's plan as Settings names it (`pro`, `max`, `ultra`, `team`, ...), from the same
    /// credentials, so the model picker can name it too.
    plan: Option<String>,
}

/// The Keychain service Claude Code keeps the login of `folder` under: the default one for its
/// own folder (None), else the service with the first 8 hex digits of the SHA-256 of the folder
/// path (NFC) appended, as Claude Code names it for a `CLAUDE_CONFIG_DIR`.
pub(crate) fn keychain_service(folder: Option<&Path>) -> String {
    use sha2::Digest as _;
    use unicode_normalization::UnicodeNormalization as _;
    let Some(folder) = folder else { return KEYCHAIN_SERVICE.to_owned() };
    let path: String = folder.to_string_lossy().nfc().collect();
    let digest = sha2::Sha256::digest(path.as_bytes());
    let hex: String = digest.iter().take(4).map(|b| format!("{b:02x}")).collect();
    format!("{KEYCHAIN_SERVICE}-{hex}")
}

/// The credentials in a Keychain item's text or a `.credentials.json`: JSON, or JSON written as
/// hex. None without a non-empty access token.
pub(super) fn parse(text: &str) -> Option<Credentials> {
    let text = text.trim();
    let value: Value = serde_json::from_str(text).ok().or_else(|| {
        let bytes = Zeroizing::new(unhex(text)?);
        serde_json::from_slice(&bytes).ok()
    })?;
    let oauth = value.get("claudeAiOauth").unwrap_or(&value);
    let token = oauth.get("accessToken")?.as_str()?.trim();
    if token.is_empty() {
        return None;
    }
    let expires_at_ms = oauth
        .get("expiresAt")
        .and_then(|v| v.as_i64().or_else(|| v.as_str().and_then(|s| s.trim().parse().ok())));
    let renewable =
        oauth.get("refreshToken").and_then(Value::as_str).is_some_and(|t| !t.trim().is_empty());
    Some(Credentials {
        token: Zeroizing::new(token.to_owned()),
        expires_at_ms,
        renewable,
        plan: plan(oauth),
    })
}

/// The plan the credentials name: Max (5x) and Ultra (20x) both say `subscriptionType: "max"`
/// and differ in `rateLimitTier` (or `planTier`), as `claude auth status` reads them.
fn plan(oauth: &Value) -> Option<String> {
    let text =
        |key: &str| oauth.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
    let tier =
        ["planTier", "rateLimitTier"].into_iter().filter_map(text).find_map(|tier| {
            match tier.to_ascii_lowercase().as_str() {
                "ultra" | "max_20x" | "default_claude_max_20x" | "default_claude_ultra" => {
                    Some("ultra")
                }
                "max_5x" | "default_claude_max_5x" => Some("max"),
                _ => None,
            }
        });
    tier.or_else(|| text("subscriptionType")).map(str::to_ascii_lowercase)
}

/// `text` read as hex digits, two per byte.
fn unhex(text: &str) -> Option<Vec<u8>> {
    let digits = text.as_bytes();
    if digits.is_empty() || !digits.len().is_multiple_of(2) {
        return None;
    }
    digits
        .chunks(2)
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).ok()?, 16).ok())
        .collect()
}

/// The credentials Claude keeps in `folder`'s `.credentials.json` (None: `~/.claude`).
pub(super) fn from_file(folder: Option<&Path>) -> Option<Credentials> {
    let folder = match folder {
        Some(folder) => folder.to_path_buf(),
        None => dirs::home_dir()?.join(".claude"),
    };
    let text = Zeroizing::new(std::fs::read_to_string(folder.join(".credentials.json")).ok()?);
    parse(&text)
}

/// One usage read with `credentials`: the login's `usageLimits` (null when it names no window),
/// or the person-facing reason it has none now.
pub(super) async fn read(credentials: &Credentials, now_ms: i64) -> Result<Value, String> {
    if credentials.expires_at_ms.is_some_and(|at| at <= now_ms) {
        return Err(if credentials.renewable { RENEWS } else { EXPIRED }.to_owned());
    }
    let client = crate::happy_dial::http_client()
        .timeout(READ_TIMEOUT)
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(|e| format!("Claude usage request failed: {e}"))?;
    let response = client
        .get(USAGE_URL)
        .bearer_auth(credentials.token.as_str())
        .header("anthropic-beta", OAUTH_BETA)
        .header(reqwest::header::USER_AGENT, "cmux")
        .send()
        .await
        .map_err(|e| format!("Claude usage request failed: {}", e.without_url()))?;
    match response.status().as_u16() {
        200..=299 => {}
        401 if credentials.renewable => return Err(RENEWS.to_owned()),
        401 => return Err(EXPIRED.to_owned()),
        403 => return Err("Claude usage is unavailable for this account".to_owned()),
        code => return Err(format!("Claude usage request failed ({code})")),
    }
    let body: Value =
        response.json().await.map_err(|_| "Claude usage response was not JSON".to_owned())?;
    let mut limits = usage_limits(&body).unwrap_or(Value::Null);
    if let (Some(object), Some(plan)) = (limits.as_object_mut(), credentials.plan.as_deref()) {
        object.insert("plan".into(), Value::from(plan));
    }
    Ok(limits)
}

/// Anthropic's usage answer as `usageLimits`: `five_hour` is `session`, `seven_day` `weekly`,
/// `seven_day_opus`, `seven_day_sonnet`, and `seven_day_fable` their weekly windows, and each
/// other model's weekly limit (`limits[]` of kind `weekly_scoped`) `weekly_<model>` with the
/// model's name as `group`.
/// None when it names no window.
pub(super) fn usage_limits(body: &Value) -> Option<Value> {
    let mut windows = Vec::new();
    for (key, id, mins) in [
        ("five_hour", "session", 300),
        ("seven_day", "weekly", 10080),
        ("seven_day_opus", "weekly_opus", 10080),
        ("seven_day_sonnet", "weekly_sonnet", 10080),
        ("seven_day_fable", "weekly_fable", 10080),
    ] {
        let Some(w) = body.get(key).filter(|w| w.is_object()) else { continue };
        let used = w.get("utilization").and_then(Value::as_f64);
        if let Some(window) = window(id, used, w.get("resets_at"), mins) {
            windows.push(window);
        }
    }
    for limit in body.get("limits").and_then(Value::as_array).into_iter().flatten() {
        if limit.get("kind").and_then(Value::as_str) != Some("weekly_scoped") {
            continue;
        }
        let Some(model) = limit
            .pointer("/scope/model/display_name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|m| !m.is_empty())
        else {
            continue;
        };
        let slug: String = model
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '_' })
            .collect();
        let id = format!("weekly_{slug}");
        if windows.iter().any(|w| w.get("id").and_then(Value::as_str) == Some(id.as_str())) {
            continue;
        }
        let used = limit
            .get("percent_precise")
            .and_then(Value::as_f64)
            .or_else(|| limit.get("percent").and_then(Value::as_f64));
        if let Some(mut window) = window(&id, used, limit.get("resets_at"), 10080) {
            if let Some(fields) = window.as_object_mut() {
                fields.insert("group".into(), json!(model));
            }
            windows.push(window);
        }
    }
    (!windows.is_empty()).then(|| json!({"windows": windows}))
}

/// One window: the share used (0-100), its length and its reset time in unix seconds. None
/// without a usable share.
fn window(id: &str, used: Option<f64>, resets: Option<&Value>, mins: u64) -> Option<Value> {
    let used = used.filter(|u| u.is_finite())?.clamp(0.0, 100.0);
    let mut out =
        json!({"id": id, "usedPercent": (used * 100.0).round() / 100.0, "windowMins": mins});
    let resets = resets
        .and_then(Value::as_str)
        .and_then(|at| chrono::DateTime::parse_from_rfc3339(at).ok())
        .map(|at| at.timestamp())
        .filter(|at| *at > 0);
    if let Some(at) = resets
        && let Some(fields) = out.as_object_mut()
    {
        fields.insert("resetsAt".into(), json!(at));
    }
    Some(out)
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;

    #[test]
    fn keychain_service_names_a_folder_as_claude_code_does() {
        assert_eq!(keychain_service(None), "Claude Code-credentials");
        assert_eq!(
            keychain_service(Some(Path::new("/tmp/profile"))),
            "Claude Code-credentials-902e721c"
        );
    }

    #[test]
    fn credentials_read_from_json_or_hex() {
        let json = r#"{"claudeAiOauth":{"accessToken":"t","expiresAt":"5","refreshToken":"r","subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}}"#;
        let c = parse(json).unwrap();
        assert_eq!((c.token.as_str(), c.expires_at_ms, c.renewable), ("t", Some(5), true));
        assert_eq!(c.plan.as_deref(), Some("ultra"));
        let max = parse(
            r#"{"claudeAiOauth":{"accessToken":"t","subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}}"#,
        );
        assert_eq!(max.unwrap().plan.as_deref(), Some("max"));
        let pro = parse(r#"{"claudeAiOauth":{"accessToken":"t","subscriptionType":"Pro"}}"#);
        assert_eq!(pro.unwrap().plan.as_deref(), Some("pro"));
        let hex: String = r#"{"accessToken":"t2"}"#.bytes().map(|b| format!("{b:02x}")).collect();
        let c = parse(&hex).unwrap();
        assert_eq!((c.token.as_str(), c.expires_at_ms, c.renewable), ("t2", None, false));
        assert!(parse(r#"{"claudeAiOauth":{"accessToken":" "}}"#).is_none());
        assert!(parse("not json").is_none());
    }

    #[tokio::test]
    async fn an_expired_token_sends_nothing() {
        let renewable = Credentials {
            token: Zeroizing::new("t".into()),
            expires_at_ms: Some(1),
            renewable: true,
            plan: None,
        };
        assert_eq!(read(&renewable, 2).await.unwrap_err(), RENEWS);
        let ended = Credentials {
            token: Zeroizing::new("t".into()),
            expires_at_ms: Some(1),
            renewable: false,
            plan: None,
        };
        assert_eq!(read(&ended, 2).await.unwrap_err(), EXPIRED);
    }

    #[test]
    fn anthropic_windows_become_usage_limits() {
        let body = json!({
            "five_hour": {"utilization": 35.0, "resets_at": "2026-12-11T06:29:59.97+00:00"},
            "seven_day": {"utilization": 13.0, "resets_at": null},
            "seven_day_opus": null,
            "limits": [
                {"kind": "session", "percent": 35},
                {"kind": "weekly_scoped", "percent": 4, "percent_precise": 3.3,
                 "resets_at": "2026-12-12T02:59:59+00:00",
                 "scope": {"model": {"display_name": "Fable"}}},
            ],
        });
        assert_eq!(
            usage_limits(&body).unwrap(),
            json!({"windows": [
                {"id": "session", "usedPercent": 35.0, "windowMins": 300, "resetsAt": 1796970599},
                {"id": "weekly", "usedPercent": 13.0, "windowMins": 10080},
                {"id": "weekly_fable", "usedPercent": 3.3, "windowMins": 10080,
                 "resetsAt": 1797044399, "group": "Fable"},
            ]})
        );
        assert_eq!(usage_limits(&json!({"five_hour": null})), None);
    }

    #[test]
    fn anthropic_top_level_fable_window_becomes_usage_limit() {
        let body = json!({
            "seven_day_fable": {"utilization": 27.5, "resets_at": "2026-12-12T02:59:59+00:00"},
        });
        assert_eq!(
            usage_limits(&body).unwrap(),
            json!({"windows": [
                {"id": "weekly_fable", "usedPercent": 27.5, "windowMins": 10080,
                 "resetsAt": 1797044399},
            ]})
        );
    }
}
