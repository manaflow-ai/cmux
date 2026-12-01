//! Stubbed `cloud_client_session` module (Cloud VM crates removed; `secure_origin` kept).

#![allow(dead_code)]

use url::Url;

pub(crate) fn secure_origin(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim().trim_end_matches('/');
    let url = Url::parse(trimmed)
        .map_err(|error| format!("the cmux API URL is invalid: {error}"))?;
    let is_loopback = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "::1"));
    if url.scheme() != "https" && !(url.scheme() == "http" && is_loopback) {
        return Err("the cmux API URL must use https (or http on localhost)".to_owned());
    }
    Ok(trimmed.to_owned())
}

pub(super) fn run_if_requested(_args: &[String]) -> Option<i32> {
    None
}

pub(super) fn run_words(global: &super::GlobalArgs, _rest: &[String]) -> i32 {
    super::app::failure(
        "unsupported",
        "cmux: cloud client-session is not available in this build",
        global.output,
        1,
    )
}
