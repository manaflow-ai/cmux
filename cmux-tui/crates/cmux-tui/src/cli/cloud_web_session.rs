//! `cmux cloud web-session`: opening cmux's own site signed in. The Mac app runs it before a page of
//! its sign-in web origin opens in a cmux browser tab (billing, checkout, pricing, a team page, a link
//! in a chat), with the request on stdin (the tokens never go in argv), and reads one line:
//!
//! - `{"kind": "plain", "reason": …}`: open the page as it is (signed out, another site, the profile
//!   already holds the web's session);
//! - `{"kind": "cookies", "after": …, "cookies": [{name, value, domain, path, secure, httpOnly, sameSite,
//!   expiresAt}]}`: write these into the tab's browser profile, then open the page;
//! - `{"kind": "failed", "step": "mint"|"exchange"|"invalid", "status"?: …}`: open the page as it is.
//!
//! A handoff mints a NEW 7-day session for the browser (`POST /api/auth/session-handoff` with the app's
//! own tokens), so signing out on the web never ends the app's session, and trades it at
//! `POST /handler/app-session-handoff` for the web's cookies (cmux-cloud-config `web_session`).
//!
//! ```json
//! {"authWebOrigin": "https://cmux.com", "url": "https://cmux.com/dashboard/billing", "signedIn": true,
//!  "stackProjectId": "…", "bundleId": "com.cmuxterm.app.nightly", "cookieNames": ["…"],
//!  "accessToken": "…", "refreshToken": "…"}
//! ```

use crate::block_on::BlockOnErased as _;
use std::io::{Read as _, Write as _};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use cmux_cloud_config::handoff::{self, MintAnswer};
use cmux_cloud_config::web_session::{self, Facts, Plan};
use serde::Deserialize;
use serde_json::{Value, json};

// timeout: one call's bound; the app bounds the whole handoff and opens the page as it is after it.
const CALL_TIMEOUT: Duration = Duration::from_secs(5);

/// `Some(exit code)` when `args` is `cloud web-session`.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (_global, command_args) = super::parse_globals(args).ok()?;
    let [cloud, noun, rest @ ..] = command_args.as_slice() else { return None };
    if cloud != "cloud" || noun != "web-session" {
        return None;
    }
    let answer = if rest.is_empty() {
        let mut input = Vec::new();
        match std::io::stdin().read_to_end(&mut input) {
            Ok(_) => run_blocking(&input),
            Err(_) => failed("invalid", None),
        }
    } else {
        failed("invalid", None)
    };
    let mut stdout = std::io::stdout().lock();
    let written = writeln!(stdout, "{answer}").and_then(|()| stdout.flush());
    Some(if written.is_ok() { 0 } else { 1 })
}

fn run_blocking(input: &[u8]) -> Value {
    let _ = rustls::crypto::ring::default_provider().install_default();
    match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime.block_on_erased(run(input)),
        Err(_) => failed("invalid", None),
    }
}

fn failed(step: &str, status: Option<u16>) -> Value {
    match status {
        Some(status) => json!({"kind": "failed", "step": step, "status": status}),
        None => json!({"kind": "failed", "step": step}),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Input {
    #[serde(flatten)]
    facts: Facts,
    #[serde(default)]
    access_token: String,
    #[serde(default)]
    refresh_token: String,
}

/// One stdin request's answer.
pub(super) async fn run(input: &[u8]) -> Value {
    let Ok(input) = serde_json::from_slice::<Input>(input) else { return failed("invalid", None) };
    let mut facts = input.facts;
    facts.signed_in =
        facts.signed_in && !input.access_token.is_empty() && !input.refresh_token.is_empty();
    let Plan::Handoff { mint, exchange_url, exchange_headers, after } = web_session::plan(&facts)
    else {
        return json!(web_session::plan(&facts));
    };
    // The browser's own session, minted with the app's tokens.
    let Ok(body) = serde_json::to_string(&mint.body) else { return failed("invalid", None) };
    let minted = match post(
        &mint.url,
        Some(&input.access_token),
        &[("x-stack-refresh-token", &input.refresh_token), ("content-type", "application/json")],
        body,
    )
    .await
    {
        Ok((status, _, body)) => match handoff::mint_answer(status, body.as_bytes()) {
            MintAnswer::Result(result) => result,
            MintAnswer::Refusal(_) => return failed("mint", Some(status)),
        },
        Err(()) => return failed("mint", None),
    };
    let (Some(access), Some(refresh)) = (
        minted.get("access_token").and_then(Value::as_str),
        minted.get("refresh_token").and_then(Value::as_str),
    ) else {
        return failed("mint", None);
    };
    // Traded for the web's cookies: no bearer, the native markers, the form body.
    let headers: Vec<(&str, &str)> =
        exchange_headers.iter().map(|(name, value)| (name.as_str(), value.as_str())).collect();
    let form = web_session::exchange_form(&after, access, refresh);
    let (status, response_headers, _) = match post(&exchange_url, None, &headers, form).await {
        Ok(answer) => answer,
        Err(()) => return failed("exchange", None),
    };
    let ready = response_headers.ready.as_deref();
    if !web_session::exchange_answer(status, ready) {
        return failed("exchange", Some(status));
    }
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_secs());
    let cookies = web_session::cookies(&response_headers.set_cookies, now);
    if !web_session::has_web_session(
        &cookies.iter().map(|cookie| cookie.name.clone()).collect::<Vec<_>>(),
        &facts.stack_project_id,
    ) {
        return failed("exchange", Some(status));
    }
    json!({"kind": "cookies", "after": after, "cookies": cookies})
}

/// The answer headers the handoff reads.
struct Headers {
    ready: Option<String>,
    set_cookies: Vec<String>,
}

/// One POST; the status, the headers the handoff reads, and the body. Redirects are never followed.
async fn post(
    url: &str,
    bearer: Option<&str>,
    headers: &[(&str, &str)],
    body: String,
) -> Result<(u16, Headers, String), ()> {
    let user_agent = concat!("cmux/", env!("CARGO_PKG_VERSION"));
    let (_base, http) =
        cmux_cloud_client::http(url, bearer, None, user_agent, CALL_TIMEOUT).map_err(|_| ())?;
    let mut builder = http.post(url).body(body);
    for (name, value) in headers {
        let name = reqwest::header::HeaderName::try_from(*name).map_err(|_| ())?;
        let mut value = reqwest::header::HeaderValue::try_from(*value).map_err(|_| ())?;
        value.set_sensitive(true);
        builder = builder.header(name, value);
    }
    let response = builder.send().await.map_err(|_| ())?;
    let status = response.status().as_u16();
    let read = |name: &str| {
        response
            .headers()
            .get_all(name)
            .iter()
            .filter_map(|v| v.to_str().ok().map(str::to_owned))
            .collect::<Vec<_>>()
    };
    let headers = Headers {
        ready: read(web_session::HANDOFF_HEADER).into_iter().next(),
        set_cookies: read("set-cookie"),
    };
    let body = response.text().await.unwrap_or_default();
    Ok((status, headers, body))
}

#[cfg(test)]
#[path = "cloud_web_session_tests.rs"]
mod tests;
