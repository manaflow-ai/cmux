//! One reading of every Cloud refusal. cmux-platform's errors are Effect
//! tagged errors (`{"_tag": "MachineConflict", "code": "...", "message":
//! "..."}`); the generated client keeps each one as a byte stream (the
//! generator's normalization), and a proxy may answer with HTML. [`ApiError`]
//! keeps the status, the tag, the code and the message, whatever came back.

use cmux_cloud_machine::refusals;

fn fallback_message(status: u16, body: &[u8], trimmed_bytes: &[u8]) -> String {
    match trimmed_bytes.first() {
        None | Some(b'<') => format!("the Cloud API answered HTTP {status}"),
        Some(&b) if b < 0x80 => {
            if let Ok(text) = std::str::from_utf8(trimmed_bytes) {
                let text = text.trim();
                if text.is_empty() || text.starts_with('<') {
                    format!("the Cloud API answered HTTP {status}")
                } else {
                    match text.char_indices().nth(500) {
                        Some((idx, _)) => text.get(..idx).unwrap_or(text).to_owned(),
                        None => text.to_owned(),
                    }
                }
            } else {
                let text = String::from_utf8_lossy(body);
                let text = text.trim();
                if text.is_empty() || text.starts_with('<') {
                    format!("the Cloud API answered HTTP {status}")
                } else {
                    text.chars().take(500).collect()
                }
            }
        }
        _ => {
            let text = String::from_utf8_lossy(body);
            let text = text.trim();
            if text.is_empty() || text.starts_with('<') {
                format!("the Cloud API answered HTTP {status}")
            } else {
                text.chars().take(500).collect()
            }
        }
    }
}

use crate::error_decode::DecodedErrorBody;
#[cfg(feature = "http")]
use futures::StreamExt;

#[cfg(feature = "http")]
use crate::{ByteStream, Error};

/// The most of an error body that is read.
#[cfg(feature = "http")]
const MAX_ERROR_BODY: usize = 64 * 1024;

/// A refused or failed Cloud call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApiError {
    /// The HTTP status, when an answer came back.
    pub status: Option<u16>,
    /// The error's `_tag` (`MachineConflict`, ...), when the body had one.
    pub tag: Option<String>,
    /// The error's `code` (`machine.revoked`, ...), when the body had one.
    pub code: Option<String>,
    /// A message for a person: the body's `message`, or what went wrong.
    pub message: String,
    /// Whether the same call (with the same idempotency key) may succeed if
    /// sent again: the body's own `retryable` (cmux-platform#1192 sends one on
    /// every refusal); with none, the platform's table for its code
    /// ([`cmux_cloud_machine::refusals`]); with neither, a 429, a 502, 503 or
    /// 504 from a proxy, or no answer at all.
    pub retryable: bool,
    /// How long a rate limit (429) asks to wait before the same call again:
    /// its `retryAfterSeconds` or Retry-After, else the platform's default.
    pub retry_after: Option<std::time::Duration>,
}

impl std::fmt::Display for ApiError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match (self.status, &self.code) {
            (Some(status), Some(code)) => write!(f, "HTTP {status} {code}: {}", self.message),
            (Some(status), None) => write!(f, "HTTP {status}: {}", self.message),
            (None, _) => f.write_str(&self.message),
        }
    }
}

impl std::error::Error for ApiError {}

impl ApiError {
    /// Reads an answer with `status` and `body`.
    pub fn from_status(status: u16, body: &[u8]) -> Self {
        Self::from_answer(status, None, body)
    }

    /// Reads an answer with `status`, its Retry-After header and `body`.
    pub fn from_answer(status: u16, retry_after: Option<&str>, body: &[u8]) -> Self {
        let trimmed_bytes = body.trim_ascii();
        let first_json_byte = body.iter().find(|b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'));
        let parsed =
            if first_json_byte == Some(&b'{') { DecodedErrorBody::decode(body) } else { None };
        let (tag, code, message, retryable_hint, retry_after_s) = if let Some(decoded) = parsed {
            let retryable_hint = decoded.retryable();
            let retry_after_s = decoded.retry_after_s(retry_after);
            let DecodedErrorBody { top, nested_error } = decoded;
            let (nested_msg, nested_code, nested_tag) = match nested_error {
                Some(n) => (n.message, n.code, n.tag),
                None => (None, None, None),
            };
            let message = DecodedErrorBody::pick_str(top.message, nested_msg);
            let code = DecodedErrorBody::pick_str(top.code, nested_code);
            let tag = DecodedErrorBody::pick_str(top.tag, nested_tag);
            (tag, code, message, retryable_hint, retry_after_s)
        } else {
            let header = retry_after.and_then(|text| text.trim().parse::<u64>().ok());
            (None, None, None, None, header)
        };
        let message = message.unwrap_or_else(|| fallback_message(status, body, trimmed_bytes));
        let handling = refusals::handling(status, code.as_deref(), retryable_hint);
        let wait_s = retry_after_s.unwrap_or(refusals::DEFAULT_RETRY_AFTER_SECONDS);
        Self {
            status: Some(status),
            tag,
            code,
            message,
            retryable: handling != refusals::Handling::Final,
            retry_after: (handling == refusals::Handling::RetryAfter)
                .then(|| std::time::Duration::from_secs(wait_s)),
        }
    }

    /// A call that never got an answer (no route, a reset, a timeout).
    #[cfg(feature = "http")]
    pub fn unreachable(error: &reqwest::Error) -> Self {
        Self {
            status: None,
            tag: None,
            code: None,
            message: format!("could not reach the Cloud API: {error}"),
            retryable: true,
            retry_after: None,
        }
    }

    /// An answer this build cannot read.
    pub fn unreadable(what: impl std::fmt::Display) -> Self {
        Self {
            status: None,
            tag: None,
            code: Some("cloud.client.unreadable".to_owned()),
            message: format!("the Cloud API sent an answer this cmux cannot read: {what}"),
            retryable: false,
            retry_after: None,
        }
    }

    /// Reads a generated method's error.
    #[cfg(feature = "http")]
    pub async fn from_api(error: Error<ByteStream>) -> Self {
        match FailedCall::read(error).await {
            FailedCall::Refused { status, retry_after, body } => {
                Self::from_answer(status, retry_after.as_deref(), &body)
            }
            FailedCall::Unreachable(e) => Self::unreachable(&e),
            FailedCall::Unreadable(why) => Self::unreadable(why),
        }
    }
}

/// How a generated method's call failed, with a refusal's body as it came: for a caller that reads
/// more of it than an [`ApiError`] keeps.
#[cfg(feature = "http")]
#[derive(Debug)]
pub enum FailedCall {
    /// The platform answered with an error status.
    Refused { status: u16, retry_after: Option<String>, body: Vec<u8> },
    /// No answer came back.
    Unreachable(reqwest::Error),
    /// The answer is not what the spec says.
    Unreadable(String),
}

#[cfg(feature = "http")]
impl FailedCall {
    /// Reads `error`, a refusal's body included.
    pub async fn read(error: Error<ByteStream>) -> Self {
        match error {
            Error::ErrorResponse(response) => {
                let status = response.status().as_u16();
                let retry_after = retry_after_header(response.headers());
                let mut stream = response.into_inner().into_inner();
                let mut body = Vec::new();
                while body.len() < MAX_ERROR_BODY {
                    match stream.next().await {
                        Some(Ok(chunk)) => append_capped(&mut body, &chunk),
                        _ => break,
                    }
                }
                Self::Refused { status, retry_after, body }
            }
            Error::UnexpectedResponse(mut response) => {
                let status = response.status().as_u16();
                let retry_after = retry_after_header(response.headers());
                let mut body = Vec::new();
                while body.len() < MAX_ERROR_BODY {
                    match response.chunk().await {
                        Ok(Some(chunk)) => append_capped(&mut body, &chunk),
                        _ => break,
                    }
                }
                Self::Refused { status, retry_after, body }
            }
            Error::CommunicationError(e) | Error::ResponseBodyError(e) => Self::Unreachable(e),
            Error::InvalidResponsePayload(_, e) => Self::Unreadable(e.to_string()),
            other => Self::Unreadable(other.to_string()),
        }
    }
}

#[cfg(feature = "http")]
fn retry_after_header(headers: &reqwest::header::HeaderMap) -> Option<String> {
    headers.get(reqwest::header::RETRY_AFTER)?.to_str().ok().map(str::to_owned)
}

#[cfg(feature = "http")]
fn append_capped(body: &mut Vec<u8>, chunk: &[u8]) {
    let room = MAX_ERROR_BODY.saturating_sub(body.len());
    body.extend_from_slice(chunk.get(..room).unwrap_or(chunk));
}

#[cfg(all(test, feature = "http"))]
mod tests {
    use super::*;

    #[test]
    fn a_tagged_platform_error_keeps_its_tag_code_and_message() {
        let e = ApiError::from_status(
            409,
            br#"{"_tag":"MachineConflict","code":"machine.capacity","message":"no room"}"#,
        );
        assert_eq!(e.tag.as_deref(), Some("MachineConflict"));
        assert_eq!(e.code.as_deref(), Some("machine.capacity"));
        assert_eq!(e.message, "no room");
        assert!(!e.retryable);
        assert_eq!(e.to_string(), "HTTP 409 machine.capacity: no room");
    }

    #[test]
    fn a_wire_error_body_reads_the_same_way() {
        let e = ApiError::from_status(
            503,
            br#"{"error":{"code":"cloud.provider.unavailable","message":"later"}}"#,
        );
        assert_eq!(e.code.as_deref(), Some("cloud.provider.unavailable"));
        assert!(e.retryable);
    }

    /// Every code of cmux-platform's refusal table (cmux-platform#1192), as #1192 answers it:
    /// the body's `retryable` decides, not the status (a busy machine's 409 is retried, a final
    /// 503 is not, a cap's 403 never).
    #[test]
    fn every_platform_refusal_is_retried_as_its_body_says() {
        use cmux_cloud_machine::refusals::{Handling, PLATFORM};
        for refusal in PLATFORM {
            let body = serde_json::json!({
                "_tag": "MachineRefusal", "code": refusal.code, "message": "m",
                "retryable": refusal.retryable,
            });
            let e = ApiError::from_status(refusal.status, body.to_string().as_bytes());
            assert_eq!(
                e.retryable,
                refusal.handling() != Handling::Final,
                "{} {}",
                refusal.status,
                refusal.code
            );
        }
        let limited = ApiError::from_answer(
            429,
            Some("7"),
            br#"{"_tag":"MachineRateLimited","code":"cloud.rate_limited","retryable":true,"retryAfterSeconds":42}"#,
        );
        assert_eq!(limited.retry_after, Some(std::time::Duration::from_secs(42)));
        let header_only = ApiError::from_answer(429, Some("7"), b"");
        assert_eq!(header_only.retry_after, Some(std::time::Duration::from_secs(7)));
        assert!(header_only.retryable, "no body: the status decides");
        let busy = ApiError::from_status(409, br#"{"code":"cloud.machine.busy","retryable":true}"#);
        assert_eq!(busy.retry_after, None, "only a rate limit waits a window");
        // A 503 that says it is final.
        let e = ApiError::from_status(
            503,
            br#"{"code":"machine.placement_unavailable","retryable":false,"cause":"x: y"}"#,
        );
        assert!(!e.retryable);
    }

    #[test]
    fn an_html_proxy_page_is_not_shown_as_the_message() {
        let e = ApiError::from_status(502, b"<html>bad gateway</html>");
        assert_eq!(e.message, "the Cloud API answered HTTP 502");
        assert!(e.retryable);
        assert_eq!(e.code, None);
    }

    #[test]
    fn from_answer_handles_precedence_non_string_fields_and_invalid_json() {
        // Top-level null/empty field blocks fallback to nested error, matching Value::get().or_else().
        let body = br#"{"code":null,"message":"","error":{"code":"nested.code","message":"nested msg","retryable":true,"details":{"retry_after_ms":2500}}}"#;
        let e = ApiError::from_answer(429, None, body);
        assert_eq!(e.code, None);
        assert_eq!(e.message, std::str::from_utf8(body).expect("utf8"));
        assert!(e.retryable);
        assert_eq!(e.retry_after, Some(std::time::Duration::from_secs(3)));

        // Nested error supplies fields when top-level keys are absent, and skips unknown fields.
        let nested = br#"{"error":{"_tag":"RateLimited","code":"cloud.rate_limited","message":"slow down","retryable":true,"retryAfterSeconds":9},"extra":[1,{"k":"v"}]}"#;
        let e2 = ApiError::from_answer(429, Some("4"), nested);
        assert_eq!(e2.tag.as_deref(), Some("RateLimited"));
        assert_eq!(e2.code.as_deref(), Some("cloud.rate_limited"));
        assert_eq!(e2.message, "slow down");
        assert_eq!(e2.retry_after, Some(std::time::Duration::from_secs(9)));

        // Non-RFC-8259 whitespace before JSON fails JSON parse and falls back cleanly.
        let bad_ws = b"\x0c{\"code\":\"x\",\"message\":\"hi\"}";
        let e3 = ApiError::from_answer(500, None, bad_ws);
        assert_eq!(e3.code, None);

        // Plain-text body over 500 chars is truncated at 500 Unicode scalar values.
        let long_txt = "é".repeat(600);
        let e4 = ApiError::from_answer(500, None, long_txt.as_bytes());
        assert_eq!(e4.message.chars().count(), 500);
    }
}
