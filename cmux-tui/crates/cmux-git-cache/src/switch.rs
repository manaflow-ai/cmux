//! The per-chat off switch: `CMUX_GIT_CACHE=0` in a chat's environment. git sends no
//! environment to a server, but it runs the proxy's credential helper as its own child, so the
//! helper sees the chat's environment. The proxy answers a ref advertisement that comes with no
//! credential with a challenge (401), git asks the helper, and the helper answers with
//! [`OFF_USER`] when the switch is off, the person's github.com credential when they have one,
//! else [`ANON_USER`]. The proxy passes an [`OFF_USER`] caller's whole clone through to github.com
//! and treats [`ANON_USER`] as no credential. The markers never leave this machine.

pub const ENV: &str = "CMUX_GIT_CACHE";
/// The machine-wide transport switch every cmux rewrite honours (`cmux-transport-rewrite`).
pub const TRANSPORT_ENV: &str = "CMUX_TRANSPORT_REWRITE";
pub const OFF_USER: &str = "cmux-git-cache-off";
pub const ANON_USER: &str = "cmux-git-cache-anon";
/// `Basic base64("cmux-git-cache-off:x")`, what git sends for the helper's [`marker`].
pub const OFF_AUTHORIZATION: &str = "Basic Y211eC1naXQtY2FjaGUtb2ZmOng=";
/// `Basic base64("cmux-git-cache-anon:x")`.
pub const ANON_AUTHORIZATION: &str = "Basic Y211eC1naXQtY2FjaGUtYW5vbjp4";

/// True when `value` turns the cache off (`0`, `off`, `false`, `no`).
pub fn off_value(value: &[u8]) -> bool {
    let Ok(s) = std::str::from_utf8(value) else { return false };
    let s = s.trim();
    s == "0"
        || s.eq_ignore_ascii_case("off")
        || s.eq_ignore_ascii_case("false")
        || s.eq_ignore_ascii_case("no")
}

/// This process's switch (the helper's, which is the chat's git's).
pub fn env_off() -> bool {
    [ENV, TRANSPORT_ENV]
        .iter()
        .any(|name| std::env::var_os(name).is_some_and(|v| off_value(v.as_encoded_bytes())))
}

/// The helper's answer with the switch off: the off marker, carrying the person's own
/// credential (`USER:PASSWORD`) as its password so the proxy can hand it to github.com.
pub fn off_answer(filled: Option<&str>) -> String {
    let Some(text) = filled else { return marker(OFF_USER) };
    let mut user = None;
    let mut password = None;
    for l in text.lines() {
        if user.is_none()
            && let Some(u) = l.strip_prefix("username=")
        {
            user = Some(u);
        } else if password.is_none()
            && let Some(p) = l.strip_prefix("password=")
        {
            password = Some(p);
        }
    }
    match password {
        Some(password) => {
            let user = user.unwrap_or("x-access-token");
            format!("username={OFF_USER}\npassword={user}:{password}\n")
        }
        None => marker(OFF_USER),
    }
}

/// For an off caller, the `Authorization` github.com gets: the person's credential the helper
/// carried, or none.
pub fn off_upstream(authorization: &[u8]) -> Option<String> {
    use base64::Engine as _;
    let b64 = base64::engine::general_purpose::STANDARD;
    let encoded = std::str::from_utf8(authorization).ok()?.strip_prefix("Basic ")?.trim();
    let mut stack = [0u8; 256];
    let heap;
    let decoded_bytes: &[u8] = match b64.decode_slice(encoded, &mut stack) {
        Ok(n) => stack.get(..n)?,
        Err(base64::DecodeSliceError::OutputSliceTooSmall) => {
            heap = b64.decode(encoded).ok()?;
            &heap
        }
        Err(base64::DecodeSliceError::DecodeError(_)) => return None,
    };
    let decoded = std::str::from_utf8(decoded_bytes).ok()?;
    let inner = decoded.strip_prefix(OFF_USER)?.strip_prefix(':')?;
    if !inner.contains(':') {
        return None;
    }
    let mut out =
        String::with_capacity(6usize.saturating_add(inner.len().div_ceil(3).saturating_mul(4)));
    out.push_str("Basic ");
    b64.encode_string(inner.as_bytes(), &mut out);
    Some(out)
}

fn is_off(authorization: &[u8]) -> bool {
    use base64::Engine as _;
    if authorization == OFF_AUTHORIZATION.as_bytes() {
        return true;
    }
    let Ok(v) = std::str::from_utf8(authorization) else { return false };
    let Some(encoded) = v.strip_prefix("Basic ") else { return false };
    let trimmed = encoded.trim();
    let b64 = base64::engine::general_purpose::STANDARD;
    let mut stack = [0u8; 256];
    let heap;
    let decoded: &[u8] = match b64.decode_slice(trimmed, &mut stack) {
        Ok(n) => match stack.get(..n) {
            Some(s) => s,
            None => return false,
        },
        Err(base64::DecodeSliceError::OutputSliceTooSmall) => match b64.decode(trimmed) {
            Ok(v) => {
                heap = v;
                &heap
            }
            Err(_) => return false,
        },
        Err(base64::DecodeSliceError::DecodeError(_)) => return false,
    };
    decoded.starts_with(OFF_USER.as_bytes()) && decoded.get(OFF_USER.len()) == Some(&b':')
}

/// The credential-helper answer for a marker user.
pub fn marker(user: &str) -> String {
    format!("username={user}\npassword=x\n")
}

/// A helper request about one of the markers (git's `store` or `erase` after using it).
pub fn names_marker(request: &str) -> bool {
    request
        .lines()
        .any(|l| l.strip_prefix("username=").is_some_and(|u| u == OFF_USER || u == ANON_USER))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Caller {
    /// No `Authorization`: git has not asked the helper yet.
    Unasked,
    /// The chat turned the cache off.
    Off,
    /// The helper had no credential: anonymous upstream.
    Anon,
    /// A real credential, passed upstream as is.
    Credential,
}

pub fn classify(authorization: Option<&[u8]>) -> Caller {
    match authorization {
        None => Caller::Unasked,
        Some(v) if v == ANON_AUTHORIZATION.as_bytes() => Caller::Anon,
        Some(v) if is_off(v) => Caller::Off,
        Some(_) => Caller::Credential,
    }
}

#[cfg(test)]
#[path = "switch_tests.rs"]
mod tests;
