//! Canonical HTTPS origin validation shared by `pairing::api_origin` and `pairing::identity::read`.

use crate::error::{Error, Result};

/// Canonical HTTPS origin only: no path, userinfo, query or fragment.
pub fn api_origin(input: &str) -> Result<String> {
    let url = url::Url::parse(input).map_err(|_| Error::rejected("server.pair.invalid_api"))?;
    if url.scheme() != "https"
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.path() != "/"
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(Error::rejected("server.pair.invalid_api"));
    }
    Ok(url.as_str().trim_end_matches('/').into())
}
