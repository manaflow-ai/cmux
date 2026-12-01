//! `cmux cloud web-session`: opening cmux's own site signed in. The Mac app runs it before a page of
//! its sign-in web origin opens in a cmux browser tab (billing, checkout, pricing, a team page, a link
//! in a chat), with the request on stdin (the tokens never go in argv), and reads one line:
//!
//! - `{"kind": "plain", "reason": …}`: open the page as it is (signed out, another site, the profile
//!   already holds the web's session, no platform for this build);
//! - `{"kind": "cookies", "after": …, "cookies": [{name, value, domain, path, secure, httpOnly, sameSite,
//!   expiresAt}]}`: write these into the tab's browser profile, then open the page;
//! - `{"kind": "failed", "step": "session"|"invalid", "status"?: …}`: open the page as it is.
//!
//! A handoff asks cmux's platform (`POST /v1/web-session`, the app's access token as the bearer, its
//! refresh token in a header, the page in the body) for the web's session cookies of a NEW 7-day
//! session of the same person, so signing out on the web never ends the app's session
//! (cmux-cloud-config `web_session`). The platform's origin is the request's `platformOrigin`, else
//! `CMUX_PLATFORM_ORIGIN`, else the platform of the deployment whose sign-in web origin this is.
//!
//! ```json
//! {"authWebOrigin": "https://cmux.com", "url": "https://cmux.com/dashboard/billing", "signedIn": true,
//!  "stackProjectId": "…", "bundleId": "com.cmuxterm.app.nightly", "cookieNames": ["…"],
//!  "accessToken": "…", "refreshToken": "…"}
//! ```

use std::io::{Read as _, Write as _};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use cmux_cloud_config::web_session::{self, Facts, Plan};
use cmux_cloud_environment::{LOCAL_DEPLOYMENT, PRODUCTION_DEPLOYMENT, STAGING_DEPLOYMENT};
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
        Ok(runtime) => runtime.block_on(run(input)),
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

/// The platform that serves `auth_web_origin`'s deployment: the one the environment names, else the
/// deployment row whose sign-in web origin it is. Development's backend shares staging's web and
/// sign-in project, so its pages get staging's platform.
fn platform_of(auth_web_origin: &str) -> Option<String> {
    if let Some(named) = cmux_cloud_client::backend::platform_origin_env() {
        return Some(named);
    }
    let web = auth_web_origin.trim().trim_end_matches('/');
    [PRODUCTION_DEPLOYMENT, STAGING_DEPLOYMENT, LOCAL_DEPLOYMENT]
        .iter()
        .find(|deployment| deployment.auth_web_origin == web)
        .map(|deployment| deployment.platform_origin.to_owned())
}

/// One stdin request's answer.
pub(super) async fn run(input: &[u8]) -> Value {
    let Ok(input) = serde_json::from_slice::<Input>(input) else { return failed("invalid", None) };
    let mut facts = input.facts;
    facts.signed_in =
        facts.signed_in && !input.access_token.is_empty() && !input.refresh_token.is_empty();
    if facts.platform_origin.as_deref().is_none_or(|origin| origin.trim().is_empty()) {
        facts.platform_origin = platform_of(&facts.auth_web_origin);
    }
    let Plan::Handoff { session_url, page, after } = web_session::plan(&facts) else {
        return json!(web_session::plan(&facts));
    };
    // The web's session cookies of a new session of this person, for the app's whole session.
    let (status, body) =
        match post(&session_url, &input.access_token, &input.refresh_token, json!({"url": page}))
            .await
        {
            Ok(answer) => answer,
            Err(()) => return failed("session", None),
        };
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_secs());
    match web_session::session_answer(status, body.as_bytes(), &facts.stack_project_id, now) {
        Some(cookies) => json!({"kind": "cookies", "after": after, "cookies": cookies}),
        None => failed("session", Some(status)),
    }
}

/// The platform call; its status and body. Redirects are never followed.
async fn post(url: &str, access: &str, refresh: &str, body: Value) -> Result<(u16, String), ()> {
    let user_agent = concat!("cmux/", env!("CARGO_PKG_VERSION"));
    let (_base, http) = cmux_cloud_client::http(url, Some(access), None, user_agent, CALL_TIMEOUT)
        .map_err(|_| ())?;
    let mut refresh = reqwest::header::HeaderValue::try_from(refresh).map_err(|_| ())?;
    refresh.set_sensitive(true);
    let response = http
        .post(url)
        .header(web_session::REFRESH_HEADER, refresh)
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .body(body.to_string())
        .send()
        .await
        .map_err(|_| ())?;
    let status = response.status().as_u16();
    Ok((status, response.text().await.unwrap_or_default()))
}

#[cfg(test)]
#[path = "cloud_web_session_tests.rs"]
mod tests;
