//! The `phone-page` link service (`phone-page-v1`), sans-I/O: an agent on the
//! Mac drives a browser tab the iPhone shows in its own web view, with the
//! same `browser.page.*` verbs the Mac's own tabs answer (RFD 0089, "Agents
//! drive the phone's tab"), so it can check a dev build as a phone sees it:
//! the phone's viewport, touch and WebKit.
//!
//! The path, end to end:
//!
//! 1. The agent names the tab with its device: `cmux browser tab_…@phone eval
//!    'document.title'` (the one linked phone) or `tab_…@<device>` (a phone's
//!    device id or name). [`Address`] parses it. The tab id is the Mac's tab:
//!    the phone shows that same tab natively ("Open on iPhone").
//! 2. The CLI asks this Mac's link host (hostd) on its local socket
//!    (`{"op":"phone-page","device":D,"method":M,"params":P}`).
//! 3. hostd picks the phone ([`pick`]) among those holding a `phone-page`
//!    channel open, and writes one [`request_line`] on it. No phone holds one:
//!    the call is refused [`NOT_LINKED`], never queued.
//! 4. The phone runs the verb on the tab's web view and writes one
//!    [`answer_line`]; hostd matches it by id ([`parse_answer`]) and answers
//!    the CLI, or refuses [`TIMEOUT`] past the verb's [`timeout`].
//!
//! Lines are JSON, one per message, ended by `\n` in both directions (a
//! screenshot is megabytes, so a message spans many link frames).

use std::time::Duration;

use serde_json::{Map, Value, json};

/// The service the phone opens on its link to the Mac and holds open.
pub const SERVICE: &str = "phone-page";
/// What hostd lists in `version` when it routes agents' calls to phone tabs.
pub const CAPABILITY: &str = "phone-page-v1";
/// The longest line either side accepts (a full-page screenshot as base64).
pub const MAX_LINE: usize = 48 << 20;
/// The device word that means "the one phone linked now".
pub const ANY_PHONE: &str = "phone";

/// No phone holds `phone-page` open on this Mac (none linked, or its app is
/// an older build).
pub const NOT_LINKED: &str = "phone_not_linked";
/// `@phone` with several phones linked: name one.
pub const AMBIGUOUS: &str = "phone_ambiguous";
/// The verb is not one a phone tab answers ([`VERBS`]).
pub const UNSUPPORTED: &str = "unsupported_verb";
/// The phone did not answer within the verb's [`timeout`].
pub const TIMEOUT: &str = "phone_timeout";
/// The phone's channel closed before it answered.
pub const GONE: &str = "phone_gone";
/// The phone does not show that tab in its own web view (it mirrors the Mac's
/// page, or the tab is not open there).
pub const NOT_ON_PHONE: &str = "tab_not_on_phone";
/// A malformed request or answer.
pub const BAD_REQUEST: &str = "bad_request";

/// The `browser.page.*` methods a phone tab answers, with the params each
/// reads besides `tab` (the Mac's own tab answers these with the same params
/// and the same result shape, `BrowserPageService`):
///
/// - `navigate {url}`, `back`, `forward`, `reload` → `{}`
/// - `state` → `{url, title, loading}`
/// - `eval {script}` → `{value}` (the script's completion value, JSON)
/// - `text {selector}` → `{text}` (the first match's `innerText`)
/// - `screenshot` → `{png_base64, width, height}` (the visible viewport)
pub const VERBS: &[&str] = &[
    "browser.page.navigate",
    "browser.page.back",
    "browser.page.forward",
    "browser.page.reload",
    "browser.page.state",
    "browser.page.eval",
    "browser.page.text",
    "browser.page.screenshot",
];

const VERB_NAMES: &str = "navigate, back, forward, reload, state, eval, text, screenshot";

/// Whether a phone tab answers `method`.
pub fn supports(method: &str) -> bool {
    let Some(verb) = method.strip_prefix("browser.page.") else {
        return false;
    };
    matches!(
        verb,
        "navigate" | "back" | "forward" | "reload" | "state" | "eval" | "text" | "screenshot"
    )
}

/// How long hostd waits for the phone's answer to `method` (a screenshot
/// crosses the link as megabytes; a page load can take a while on cellular).
pub fn timeout(method: &str) -> Duration {
    match method {
        "browser.page.screenshot" => Duration::from_secs(35),
        "browser.page.navigate" | "browser.page.reload" | "browser.page.eval" => {
            Duration::from_secs(30)
        }
        _ => Duration::from_secs(15),
    }
}

/// A browser tab as one phone shows it: `tab_…@phone` or `tab_…@<device>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Address {
    /// The Mac's tab id (`tab_…`), which the phone's native tab keeps.
    pub tab: String,
    /// The phone's device id or name; `None` for [`ANY_PHONE`].
    pub device: Option<String>,
}

impl Address {
    /// Parses a CLI target; `None` when it is not a phone tab address (a
    /// plain `tab_…` stays the Mac's tab).
    pub fn parse(target: &str) -> Option<Self> {
        let (tab, device) = target.split_once('@')?;
        let rest = tab.strip_prefix("tab_")?;
        let valid_tab = !rest.is_empty()
            && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
        let has_whitespace = if device.is_ascii() {
            device.bytes().any(|b| b == b' ' || (0x09..=0x0D).contains(&b))
        } else {
            device.chars().any(char::is_whitespace)
        };
        if !valid_tab || device.is_empty() || has_whitespace {
            return None;
        }
        let device = (device != ANY_PHONE).then(|| device.to_owned());
        Some(Self { tab: tab.to_owned(), device })
    }
}

/// One phone holding `phone-page` open, as hostd lists it to [`pick`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Linked {
    pub device_id: String,
    /// The name the phone gave when it opened the channel (may be empty).
    pub name: String,
}

/// A refusal: the code (one of the constants above) and a sentence for the
/// person.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refusal {
    pub code: &'static str,
    pub message: String,
}

impl Refusal {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self { code, message: message.into() }
    }

    /// As the link socket's answer line: `{"error":CODE,"message":…}`.
    pub fn to_json(&self) -> Value {
        json!({"error": self.code, "message": self.message})
    }
}

fn format_listed(linked: &[Linked]) -> String {
    let cap = linked.iter().fold(0usize, |acc, p| {
        acc.saturating_add(p.device_id.len()).saturating_add(p.name.len()).saturating_add(5)
    });
    let mut out = String::with_capacity(cap);
    for (idx, phone) in linked.iter().enumerate() {
        if idx > 0 {
            out.push_str(", ");
        }
        if phone.name.is_empty() {
            out.push_str(&phone.device_id);
        } else {
            out.push_str(&phone.name);
            out.push_str(" (");
            out.push_str(&phone.device_id);
            out.push(')');
        }
    }
    out
}

/// The phone `device` names among `linked`: by device id, else by name
/// (case-insensitive); `None` is the only one linked.
pub fn pick<'a>(linked: &'a [Linked], device: Option<&str>) -> Result<&'a Linked, Refusal> {
    let not_linked = || {
        Refusal::new(
            NOT_LINKED,
            "no iPhone is linked to this Mac with its browser open to agents; open cmux on the phone \
             (signed in, this Mac connected) and show the tab there with Open on iPhone",
        )
    };
    let Some(device) = device else {
        return match linked {
            [] => Err(not_linked()),
            [one] => Ok(one),
            _ => Err(Refusal::new(
                AMBIGUOUS,
                format!(
                    "several iPhones are linked: {}; name one as tab_…@<device id>",
                    format_listed(linked)
                ),
            )),
        };
    };
    if let Some(phone) = linked.iter().find(|phone| phone.device_id == device) {
        return Ok(phone);
    }
    let mut matched: Option<&'a Linked> = None;
    for phone in linked {
        if phone.name.eq_ignore_ascii_case(device) {
            if matched.is_some() {
                return Err(Refusal::new(
                    AMBIGUOUS,
                    format!(
                        "several iPhones are named {device}: {}; use a device id",
                        format_listed(linked)
                    ),
                ));
            }
            matched = Some(phone);
        }
    }
    match matched {
        Some(phone) => Ok(phone),
        None if linked.is_empty() => Err(not_linked()),
        None => Err(Refusal::new(
            NOT_LINKED,
            format!("no linked iPhone is named {device}; linked: {}", format_listed(linked)),
        )),
    }
}

fn unsupported_refusal(method: &str) -> Refusal {
    Refusal::new(UNSUPPORTED, format!("a phone tab answers {VERB_NAMES}; not {method}"))
}

/// Checks an agent's call before it goes to the phone: a verb the phone
/// answers, params an object with the tab. Returns the params to send.
pub fn check(method: &str, params: &Value) -> Result<Map<String, Value>, Refusal> {
    if !supports(method) {
        return Err(unsupported_refusal(method));
    }
    let Some(params) = params.as_object() else {
        return Err(Refusal::new(BAD_REQUEST, "params must be an object"));
    };
    if !params.get("tab").and_then(Value::as_str).is_some_and(|tab| tab.starts_with("tab_")) {
        return Err(Refusal::new(BAD_REQUEST, "params.tab must name a tab_… id"));
    }
    Ok(params.clone())
}

fn estimate_map_json_len(map: &Map<String, Value>) -> usize {
    let mut total: usize = 2;
    for (k, v) in map {
        total = total.saturating_add(k.len()).saturating_add(6);
        match v {
            Value::String(s) => {
                total = total.saturating_add(s.len()).saturating_add(2);
            }
            Value::Object(inner) => {
                total = total.saturating_add(inner.len().saturating_mul(24));
            }
            Value::Array(items) => {
                total = total.saturating_add(items.len().saturating_mul(12));
            }
            _ => {
                total = total.saturating_add(16);
            }
        }
    }
    total
}

fn estimate_value_json_len(value: &Value) -> usize {
    match value {
        Value::String(s) => s.len().saturating_add(2),
        Value::Object(map) => estimate_map_json_len(map),
        Value::Array(items) => items.len().saturating_mul(12).saturating_add(2),
        _ => 16,
    }
}

fn push_u64(buf: &mut Vec<u8>, mut n: u64) {
    let mut digits = [0u8; 20];
    let mut pos = digits.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = digits.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(n % 10).unwrap_or(0));
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    if let Some(slice) = digits.get(pos..) {
        buf.extend_from_slice(slice);
    }
}

fn push_json_str(buf: &mut Vec<u8>, text: &str) {
    let bytes = text.as_bytes();
    if bytes.iter().all(|&b| b >= 0x20 && b != b'"' && b != b'\\') {
        buf.push(b'"');
        buf.extend_from_slice(bytes);
        buf.push(b'"');
    } else {
        let _ = serde_json::to_writer(buf, text);
    }
}

/// hostd → phone: one call, `{"id":N,"method":M,"params":{…}}\n`.
pub fn request_line(id: u64, method: &str, params: &Map<String, Value>) -> Vec<u8> {
    let cap = 48usize.saturating_add(method.len()).saturating_add(estimate_map_json_len(params));
    let mut line = Vec::with_capacity(cap);
    line.extend_from_slice(b"{\"id\":");
    push_u64(&mut line, id);
    line.extend_from_slice(b",\"method\":");
    push_json_str(&mut line, method);
    line.extend_from_slice(b",\"params\":");
    let _ = serde_json::to_writer(&mut line, params);
    line.extend_from_slice(b"}\n");
    line
}

/// A call as the phone reads it.
#[derive(Debug, Clone, PartialEq)]
pub struct Request {
    pub id: u64,
    pub method: String,
    pub tab: String,
    pub params: Map<String, Value>,
}

/// The phone's reading of one request line; `Err` with the id (when one was
/// readable) and the refusal to answer.
pub fn parse_request(line: &[u8]) -> Result<Request, (Option<u64>, Refusal)> {
    let value: Value = serde_json::from_slice(line)
        .map_err(|_| (None, Refusal::new(BAD_REQUEST, "one JSON line")))?;
    let Value::Object(mut obj) = value else {
        return Err((None, Refusal::new(BAD_REQUEST, "no id")));
    };
    let id =
        obj.get("id").and_then(Value::as_u64).ok_or((None, Refusal::new(BAD_REQUEST, "no id")))?;
    let method = match obj.remove("method") {
        Some(Value::String(s)) => s,
        _ => String::new(),
    };
    if !supports(&method) {
        return Err((Some(id), unsupported_refusal(&method)));
    }
    let params = match obj.remove("params") {
        Some(Value::Object(map)) => map,
        _ => return Err((Some(id), Refusal::new(BAD_REQUEST, "params must be an object"))),
    };
    let Some(tab) = params.get("tab").and_then(Value::as_str).filter(|tab| tab.starts_with("tab_"))
    else {
        return Err((Some(id), Refusal::new(BAD_REQUEST, "params.tab must name a tab_… id")));
    };
    let tab = tab.to_owned();
    Ok(Request { id, method, tab, params })
}

/// phone → hostd: the answer to call `id`, `{"id":N,"ok":true,"value":V}\n` or
/// `{"id":N,"error":{"code":C,"message":M}}\n`.
pub fn answer_line(id: u64, answer: Result<Value, (&str, &str)>) -> Vec<u8> {
    match answer {
        Ok(value) => {
            let cap = 48usize.saturating_add(estimate_value_json_len(&value));
            let mut line = Vec::with_capacity(cap);
            line.extend_from_slice(b"{\"id\":");
            push_u64(&mut line, id);
            line.extend_from_slice(b",\"ok\":true,\"value\":");
            let _ = serde_json::to_writer(&mut line, &value);
            line.extend_from_slice(b"}\n");
            line
        }
        Err((code, message)) => {
            let cap = 64usize.saturating_add(code.len()).saturating_add(message.len());
            let mut line = Vec::with_capacity(cap);
            line.extend_from_slice(b"{\"error\":{\"code\":");
            push_json_str(&mut line, code);
            line.extend_from_slice(b",\"message\":");
            push_json_str(&mut line, message);
            line.extend_from_slice(b"},\"id\":");
            push_u64(&mut line, id);
            line.extend_from_slice(b"}\n");
            line
        }
    }
}

/// hostd's reading of one answer line: the call's id and its result, the
/// refusal as `{code, message}`.
pub fn parse_answer(line: &[u8]) -> Option<(u64, Result<Value, Value>)> {
    let Value::Object(mut obj) = serde_json::from_slice::<Value>(line).ok()? else {
        return None;
    };
    let id = obj.get("id").and_then(Value::as_u64)?;
    if obj.get("ok").and_then(Value::as_bool) == Some(true) {
        return Some((id, Ok(obj.remove("value").unwrap_or(Value::Null))));
    }
    let error = obj.remove("error")?;
    let (code, message) = match error {
        Value::Object(mut err_obj) => {
            let code = match err_obj.remove("code") {
                Some(Value::String(s)) => s,
                _ => "operation.failed".to_owned(),
            };
            let message = match err_obj.remove("message") {
                Some(Value::String(s)) => s,
                _ => String::new(),
            };
            (code, message)
        }
        _ => ("operation.failed".to_owned(), String::new()),
    };
    let mut err_map = Map::new();
    err_map.insert("code".to_owned(), Value::String(code));
    err_map.insert("message".to_owned(), Value::String(message));
    Some((id, Err(Value::Object(err_map))))
}

#[cfg(test)]
mod tests;
