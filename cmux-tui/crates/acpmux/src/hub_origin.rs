use anyhow::{Context, Result, anyhow};

/// A stored hub origin, checked as `host join` checks it.
pub(crate) fn checked(value: &str) -> Result<String> {
    origin(Some(value.to_owned()))
}

/// `value`, else `CMUX_PLATFORM_ORIGIN`, else production, checked as `host join` checks it.
pub(crate) fn origin(value: Option<String>) -> Result<String> {
    let named = value.or_else(cmux_cloud_client::backend::platform_origin_env);
    let value = named
        .clone()
        .unwrap_or_else(|| cmux_cloud_client::backend::Backend::Production.platform().to_owned());
    let parsed =
        reqwest::Url::parse(value.trim()).map_err(|_| anyhow!("hub origin is malformed"))?;
    let loopback = matches!(parsed.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    anyhow::ensure!(
        parsed.scheme() == "https" || (parsed.scheme() == "http" && loopback),
        "hub origin must use https"
    );
    anyhow::ensure!(
        parsed.path() == "/"
            && parsed.username().is_empty()
            && parsed.password().is_none()
            && parsed.query().is_none()
            && parsed.fragment().is_none(),
        "hub origin must contain only scheme, host and port"
    );
    let origin = parsed.origin().ascii_serialization();
    if named.is_some() {
        cmux_egress::allow_named(&origin);
    }
    Ok(origin)
}

pub(crate) fn http_client() -> Result<reqwest::Client> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    crate::happy_dial::http_client()
        .default_headers(cmux_build_space::headers()?)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(std::time::Duration::from_secs(10)) // timeout: the hub HTTP client must yield on an unavailable origin
        .build()
        .context("build hub client")
}
