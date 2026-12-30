//! The display-safe error vocabulary of the sign-in flows and its one-line failure detail
//! (AuthError.swift, AuthError+DisplaySafe.swift, AuthError+FailureDetail.swift). The localized
//! sentences stay in the app; this decides which case an error is and what the detail line says.

use std::fmt::Write as _;

use crate::error::StackError;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AuthError {
    /// No network connectivity; the flow failed fast.
    Offline,
    /// A transport-level failure.
    NetworkError,
    /// A bounded sign-in phase hit its deadline.
    TimedOut,
    /// The auth server failed: the status (0 when unknown) and a stable reason.
    ServerError(u16, String),
    /// The magic-link or OTP code was missing or rejected.
    InvalidCode,
    /// The hosted sign-in callback had no token payload or did not match the attempt.
    InvalidCallback,
    /// The browser auth session closed before a valid callback (a diagnostic reason).
    BrowserSignInFailed(String),
    /// The session is no longer valid: sign in again.
    Unauthorized,
    /// A credential failure (wrong email or password).
    AuthFailure,
    /// The person cancelled; nothing to show.
    Cancelled,
    /// Stack answered 429; the session is untouched and the flow retries on its own.
    RateLimited,
    /// Stack refused the sign-in's redirect address (`REDIRECT_URL_NOT_WHITELISTED`): the auth
    /// project does not trust it. Carries the refused origin when Stack named it. The screen says
    /// "This build's sign-in address isn't allowed on <backend>." instead of the generic error.
    RedirectNotAllowed { origin: Option<String> },
}

fn push_ascii_lowercase(out: &mut String, text: &str) {
    let start = out.len();
    out.push_str(text);
    if let Some(tail) = out.get_mut(start..) {
        tail.make_ascii_lowercase();
    }
}

fn push_ascii_uppercase(out: &mut String, text: &str) {
    let start = out.len();
    out.push_str(text);
    if let Some(tail) = out.get_mut(start..) {
        tail.make_ascii_uppercase();
    }
}

/// The origin (`scheme://host[:port]`) of the redirect URL a `REDIRECT_URL_NOT_WHITELISTED`
/// answer names in its `details.redirect_url`, when it names one.
pub fn rejected_redirect_origin(error: &StackError) -> Option<String> {
    let StackError::Known { details: Some(details), .. } = error else {
        return None;
    };
    let url = details.get("redirect_url")?.as_str()?;
    let (scheme, rest) = url.split_once("://")?;
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let authority = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    if scheme.is_empty() || authority.is_empty() {
        return None;
    }
    let mut out = String::with_capacity(scheme.len() + 3 + authority.len());
    push_ascii_lowercase(&mut out, scheme);
    out.push_str("://");
    push_ascii_lowercase(&mut out, authority);
    Some(out)
}

/// The Stack codes the sign-in screen renders by itself: the display-safe mapping leaves them.
/// Matched upper-cased, so the SDK's own lower-case `parse_error` and `invalid_url` count too.
const fn is_rendered_code(upper: &[u8]) -> bool {
    matches!(
        upper,
        b"SCHEMA_ERROR"
            | b"USER_EMAIL_ALREADY_EXISTS"
            | b"VERIFICATION_CODE_ERROR"
            | b"INVALID_OTP"
            | b"OTP_EXPIRED"
            | b"RATE_LIMIT"
            | b"RATE_LIMITED"
            | b"EMAIL_PASSWORD_MISMATCH"
            | b"USER_NOT_FOUND"
            | b"PASSKEY_AUTHENTICATION_FAILED"
            | b"PASSKEY_WEBAUTHN_ERROR"
            | b"INVALID_TOTP_CODE"
            | b"OAUTH_PROVIDER_ACCOUNT_ID_ALREADY_USED_FOR_SIGN_IN"
            | b"INVALID_APPLE_CREDENTIALS"
            | b"APPLE_SIGNIN_NOT_CONFIGURED"
            | b"APPLE_SIGNIN_NOT_HANDLED"
            | b"APPLE_SIGNIN_INVALID_RESPONSE"
            | b"APPLE_SIGNIN_FAILED"
            | b"APPLE_SIGNIN_NOT_INTERACTIVE"
            | b"APPLE_SIGNIN_ERROR"
            | b"OAUTH_ERROR"
            | b"MISSING_CODE"
            | b"PARSE_ERROR"
            | b"INVALID_RESPONSE"
            | b"INVALID_URL"
    )
}

impl AuthError {
    /// The display-safe case of a Stack failure, or `None` when the screen renders its code
    /// itself (schema, OTP, rate limit, ...). Auth failures collapse to [`AuthError::Unauthorized`],
    /// a cancelled OAuth to [`AuthError::Cancelled`], everything else to a generic server error.
    ///
    /// As in Swift, a transport failure arrives here already wrapped by the Stack client
    /// (`network_error`), so it reads as the generic server error, not [`AuthError::NetworkError`].
    pub fn display_safe(error: &StackError) -> Option<AuthError> {
        let code = error.code().as_bytes();
        // Every known code above is pure ASCII and at most 50 bytes.
        let mut stack_buf = [0_u8; 64];
        let Some(upper) = stack_buf.get_mut(..code.len()) else {
            return Some(AuthError::ServerError(0, "auth_failed".to_owned()));
        };
        upper.copy_from_slice(code);
        upper.make_ascii_uppercase();
        if upper == b"OAUTH_CANCELLED" {
            return Some(AuthError::Cancelled);
        }
        if upper == b"REDIRECT_URL_NOT_WHITELISTED" {
            return Some(AuthError::RedirectNotAllowed { origin: rejected_redirect_origin(error) });
        }
        if is_rendered_code(upper) {
            return None;
        }
        Some(match &*upper {
            b"UNAUTHORIZED" | b"INVALID_TOKEN" | b"TOKEN_EXPIRED" => AuthError::Unauthorized,
            _ => AuthError::ServerError(0, "auth_failed".to_owned()),
        })
    }

    /// Whether a cached session that failed validation with this error is cleared: only a hard
    /// [`AuthError::Unauthorized`]; a transient failure keeps it.
    pub fn clears_cached_session(&self) -> bool {
        *self == AuthError::Unauthorized
    }

    /// The detail line an error screen shows and copies: the code, the HTTP status and Stack's
    /// request id, never a token, a URL or a message body.
    pub fn failure_detail_for(error: &StackError) -> String {
        let code = error.code();
        let status =
            (!matches!(error, StackError::OAuth { .. })).then(|| error.http_status()).flatten();
        let request_id = error.request_id().filter(|id| !id.is_empty());
        let capacity = code.len()
            + if status.is_some() { 14 } else { 0 }
            + request_id.map_or(0, |id| 16 + id.len());
        let mut out = String::with_capacity(capacity);
        push_ascii_uppercase(&mut out, code);
        // The SDK attaches the status only to answers it read the Stack headers of.
        if let Some(status) = status {
            let _ = write!(out, " · HTTP {status}");
        }
        if let Some(id) = request_id {
            out.push_str(" · Request ID ");
            out.push_str(id);
        }
        out
    }

    /// The detail line of this display-safe error.
    pub fn failure_detail(&self) -> String {
        match self {
            AuthError::Offline => "OFFLINE".to_owned(),
            AuthError::NetworkError => "NETWORK_ERROR".to_owned(),
            AuthError::TimedOut => "TIMED_OUT".to_owned(),
            AuthError::ServerError(status, code) if *status > 0 => {
                let mut out = String::with_capacity(code.len() + 14);
                push_ascii_uppercase(&mut out, code);
                let _ = write!(out, " · HTTP {status}");
                out
            }
            AuthError::ServerError(_, code) => code.to_ascii_uppercase(),
            AuthError::InvalidCode => "INVALID_CODE".to_owned(),
            AuthError::InvalidCallback => "INVALID_CALLBACK".to_owned(),
            AuthError::BrowserSignInFailed(_) => "BROWSER_SIGN_IN_FAILED".to_owned(),
            AuthError::Unauthorized => "UNAUTHORIZED".to_owned(),
            AuthError::AuthFailure => "AUTH_FAILURE".to_owned(),
            AuthError::Cancelled => "CANCELLED".to_owned(),
            AuthError::RateLimited => "RATE_LIMITED".to_owned(),
            AuthError::RedirectNotAllowed { .. } => "REDIRECT_URL_NOT_WHITELISTED".to_owned(),
        }
    }
}

#[cfg(test)]
#[path = "auth_error_tests.rs"]
mod tests;
