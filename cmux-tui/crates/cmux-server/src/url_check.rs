//! Pure-std URL scheme/authority check shared by `cloud_http` and `store::fetch`.

use crate::error::{Error, Result};

/// The scheme and authority rules: `https://host[:port]/…` without userinfo
/// (`https://cmux.com@evil.example/` is refused), `http://` only when
/// `allow_http`.
pub fn check_url(url: &str, allow_http: bool) -> Result<()> {
    let rest = match url.split_once("://") {
        Some(("https", rest)) => rest,
        Some(("http", rest)) if allow_http => rest,
        _ => return Err(Error::rejected(format!("refusing a non-HTTPS URL: {url}"))),
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty()
        || authority.contains('@')
        || url.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return Err(Error::rejected(format!("refusing a malformed URL: {url}")));
    }
    Ok(())
}
