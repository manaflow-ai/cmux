//! OAuth 2.1 sign-in to a remote MCP server (the MCP authorization spec):
//! protected resource metadata (RFC 9728), authorization server metadata
//! (RFC 8414, else OpenID discovery), dynamic client registration (RFC 7591)
//! as a native public client, PKCE S256, the `resource` parameter (RFC 8707)
//! and a one-shot loopback redirect on 127.0.0.1. The rules (URL checks,
//! S256 required, state and `iss` checks) are cmux-mcp-connect's.
//!
//! The hub starts a sign-in when a server answers 401: it answers the Chief
//! with the authorize URL, which the Chief opens for the person (its
//! auth-escalation flow). The loopback listener waits off the turn; when the
//! person approves, the tokens are stored and the Chief wakes with a note.

use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::time::{Duration, Instant};

use cmux_mcp_connect::discovery::{self, AuthServer, AuthorizeRequest, ProtectedResource};
use cmux_mcp_connect::pkce;
use serde_json::Value;

use super::store::OAuthTokens;

/// How long the loopback listener waits for the person.
pub const SIGN_IN_WINDOW: Duration = Duration::from_secs(20 * 60);

pub struct Started {
    pub authorize_url: String,
    pub listener: TcpListener,
    pub pending: Pending,
}

pub struct Pending {
    pub auth: AuthServer,
    pub state: String,
    pub verifier: String,
    pub redirect_uri: String,
    pub client_id: String,
    pub resource: String,
    /// The registry's title for the server (`Linear`), for the signed-in page; None off the registry.
    pub app: Option<String>,
}

pub(super) fn agent() -> ureq::Agent {
    ureq::AgentBuilder::new()
        .redirects(0)
        .timeout(Duration::from_secs(20))
        .build()
}

fn get_json(url: &str) -> Result<Value, String> {
    cmux_mcp_connect::target::check_url(url).map_err(|e| e.to_string())?;
    let resp = agent()
        .get(url)
        .set("Accept", "application/json")
        .call()
        .map_err(|e| format!("{url}: {e}"))?;
    resp.into_json().map_err(|e| format!("{url}: {e}"))
}

fn random() -> [u8; 32] {
    use ring::rand::SecureRandom;
    let mut b = [0u8; 32];
    ring::rand::SystemRandom::new()
        .fill(&mut b)
        .expect("system random");
    b
}

/// The resource and its authorization server, from the 401's header.
pub(super) struct Discovered {
    pub resource: String,
    pub auth: AuthServer,
    pub scopes: Vec<String>,
    /// The server's `device_authorization_endpoint` (RFC 8628), if any.
    pub device_endpoint: Option<String>,
}

pub(super) fn discover(
    server_url: &str,
    www_authenticate: &str,
    registry_scopes: &[String],
) -> Result<Discovered, String> {
    let prm_url = discovery::resource_metadata_url(www_authenticate)
        .map(Ok)
        .unwrap_or_else(|| {
            discovery::protected_resource_url(server_url).map_err(|e| e.to_string())
        })?;
    let challenge = discovery::challenge_scopes(www_authenticate);
    let (resource, issuer, supported) = match get_json(&prm_url)
        .and_then(|v| ProtectedResource::parse(&v.to_string()).map_err(|e| e.to_string()))
    {
        Ok(prm) => {
            // The resource must be this server (or the origin or path above it).
            let r = prm.resource.trim_end_matches('/');
            if !server_url.trim_end_matches('/').starts_with(r)
                || prm.authorization_servers.is_empty()
            {
                return Err(format!(
                    "the server's metadata names {} as its resource, not {server_url}",
                    prm.resource
                ));
            }
            (
                prm.resource.clone(),
                prm.authorization_servers[0].clone(),
                prm.scopes_supported,
            )
        }
        // An older server (2025-03-26) with no resource metadata: its origin
        // is its authorization server.
        Err(_) => {
            let u = url::Url::parse(server_url).map_err(|e| e.to_string())?;
            (
                server_url.to_owned(),
                u.origin().ascii_serialization(),
                Vec::new(),
            )
        }
    };
    let meta = discovery::auth_server_url(&issuer)
        .map_err(|e| e.to_string())
        .and_then(|u| get_json(&u))
        .or_else(|_| {
            let base = issuer.trim_end_matches('/');
            get_json(&format!("{base}/.well-known/openid-configuration"))
        })?;
    let auth = AuthServer::parse(&meta.to_string()).map_err(|e| e.to_string())?;
    auth.check(&issuer).map_err(|e| e.to_string())?;
    let scopes = discovery::choose_scopes(registry_scopes, &challenge, &supported);
    let device_endpoint = meta["device_authorization_endpoint"]
        .as_str()
        .map(str::to_owned);
    Ok(Discovered {
        resource,
        auth,
        scopes,
        device_endpoint,
    })
}

/// What the registry knows about signing in to a server: a public client
/// registered ahead (servers with no dynamic registration, like Slack), and
/// the scopes to ask.
#[derive(Clone, Debug, Default)]
pub struct Known {
    pub client_id: Option<String>,
    pub redirect_port: Option<u16>,
    pub scopes: Vec<String>,
    pub scope_delimiter: Option<String>,
    /// The server signs in with a device code (RFC 8628) and `client_id`.
    pub device: bool,
    /// The registry entry's name (`linear`).
    pub name: Option<String>,
    /// The registry entry's title (`Linear`): the app the signed-in page names.
    pub title: Option<String>,
}

/// An extra registry file (the builtin's shape) whose entries sign in like
/// the builtin's: a person's own device-code server, or a test's fake.
pub const EXTRA_REGISTRY_ENV: &str = "CMUX_MCP_REGISTRY_EXTRA";

impl Known {
    /// The registry's entry for exactly this server URL.
    pub fn for_url(url: &str) -> Self {
        Self::in_registry(url, &cmux_mcp_connect::registry::Registry::builtin()).unwrap_or_default()
    }

    /// [`Known::for_url`], then the extra registry file `env` names
    /// ([`EXTRA_REGISTRY_ENV`]).
    pub fn for_url_with(url: &str, env: &dyn Fn(&str) -> Option<String>) -> Self {
        let builtin = cmux_mcp_connect::registry::Registry::builtin();
        Self::in_registry(url, &builtin)
            .or_else(|| {
                let text = std::fs::read_to_string(env(EXTRA_REGISTRY_ENV)?).ok()?;
                let extra = cmux_mcp_connect::registry::Registry::parse(&text).ok()?;
                Self::in_registry(url, &extra)
            })
            .unwrap_or_default()
    }

    fn in_registry(url: &str, registry: &cmux_mcp_connect::registry::Registry) -> Option<Self> {
        registry.by_url(url).map(|e| Self {
            client_id: e.client_id.clone().filter(|c| !c.is_empty()),
            redirect_port: e.redirect_port,
            scopes: e.scopes.clone(),
            scope_delimiter: e.scope_delimiter.clone(),
            device: e.auth == cmux_mcp_connect::registry::AuthKind::Device,
            name: Some(e.name.clone()),
            title: Some(e.title.clone()).filter(|t| !t.is_empty()),
        })
    }
}

/// Starts a sign-in for the server at `server_url` that answered 401 with
/// `www_authenticate`.
pub fn start(server_url: &str, www_authenticate: &str, known: &Known) -> Result<Started, String> {
    let Discovered {
        resource,
        auth,
        scopes,
        ..
    } = discover(server_url, www_authenticate, &known.scopes)?;
    let (client_id, listener, redirect_uri) = match (&known.client_id, known.redirect_port) {
        // A client registered ahead: its redirect is fixed, so is the port.
        (Some(client_id), Some(port)) => {
            let listener = TcpListener::bind(("127.0.0.1", port)).map_err(|e| {
                format!("the sign-in needs port {port} on this machine and it is taken ({e}); close what holds it and try again")
            })?;
            (
                client_id.clone(),
                listener,
                format!("http://localhost:{port}/callback"),
            )
        }
        _ => {
            let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| e.to_string())?;
            let port = listener.local_addr().map_err(|e| e.to_string())?.port();
            let redirect_uri = format!("http://127.0.0.1:{port}/callback");
            let Some(registration) = auth.registration_endpoint.clone() else {
                return Err(
                    "the server's sign-in takes no new apps (no dynamic client registration) and cmux has no app registered with it; add it with a key in headers instead"
                        .into(),
                );
            };
            let mut body = discovery::registration(&redirect_uri);
            body["client_name"] = "cmux Chief".into();
            body["application_type"] = "native".into();
            let reg: Value = agent()
                .post(&registration)
                .set("Accept", "application/json")
                .send_json(body)
                .map_err(|e| format!("client registration: {e}"))?
                .into_json()
                .map_err(|e| format!("client registration: {e}"))?;
            let client_id = reg["client_id"]
                .as_str()
                .ok_or("client registration: no client_id")?
                .to_owned();
            (client_id, listener, redirect_uri)
        }
    };
    let verifier = pkce::verifier(&random());
    let state = pkce::state(&random());
    let authorize_url = auth
        .authorize_url(&AuthorizeRequest {
            client_id: &client_id,
            redirect_uri: &redirect_uri,
            state: &state,
            code_challenge: &pkce::challenge_s256(&verifier),
            resource: &resource,
            scopes: &scopes,
        })
        .map_err(|e| e.to_string())?;
    let authorize_url = match known.scope_delimiter.as_deref() {
        Some(d) if d != " " => with_scope_delimiter(&authorize_url, d),
        _ => authorize_url,
    };
    Ok(Started {
        authorize_url,
        listener,
        pending: Pending {
            auth,
            state,
            verifier,
            redirect_uri,
            client_id,
            resource,
            app: known.title.clone(),
        },
    })
}

/// `url` with its `scope` parameter joined by `delimiter` instead of spaces.
pub fn with_scope_delimiter(url: &str, delimiter: &str) -> String {
    let Ok(mut u) = url::Url::parse(url) else {
        return url.to_owned();
    };
    let pairs: Vec<(String, String)> = u
        .query_pairs()
        .map(|(k, v)| {
            let v = if k == "scope" {
                v.split(' ').collect::<Vec<_>>().join(delimiter)
            } else {
                v.into_owned()
            };
            (k.into_owned(), v)
        })
        .collect();
    u.query_pairs_mut().clear().extend_pairs(pairs);
    u.to_string()
}

/// The headers of every page the loopback serves: never cached, never framed, never indexed, no
/// script or outside fetch (CSP), and no Referer, so the callback URL's code never leaves the tab.
const PAGE_HEADERS: &str = "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n\
Referrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n\
X-Robots-Tag: noindex\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; \
base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r\nConnection: close\r\n";

/// A whole HTTP answer with `page` as its body.
fn page_response(status: &str, page: &str) -> String {
    format!(
        "HTTP/1.1 {status}\r\n{PAGE_HEADERS}Content-Length: {}\r\n\r\n{page}",
        page.len()
    )
}

/// The loopback's final page: "Linear connected, you can close this tab" (or why it was not). It
/// is served here, on 127.0.0.1, with no hop to a website: the tab ends where the code came in,
/// so no public page ever touches this machine's loopback and the browser asks nothing.
/// `app` is the registry's title; a server off the registry reads "Connected".
pub fn connected_page(app: Option<&str>, outcome: Result<(), &str>) -> String {
    match outcome {
        Ok(()) => page_response(
            "200 OK",
            &auth_page(
                true,
                &app.map_or_else(|| "Connected".to_owned(), |a| format!("{a} connected")),
                "You can close this tab and return to cmux. Chief confirms it in your chat.",
                None,
            ),
        ),
        Err(why) => page_response(
            "400 Bad Request",
            &auth_page(
                false,
                &app.map_or_else(
                    || "Not connected".to_owned(),
                    |a| format!("{a} was not connected"),
                ),
                "You can close this tab. Return to cmux and ask Chief to try again.",
                Some(why),
            ),
        ),
    }
}

/// The cmux NEXT sign-in page's frame (web/app/handler: `cmux-sign-in.tsx`'s `Page` and
/// `Heading`, `auth-error/page.tsx`'s body, the "Last used" chip for the code) with the tokens of
/// web/app/globals.css, for a page a loopback listener serves with no web build behind it.
/// Keep in step with the copies in acpmux's `chatgpt::oauth` and coderouter's `oauth`.
fn auth_page(ok: bool, title: &str, detail: &str, code: Option<&str>) -> String {
    let detail = if detail.is_empty() {
        String::new()
    } else {
        format!("<p class=\"body\">{}</p>", escape(detail))
    };
    let code = code
        .map(|c| {
            format!(
                "<p class=\"code\">Error code <span>{}</span></p>",
                escape(c)
            )
        })
        .unwrap_or_default();
    format!(
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">\
<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">\
<meta name=\"color-scheme\" content=\"light dark\"><meta name=\"robots\" content=\"noindex\">\
<title>{title} \u{b7} cmux</title><style>{AUTH_PAGE_CSS}</style></head>\
<body><main><section class=\"card\" data-auth-state=\"{state}\">\
<div class=\"mark\" aria-hidden=\"true\">{mark}</div><h1>{title}</h1>{detail}{code}</section></main></body></html>",
        title = escape(title),
        state = if ok { "ok" } else { "error" },
        mark = if ok { AUTH_MARK_OK } else { AUTH_MARK_ERROR },
    )
}

/// The loopback sign-in page: a centered card in the system font, with web/app/globals.css's
/// light and dark tokens, the outcome as an inline check or alert mark (no logo, no fetched
/// asset: the page renders the same offline).
const AUTH_PAGE_CSS: &str = "\
:root{--background:#fafafa;--foreground:#171717;--muted:#707070;--border:#e5e5e5;--card:#ffffff;\
--ok:#10a37f;--error:#d93025}\
@media (prefers-color-scheme:dark){:root{--background:#0a0a0a;--foreground:#ededed;--muted:#a3a3a3;--border:#262626;\
--card:#171717;--ok:#19c37d;--error:#f28b82}}\
*,::before,::after{box-sizing:border-box;margin:0;padding:0;border:0 solid}\
html{line-height:1.5;-webkit-text-size-adjust:100%;\
font-family:ui-sans-serif,-apple-system,BlinkMacSystemFont,\"Segoe UI\",system-ui,Helvetica,Arial,sans-serif;\
-webkit-font-smoothing:antialiased;-moz-osx-font-smoothing:grayscale}\
body{background:var(--background);color:var(--foreground)}\
main{display:flex;min-height:100vh;align-items:center;justify-content:center;padding:48px 16px}\
.card{width:100%;max-width:400px;padding:40px 32px 36px;text-align:center;background:var(--card);\
border:1px solid var(--border);border-radius:16px;box-shadow:0 1px 2px rgba(0,0,0,.04),0 8px 24px rgba(0,0,0,.06)}\
.mark{display:flex;justify-content:center;margin-bottom:20px}\
.mark svg{width:44px;height:44px}\
[data-auth-state=ok] .mark{color:var(--ok)}\
[data-auth-state=error] .mark{color:var(--error)}\
h1{font-size:22px;font-weight:600;line-height:30px;letter-spacing:-0.01em}\
.body{margin-top:8px;font-size:15px;line-height:24px;color:var(--muted)}\
.code{margin-top:20px;font-size:12px;line-height:18px;color:var(--muted)}\
.code span{margin-left:4px;padding:1px 6px;border:1px solid var(--border);border-radius:6px;\
font-family:ui-monospace,SFMono-Regular,Menlo,monospace}";

/// The success mark: a check in a circle, in the page's own color.
const AUTH_MARK_OK: &str = "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.75\" \
stroke-linecap=\"round\" stroke-linejoin=\"round\"><circle cx=\"12\" cy=\"12\" r=\"10\"/><path d=\"m7.5 12.5 3 3 6-6.5\"/></svg>";

/// The failure mark: an exclamation in a circle.
const AUTH_MARK_ERROR: &str = "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.75\" \
stroke-linecap=\"round\" stroke-linejoin=\"round\"><circle cx=\"12\" cy=\"12\" r=\"10\"/><path d=\"M12 7.5v5.5\"/><path d=\"M12 16.5h.01\"/></svg>";

fn escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            c => out.push(c),
        }
    }
    out
}

/// Waits on the loopback listener for the redirect, then trades the code
/// for tokens. Blocks (run it on its own thread).
pub fn wait(started: Started) -> Result<OAuthTokens, String> {
    let Started {
        listener, pending, ..
    } = started;
    let deadline = Instant::now() + SIGN_IN_WINDOW;
    listener.set_nonblocking(true).map_err(|e| e.to_string())?;
    loop {
        if Instant::now() > deadline {
            return Err("nobody finished the sign-in in 20 minutes".into());
        }
        let (mut conn, _) = match listener.accept() {
            Ok(c) => c,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(250));
                continue;
            }
            Err(e) => return Err(e.to_string()),
        };
        let _ = conn.set_nonblocking(false);
        let _ = conn.set_read_timeout(Some(Duration::from_secs(10)));
        let mut line = String::new();
        let _ = BufReader::new(&conn).read_line(&mut line);
        let path = line.split_whitespace().nth(1).unwrap_or("");
        let Some(query) = path.strip_prefix("/callback?") else {
            let _ = conn.write_all(page_response("404 Not Found", "").as_bytes());
            continue;
        };
        // A stray or forged request (not this sign-in's state): say so, keep waiting.
        let state = url::form_urlencoded::parse(query.as_bytes())
            .find(|(k, _)| k == "state")
            .map(|(_, v)| v.into_owned())
            .unwrap_or_default();
        if !pkce::state_matches(&pending.state, &state) {
            let why = "this page is not from the sign-in cmux is waiting for";
            let _ = conn.write_all(connected_page(None, Err(why)).as_bytes());
            continue;
        }
        let code = pending
            .auth
            .callback_code(query, &pending.state)
            .map_err(|e| e.to_string());
        // The tab waits for the token swap, so its page tells the real outcome. A failure's
        // detail (the server's error) is shown here and never leaves the machine.
        let result = code.and_then(|code| {
            let form = discovery::token_form(
                &code,
                &pending.verifier,
                &pending.redirect_uri,
                &pending.client_id,
                &pending.resource,
            );
            let mut tokens = token(
                &pending.auth.token_endpoint,
                &form,
                &pending.client_id,
                &pending.auth.issuer,
                &pending.resource,
                None,
            )?;
            tokens.revocation_endpoint = pending.auth.revocation_endpoint.clone();
            Ok(tokens)
        });
        let outcome = result.as_ref().map(|_| ()).map_err(String::as_str);
        let _ = conn.write_all(connected_page(pending.app.as_deref(), outcome).as_bytes());
        return result;
    }
}

fn token(
    endpoint: &str,
    form: &[(&str, String)],
    client_id: &str,
    issuer: &str,
    resource: &str,
    old_refresh: Option<&str>,
) -> Result<OAuthTokens, String> {
    let pairs: Vec<(&str, &str)> = form.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let v: Value = agent()
        .post(endpoint)
        .set("Accept", "application/json")
        .send_form(&pairs)
        .map_err(|e| match e {
            ureq::Error::Status(code, r) => format!(
                "the token request failed (HTTP {code}): {}",
                r.into_string()
                    .unwrap_or_default()
                    .chars()
                    .take(200)
                    .collect::<String>()
            ),
            e => format!("the token request failed: {e}"),
        })?
        .into_json()
        .map_err(|e| e.to_string())?;
    tokens_from(&v, endpoint, client_id, issuer, resource, old_refresh)
}

/// The tokens in a token endpoint's answer.
pub(super) fn tokens_from(
    v: &Value,
    endpoint: &str,
    client_id: &str,
    issuer: &str,
    resource: &str,
    old_refresh: Option<&str>,
) -> Result<OAuthTokens, String> {
    // Slack answers HTTP 200 with `{"ok": false, "error": ...}`.
    if v["ok"] == Value::Bool(false) {
        return Err(format!(
            "the token request was refused: {}",
            v["error"].as_str().unwrap_or("no reason given")
        ));
    }
    let access = v["access_token"]
        .as_str()
        .or_else(|| v["authed_user"]["access_token"].as_str())
        .ok_or("the token answer has no access_token")?;
    Ok(OAuthTokens {
        access_token: access.to_owned(),
        refresh_token: v["refresh_token"]
            .as_str()
            .map(str::to_owned)
            .or_else(|| old_refresh.map(str::to_owned)),
        expires_ms: v["expires_in"]
            .as_u64()
            .map(|s| super::now_ms() + s * 1000)
            .unwrap_or(0),
        client_id: client_id.to_owned(),
        token_endpoint: endpoint.to_owned(),
        issuer: issuer.to_owned(),
        resource: resource.to_owned(),
        revocation_endpoint: None,
    })
}

/// A fresh access token from the refresh token.
pub fn refresh(old: &OAuthTokens) -> Result<OAuthTokens, String> {
    let r = old.refresh_token.as_deref().ok_or("no refresh token")?;
    let form = vec![
        ("grant_type", "refresh_token".to_owned()),
        ("refresh_token", r.to_owned()),
        ("client_id", old.client_id.clone()),
        ("resource", old.resource.clone()),
    ];
    let mut tokens = token(
        &old.token_endpoint,
        &form,
        &old.client_id,
        &old.issuer,
        &old.resource,
        Some(r),
    )?;
    tokens.revocation_endpoint = old.revocation_endpoint.clone();
    Ok(tokens)
}

/// The issuer's revocation endpoint, from its checked metadata.
fn revocation_endpoint_of(issuer: &str) -> Result<String, String> {
    if issuer.is_empty() {
        return Err("the tokens name no issuer".into());
    }
    let url = discovery::auth_server_url(issuer).map_err(|e| e.to_string())?;
    let auth = AuthServer::parse(&get_json(&url)?.to_string()).map_err(|e| e.to_string())?;
    auth.check(issuer).map_err(|e| e.to_string())?;
    auth.revocation_endpoint
        .ok_or_else(|| "the server has no revocation endpoint".into())
}

/// Revokes a removed server's tokens at its authorization server (RFC 7009): the refresh token
/// first (it revokes the access token with it at most servers), then the access token. Best
/// effort: a server with no revocation endpoint keeps them until they expire. Blocks.
pub fn revoke(tokens: &OAuthTokens) -> Result<(), String> {
    // Tokens saved before the endpoint was kept, and device-code ones, look it up from the issuer.
    let endpoint = match &tokens.revocation_endpoint {
        Some(e) => e.clone(),
        None => revocation_endpoint_of(&tokens.issuer)?,
    };
    let endpoint = endpoint.as_str();
    cmux_mcp_connect::target::check_url(endpoint).map_err(|e| e.to_string())?;
    let mut sent = Vec::new();
    for (token, hint) in [
        (tokens.refresh_token.as_deref(), "refresh_token"),
        (Some(tokens.access_token.as_str()), "access_token"),
    ] {
        let Some(token) = token.filter(|t| !t.is_empty()) else {
            continue;
        };
        let form = [
            ("token", token),
            ("token_type_hint", hint),
            ("client_id", tokens.client_id.as_str()),
        ];
        // RFC 7009: 200 for a token it revoked or never knew; anything else failed.
        sent.push(match agent().post(endpoint).send_form(&form) {
            Ok(_) => Ok(()),
            Err(ureq::Error::Status(code, _)) => Err(format!("{hint}: HTTP {code}")),
            Err(e) => Err(format!("{hint}: {e}")),
        });
    }
    sent.into_iter().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slack_scopes_are_joined_with_commas() {
        let url = "https://slack.com/oauth/v2_user/authorize?client_id=c&scope=chat%3Awrite+users%3Aread&state=s";
        let out = with_scope_delimiter(url, ",");
        let u = url::Url::parse(&out).unwrap();
        let scope: Vec<String> = u
            .query_pairs()
            .filter(|(k, _)| k == "scope")
            .map(|(_, v)| v.into_owned())
            .collect();
        assert_eq!(scope, vec!["chat:write,users:read".to_owned()]);
        assert!(
            out.contains("client_id=c") && out.contains("state=s"),
            "{out}"
        );
    }

    #[test]
    fn a_registry_server_names_its_app_on_the_signed_in_page() {
        assert_eq!(
            Known::for_url("https://mcp.linear.app/mcp")
                .title
                .as_deref(),
            Some("Linear")
        );
        assert_eq!(
            Known::for_url("https://mcp.sentry.dev/mcp")
                .title
                .as_deref(),
            Some("Sentry")
        );
        assert!(
            Known::for_url("https://mcp.example.invalid/mcp")
                .title
                .is_none()
        );
    }

    #[test]
    fn the_loopback_page_fetches_no_fonts() {
        let page = auth_page(false, "Sign-in failed", "x", Some("code"));
        assert!(
            !page.contains("@import") && !page.contains("fonts.googleapis"),
            "{page}"
        );
    }

    #[test]
    fn github_signs_in_with_a_device_code() {
        let k = Known::for_url("https://api.githubcopilot.com/mcp/");
        assert!(k.device && k.client_id.is_some(), "{k:?}");
        assert!(!Known::for_url("https://mcp.linear.app/mcp").device);
    }

    #[test]
    fn slack_is_a_known_client_with_a_fixed_redirect() {
        let k = Known::for_url("https://mcp.slack.com/mcp");
        assert!(
            k.client_id.is_some(),
            "Slack takes no dynamic registration: cmux's app id must be in the registry"
        );
        assert!(k.redirect_port.is_some());
        assert_eq!(k.scope_delimiter.as_deref(), Some(","));
        // Linear registers a client per sign-in (DCR), any port.
        let l = Known::for_url("https://mcp.linear.app/mcp");
        assert!(l.client_id.is_none() && l.redirect_port.is_none());
    }
}
