//! Network events for `page.on("request" | "response" | "requestfailed" |
//! "requestfinished")`, from the CDP `Network` domain of a tab's sessions.
//! Payload: `{ targetId, requestId, url, method, resourceType, status?,
//! headers?, errorText? }` (driver-protocol.md events).

use super::state::TabState;
use crate::protocol::DriverEvent;
use serde_json::{Map, Value, json};

/// Requests a tab remembers until they finish or fail (the oldest go first).
const MAX_OPEN_REQUESTS: usize = 1000;

/// Responses a tab remembers the address of (net.fetch's rebinding check).
const MAX_RESPONSES: usize = 256;

/// Finished or failed requests a tab remembers the URL of, for the
/// `responseReceivedExtraInfo` that Chromium may send after `loadingFailed`.
const MAX_FINISHED_REQUESTS: usize = 64;

/// What a request's later events need from its first one.
#[derive(Debug, Clone)]
pub struct OpenRequest {
    url: String,
    method: String,
    resource_type: String,
}

fn payload(request_id: &str, open: &OpenRequest) -> Map<String, Value> {
    let mut payload = Map::new();
    payload.insert("requestId".into(), json!(request_id));
    payload.insert("url".into(), json!(open.url));
    payload.insert("method".into(), json!(open.method));
    payload.insert("resourceType".into(), json!(open.resource_type));
    payload
}

/// Keeps a response's (URL, remote address) for net.fetch's rebinding check.
fn record_address(tab: &mut TabState, response: &Value) {
    if let (Some(url), Some(ip)) = (
        response.get("url").and_then(Value::as_str),
        response.get("remoteIPAddress").and_then(Value::as_str),
    ) {
        if tab.responses.len() >= MAX_RESPONSES {
            tab.responses.pop_front();
        }
        tab.responses.push_back((url.to_owned(), ip.to_owned()));
    }
}

/// Challenges a tab remembers (the navigation error reads the newest).
const MAX_AUTH_CHALLENGES: usize = 8;

/// The realm of a `WWW-Authenticate` value (`Basic realm="x"`), or "".
fn realm(challenge: &str) -> String {
    let lower = challenge.to_ascii_lowercase();
    let Some(at) = lower.find("realm=") else { return String::new() };
    // `lower` is ASCII-lowered, so its byte offsets match `challenge`; `get`
    // still refuses a non-boundary offset instead of panicking.
    let Some(rest) = challenge.get(at.saturating_add("realm=".len())..) else {
        return String::new();
    };
    let value = match rest.strip_prefix('"') {
        Some(quoted) => quoted.split('"').next().unwrap_or(""),
        None => rest.split([',', ' ']).next().unwrap_or(""),
    };
    value.chars().filter(|c| !c.is_control()).take(120).collect()
}

/// Records a 401 that asks for an HTTP sign-in (`WWW-Authenticate`).
fn record_challenge(tab: &mut TabState, request_id: &str, params: &Value) {
    if params.get("statusCode").and_then(Value::as_i64) != Some(401) {
        return;
    }
    let Some(headers) = params.get("headers").and_then(Value::as_object) else { return };
    let Some(challenge) = headers
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("www-authenticate"))
        .and_then(|(_, value)| value.as_str())
    else {
        return;
    };
    // `responseReceivedExtraInfo` is not ordered against `loadingFailed`: a
    // sign-in Chromium refuses at once can fail its request first (run
    // 46208919367 lost the realm that way), so a finished request's URL
    // still answers.
    let url = tab.requests.get(request_id).map(|open| open.url.clone()).or_else(|| {
        tab.finished_requests
            .iter()
            .rev()
            .find(|(id, _)| id == request_id)
            .map(|(_, url)| url.clone())
    });
    // CDP also allows the event before the request's `requestWillBeSent`:
    // that challenge waits for the request's URL.
    let Some(url) = url else {
        if tab.pending_challenges.len() >= MAX_AUTH_CHALLENGES {
            tab.pending_challenges.pop_front();
        }
        tab.pending_challenges.push_back((request_id.to_owned(), realm(challenge)));
        return;
    };
    push_challenge(tab, url, realm(challenge));
}

fn push_challenge(tab: &mut TabState, url: String, realm: String) {
    if tab.auth_challenges.len() >= MAX_AUTH_CHALLENGES {
        tab.auth_challenges.pop_front();
    }
    tab.auth_challenges.push_back((url, realm));
}

/// A challenge that came before its request's `requestWillBeSent`, now that
/// the request's URL is known.
fn resolve_pending_challenge(tab: &mut TabState, request_id: &str, url: &str) {
    if let Some(at) = tab.pending_challenges.iter().position(|(id, _)| id == request_id)
        && let Some((_, realm)) = tab.pending_challenges.remove(at)
    {
        push_challenge(tab, url.to_owned(), realm);
    }
}

/// The driver event for a `Network.*` CDP event of a tab, if any.
pub fn event(
    tab: &mut TabState,
    target_id: &str,
    method: &str,
    params: &Value,
) -> Option<DriverEvent> {
    let request_id = params.get("requestId").and_then(Value::as_str)?.to_owned();
    if method == "Network.responseReceivedExtraInfo" {
        record_challenge(tab, &request_id, params);
        return None;
    }
    let (name, payload) = match method {
        "Network.requestWillBeSent" => {
            // A redirect's response arrives only here (also for a fetch
            // with `redirect: "manual"`, whose next request then fails):
            // its address is the hop's for the host's rebinding check.
            if let Some(redirect) = params.get("redirectResponse") {
                record_address(tab, redirect);
            }
            let request = &params["request"];
            let open = OpenRequest {
                url: request["url"].as_str().unwrap_or("").to_owned(),
                method: request["method"].as_str().unwrap_or("GET").to_owned(),
                resource_type: params["type"].as_str().unwrap_or("Other").to_ascii_lowercase(),
            };
            resolve_pending_challenge(tab, &request_id, &open.url);
            let mut payload = payload(&request_id, &open);
            payload.insert("headers".into(), request.get("headers").cloned().unwrap_or(json!({})));
            if tab.requests.len() >= MAX_OPEN_REQUESTS
                && let Some(oldest) = tab.request_order.pop_front()
            {
                tab.requests.remove(&oldest);
            }
            if tab.requests.insert(request_id.clone(), open).is_none() {
                tab.request_order.push_back(request_id);
            }
            ("request", payload)
        }
        "Network.responseReceived" => {
            let response = &params["response"];
            record_address(tab, response);
            let open = tab.requests.get(&request_id)?;
            let mut payload = payload(&request_id, open);
            payload.insert("status".into(), response.get("status").cloned().unwrap_or(json!(0)));
            if let Some(ip) = response.get("remoteIPAddress").filter(|ip| ip.is_string()) {
                payload.insert("remoteIPAddress".into(), ip.clone());
            }
            payload.insert("headers".into(), response.get("headers").cloned().unwrap_or(json!({})));
            ("response", payload)
        }
        "Network.loadingFinished" | "Network.loadingFailed" => {
            let open = tab.requests.remove(&request_id)?;
            tab.request_order.retain(|id| *id != request_id);
            if tab.finished_requests.len() >= MAX_FINISHED_REQUESTS {
                tab.finished_requests.pop_front();
            }
            tab.finished_requests.push_back((request_id.clone(), open.url.clone()));
            let mut payload = payload(&request_id, &open);
            let name = if method == "Network.loadingFailed" {
                payload.insert(
                    "errorText".into(),
                    params.get("errorText").cloned().unwrap_or(json!("")),
                );
                "requestfailed"
            } else {
                "requestfinished"
            };
            (name, payload)
        }
        _ => return None,
    };
    let mut payload = payload;
    payload.insert("targetId".into(), json!(target_id));
    Some(DriverEvent { name: name.to_owned(), payload: Value::Object(payload) })
}

#[cfg(test)]
#[path = "network_tests.rs"]
mod tests;
