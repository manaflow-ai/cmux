//! `cmux cloud artifacts-relay`: one read of the Artifacts page (`/v1/artifacts/{tree,history,file}`
//! on cmux-platform) as the signed-in person, for the app's Artifacts page. The read is the person's
//! account, never a Cloud machine: it came back here from the deleted `cmux-cloud-api` crate
//! (`artifacts.read`), which the app reached through `cmux cloud api`.
//!
//! The app runs it with its own session: one JSON request on stdin (the credential never goes in
//! argv), one JSON line out:
//!
//! ```json
//! {"api": "https://…", "credential": "…"|null, "team": "…"|null,
//!  "args": {"route": "tree"|"history"|"file", "ref": "…", "path": "…", "limit": 1..100}}
//! ```
//!
//! answers `{ok: true, body: {status, content_type, commit, size, body_base64}}` for every HTTP
//! status (the page reads 401, 403 and 404 itself), or `{ok: false, error: {kind, code, message}}`.
//!
//! Args: `ref` (at most 256 bytes) and `path` (at most 4096 bytes), neither with a line break;
//! `limit` (history only) 1 to 100. A file read needs a `path`. Each query value is encoded whole,
//! so a path never adds a param. A param the page may not send is refused before any request.
//!
//! The bearer goes only to the API origin (`secure_origin`: https, or http on loopback); no redirect
//! is followed (`cmux_cloud_client::http`). A body longer than the route's limit ([`FILE_BODY_LIMIT`]
//! for a file, which the page shows as too large to preview, [`BODY_LIMIT`] else) comes back without
//! `body_base64`: it is counted, never kept.

use std::io::{Read as _, Write as _};
use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::{Map, Value, json};

use super::cloud_origin::secure_origin;

// timeout: the read's deadline, the app's own; the app waits longer so this answer comes back.
const TIMEOUT: Duration = Duration::from_secs(60);
/// A ref's longest name, in bytes.
const REF_LIMIT: usize = 256;
/// A path's longest, in bytes.
const PATH_LIMIT: usize = 4096;
/// The history page sizes the platform takes.
const LIMIT_RANGE: std::ops::RangeInclusive<i64> = 1..=100;
/// A file body longer than this is not sent back: the page previews at most this much.
const FILE_BODY_LIMIT: usize = 4 * 1024 * 1024;
/// A tree or history body longer than this is not sent back.
const BODY_LIMIT: usize = 8 * 1024 * 1024;

/// `Some(exit code)` when `args` is `cloud artifacts-relay`.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (_global, command_args) = super::parse_globals(args).ok()?;
    let [cloud, noun, rest @ ..] = command_args.as_slice() else { return None };
    if cloud != "cloud" || noun != "artifacts-relay" {
        return None;
    }
    let answer = if rest.is_empty() {
        let mut input = Vec::new();
        match std::io::stdin().read_to_end(&mut input) {
            Ok(_) => relay_blocking(&input),
            Err(_) => refusal("invalid_params", "the request could not be read"),
        }
    } else {
        refusal("invalid_params", "cmux cloud artifacts-relay takes its request as JSON on stdin")
    };
    let mut stdout = std::io::stdout().lock();
    let written = writeln!(stdout, "{answer}").and_then(|()| stdout.flush());
    Some(if written.is_ok() && answer.get("ok") == Some(&Value::Bool(true)) { 0 } else { 1 })
}

fn refusal(code: &str, message: &str) -> Value {
    json!({"ok": false, "error": {"kind": code, "code": code, "message": message}})
}

fn relay_blocking(input: &[u8]) -> Value {
    let _ = rustls::crypto::ring::default_provider().install_default();
    match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime.block_on(relay(input)),
        Err(error) => refusal("transport", &error.to_string()),
    }
}

/// An artifacts route and its query pairs.
type RouteQuery = (&'static str, Vec<(&'static str, String)>);

/// The route and query `args` name, or the refusal of a param that is not one.
fn query(args: &Map<String, Value>) -> Result<RouteQuery, Value> {
    let invalid = |message: String| refusal("artifacts.invalid_params", &message);
    let text = |name: &'static str, max: usize| -> Result<Option<&str>, Value> {
        match args.get(name) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(text)) if text.len() <= max && !text.chars().any(is_line_break) => {
                Ok(Some(text.as_str()))
            }
            Some(_) => Err(invalid(format!("{name} must be a string of at most {max} bytes"))),
        }
    };
    let reference = text("ref", REF_LIMIT)?;
    let path = text("path", PATH_LIMIT)?.filter(|p| !p.is_empty());
    let route = match args.get("route").and_then(Value::as_str) {
        Some("tree") => "tree",
        Some("history") => "history",
        Some("file") => "file",
        _ => return Err(invalid("not an artifacts route".into())),
    };
    let mut query = Vec::new();
    if let Some(reference) = reference {
        query.push(("ref", reference.to_owned()));
    }
    if route == "file" {
        let path = path.ok_or_else(|| invalid("path is required".into()))?;
        query.push(("path", path.to_owned()));
    } else if let Some(path) = path {
        query.push(("path", path.to_owned()));
    }
    // A tree or file read takes no limit; one sent is ignored, as the page always did.
    match args.get("limit").filter(|_| route == "history") {
        None | Some(Value::Null) => {}
        Some(value) => {
            let limit = value.as_i64().filter(|l| LIMIT_RANGE.contains(l)).ok_or_else(|| {
                invalid(format!(
                    "limit must be an integer from {} to {}",
                    LIMIT_RANGE.start(),
                    LIMIT_RANGE.end()
                ))
            })?;
            query.push(("limit", limit.to_string()));
        }
    }
    Ok((route, query))
}

/// A line break as Swift's `Character.isNewline` reads one.
fn is_line_break(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Sends one stdin request.
async fn relay(input: &[u8]) -> Value {
    let Ok(envelope) = serde_json::from_slice::<Value>(input) else {
        return refusal("invalid_params", "the request is not a JSON object");
    };
    let empty = Map::new();
    let args = envelope.get("args").and_then(Value::as_object).unwrap_or(&empty);
    let (route, query) = match query(args) {
        Ok(checked) => checked,
        Err(refused) => return refused,
    };
    let Some(credential) =
        envelope.get("credential").and_then(Value::as_str).filter(|c| !c.trim().is_empty())
    else {
        return refusal("not_signed_in", "sign in to cmux to read your artifacts");
    };
    let api = match envelope.get("api").and_then(Value::as_str).map(|api| secure_origin(api.trim()))
    {
        Some(Ok(api)) => api,
        Some(Err(message)) => return refusal("no_platform", &message),
        None => return refusal("no_platform", "no cmux API origin"),
    };
    let team =
        envelope.get("team").and_then(Value::as_str).map(str::trim).filter(|t| !t.is_empty());
    let user_agent = concat!("cmux/", env!("CARGO_PKG_VERSION"));
    let (base, http) =
        match cmux_cloud_client::http(&api, Some(credential.trim()), team, user_agent, TIMEOUT) {
            Ok(built) => built,
            Err(error) => return refusal("transport", &error.to_string()),
        };
    let Ok(mut url) = reqwest::Url::parse(&format!("{base}/v1/artifacts/{route}")) else {
        return refusal("transport", "the artifacts address is not valid");
    };
    if !query.is_empty() {
        let mut pairs = url.query_pairs_mut();
        for (name, value) in &query {
            pairs.append_pair(name, value);
        }
    }
    let mut response = match http.get(url).send().await {
        Ok(response) => response,
        Err(error) => return refusal("transport", &error.without_url().to_string()),
    };
    let status = response.status().as_u16();
    let header =
        |name: &str| response.headers().get(name).and_then(|v| v.to_str().ok()).map(str::to_owned);
    let content_type = header("content-type");
    let commit = header("x-artifacts-commit");
    let limit = if route == "file" { FILE_BODY_LIMIT } else { BODY_LIMIT };
    let mut kept = Vec::new();
    let mut size = 0_usize;
    loop {
        match response.chunk().await {
            Ok(Some(chunk)) => {
                size = size.saturating_add(chunk.len());
                if size <= limit {
                    kept.extend_from_slice(&chunk);
                } else {
                    kept = Vec::new();
                }
            }
            Ok(None) => break,
            Err(error) => return refusal("transport", &error.without_url().to_string()),
        }
    }
    let mut body = Map::new();
    body.insert("status".to_owned(), json!(status));
    body.insert("content_type".to_owned(), json!(content_type));
    body.insert("commit".to_owned(), json!(commit));
    body.insert("size".to_owned(), json!(size));
    if size <= limit {
        body.insert("body_base64".to_owned(), json!(BASE64.encode(&kept)));
    }
    json!({"ok": true, "body": Value::Object(body)})
}
