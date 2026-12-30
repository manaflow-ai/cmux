//! OAuth 2.1 for MCP (the MCP authorization spec, RFC 9728, RFC 8414,
//! RFC 7591, RFC 8707, RFC 9207): reading the metadata, checking it, and
//! building the requests. The daemon does the HTTP; this decides.

use std::borrow::Cow;

use serde::Deserialize;
use serde_json::{Value, json};
use url::Url;

use crate::Refusal;
use crate::pkce::state_matches;
use crate::target::check_url;

/// RFC 9728 protected resource metadata.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub struct ProtectedResource {
    pub resource: String,
    #[serde(default)]
    pub authorization_servers: Vec<String>,
    #[serde(default)]
    pub scopes_supported: Vec<String>,
}

/// RFC 8414 authorization server metadata (the fields cmux uses).
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub struct AuthServer {
    pub issuer: String,
    pub authorization_endpoint: String,
    pub token_endpoint: String,
    #[serde(default)]
    pub registration_endpoint: Option<String>,
    #[serde(default)]
    pub revocation_endpoint: Option<String>,
    #[serde(default)]
    pub code_challenge_methods_supported: Vec<String>,
    #[serde(default)]
    pub scopes_supported: Vec<String>,
    #[serde(default)]
    pub authorization_response_iss_parameter_supported: bool,
    #[serde(default)]
    pub client_id_metadata_document_supported: bool,
}

/// The `resource_metadata` URL of a `WWW-Authenticate: Bearer ...` header.
pub fn resource_metadata_url(www_authenticate: &str) -> Option<String> {
    param_str(www_authenticate, "resource_metadata").map(str::to_owned)
}

/// The `scope` a `WWW-Authenticate` header asks for, as a list.
pub fn challenge_scopes(www_authenticate: &str) -> Vec<String> {
    param_str(www_authenticate, "scope")
        .map(|s| s.split_whitespace().map(str::to_owned).collect())
        .unwrap_or_default()
}

fn param_str<'a>(header: &'a str, name: &str) -> Option<&'a str> {
    let needle = name.as_bytes();
    let bytes = header.as_bytes();
    let window = needle.len().checked_add(1)?;
    let mut from = 0usize;
    while let Some(rel) = bytes.get(from..)?.windows(window).position(|w| {
        w.last() == Some(&b'=')
            && w.get(..needle.len()).is_some_and(|head| head.eq_ignore_ascii_case(needle))
    }) {
        let start = from.saturating_add(rel);
        let before_ident = start
            .checked_sub(1)
            .and_then(|prev| bytes.get(prev))
            .is_some_and(|b| b.is_ascii_alphanumeric() || *b == b'_');
        from = start.saturating_add(window);
        if before_ident {
            continue;
        }
        let rest = header.get(from..)?;
        return Some(match rest.strip_prefix('"') {
            Some(q) => q.split('"').next()?,
            None => rest.split([',', ' ']).next()?,
        });
    }
    None
}

/// The RFC 9728 well-known URL for a server URL with no header to follow:
/// `https://h/p` -> `https://h/.well-known/oauth-protected-resource/p`.
pub fn protected_resource_url(server: &str) -> Result<String, Refusal> {
    well_known(server, "oauth-protected-resource")
}

/// The RFC 8414 metadata URL of an issuer (path inserted after the
/// well-known segment).
pub fn auth_server_url(issuer: &str) -> Result<String, Refusal> {
    well_known(issuer, "oauth-authorization-server")
}

fn well_known(base: &str, which: &str) -> Result<String, Refusal> {
    let mut url = Url::parse(base).map_err(|e| Refusal::new(e.to_string()))?;
    let trimmed_path = url.path().trim_end_matches('/');
    let mut new_path = String::with_capacity(
        "/.well-known/".len().saturating_add(which.len()).saturating_add(trimmed_path.len()),
    );
    new_path.push_str("/.well-known/");
    new_path.push_str(which);
    new_path.push_str(trimmed_path);
    url.set_path(&new_path);
    url.set_query(None);
    Ok(String::from(url))
}

fn same_url(a: &str, b: &str) -> bool {
    let Ok(ua) = Url::parse(a) else {
        return false;
    };
    let Ok(ub) = Url::parse(b) else {
        return false;
    };
    ua.as_str().trim_end_matches('/') == ub.as_str().trim_end_matches('/')
}

impl ProtectedResource {
    pub fn parse(text: &str) -> Result<Self, Refusal> {
        serde_json::from_str(text).map_err(|e| Refusal::new(format!("resource metadata: {e}")))
    }

    /// RFC 9728 section 3.3: the metadata must name the server it was
    /// fetched for, or another server's metadata is being passed off.
    pub fn check(&self, server: &str) -> Result<(), Refusal> {
        if !same_url(&self.resource, server) {
            return Err(Refusal::new(format!(
                "the server's metadata names {} as its resource, not {server}",
                self.resource
            )));
        }
        if self.authorization_servers.is_empty() {
            return Err(Refusal::new("the server names no authorization server"));
        }
        self.authorization_servers.iter().try_for_each(|a| check_url(a).map(|_| ()))
    }
}

impl AuthServer {
    pub fn parse(text: &str) -> Result<Self, Refusal> {
        serde_json::from_str(text).map_err(|e| Refusal::new(format!("server metadata: {e}")))
    }

    /// Checks the metadata fetched for `issuer`: it names that issuer, its
    /// endpoints pass the URL rules, and it does PKCE S256 (OAuth 2.1).
    pub fn check(&self, issuer: &str) -> Result<(), Refusal> {
        if !same_url(&self.issuer, issuer) {
            return Err(Refusal::new(format!(
                "the metadata's issuer {} is not {issuer}",
                self.issuer
            )));
        }
        if !self.code_challenge_methods_supported.iter().any(|m| m == "S256") {
            return Err(Refusal::new(
                "the server does not support PKCE S256; cmux does not sign in without it",
            ));
        }
        for e in [Some(&self.authorization_endpoint), Some(&self.token_endpoint)]
            .into_iter()
            .chain([self.registration_endpoint.as_ref(), self.revocation_endpoint.as_ref()])
            .flatten()
        {
            check_url(e)?;
        }
        Ok(())
    }

    /// The authorize URL the sign-in tab opens.
    pub fn authorize_url(&self, req: &AuthorizeRequest<'_>) -> Result<String, Refusal> {
        let mut url =
            Url::parse(&self.authorization_endpoint).map_err(|e| Refusal::new(e.to_string()))?;
        {
            let mut q = url.query_pairs_mut();
            q.append_pair("response_type", "code")
                .append_pair("client_id", req.client_id)
                .append_pair("redirect_uri", req.redirect_uri)
                .append_pair("state", req.state)
                .append_pair("code_challenge", req.code_challenge)
                .append_pair("code_challenge_method", "S256")
                .append_pair("resource", req.resource);
            match req.scopes {
                [] => {}
                [only] => {
                    q.append_pair("scope", only);
                }
                many => {
                    q.append_pair("scope", &many.join(" "));
                }
            }
        }
        Ok(String::from(url))
    }

    /// Checks the redirect's query and returns the code (T12): the state
    /// matches, there is no error, and `iss` is this issuer when the server
    /// says it sends one (RFC 9207 mix-up defense).
    pub fn callback_code(&self, query: &str, expected_state: &str) -> Result<String, Refusal> {
        let mut state: Option<Cow<'_, str>> = None;
        let mut error: Option<Cow<'_, str>> = None;
        let mut iss: Option<Cow<'_, str>> = None;
        let mut code: Option<Cow<'_, str>> = None;
        for (k, v) in url::form_urlencoded::parse(query.as_bytes()) {
            match k.as_ref() {
                "state" if state.is_none() => state = Some(v),
                "error" if error.is_none() => error = Some(v),
                "iss" if iss.is_none() => iss = Some(v),
                "code" if code.is_none() => code = Some(v),
                _ => {}
            }
        }
        if !state_matches(expected_state, state.as_deref().unwrap_or("")) {
            return Err(Refusal::new("the sign-in answer's state does not match; ignored"));
        }
        if let Some(e) = error {
            return Err(Refusal::new(format!("the server refused the sign-in: {e}")));
        }
        if self.authorization_response_iss_parameter_supported
            && !iss.as_deref().is_some_and(|i| same_url(i, &self.issuer))
        {
            return Err(Refusal::new("the sign-in answer came from another issuer"));
        }
        code.filter(|c| !c.is_empty())
            .map(Cow::into_owned)
            .ok_or_else(|| Refusal::new("the sign-in answer has no code"))
    }
}

/// What an authorize URL carries.
pub struct AuthorizeRequest<'a> {
    pub client_id: &'a str,
    pub redirect_uri: &'a str,
    pub state: &'a str,
    pub code_challenge: &'a str,
    /// RFC 8707: the MCP server URL, so the token is bound to it.
    pub resource: &'a str,
    pub scopes: &'a [String],
}

/// The token request form for an authorization code.
pub fn token_form(
    code: &str,
    verifier: &str,
    redirect_uri: &str,
    client_id: &str,
    resource: &str,
) -> Vec<(&'static str, String)> {
    vec![
        ("grant_type", "authorization_code".to_owned()),
        ("code", code.to_owned()),
        ("code_verifier", verifier.to_owned()),
        ("redirect_uri", redirect_uri.to_owned()),
        ("client_id", client_id.to_owned()),
        ("resource", resource.to_owned()),
    ]
}

/// The RFC 7591 registration cmux sends: a public client (no secret) with
/// one loopback redirect.
pub fn registration(redirect_uri: &str) -> Value {
    json!({
        "client_name": "cmux",
        "client_uri": "https://cmux.com",
        "redirect_uris": [redirect_uri],
        "grant_types": ["authorization_code", "refresh_token"],
        "response_types": ["code"],
        "token_endpoint_auth_method": "none"
    })
}

/// The least scopes to ask for (T13): the registry's when it names any,
/// else what the server's challenge asks, else what it supports minus
/// admin scopes.
pub fn choose_scopes(
    registry: &[String],
    challenge: &[String],
    supported: &[String],
) -> Vec<String> {
    if !registry.is_empty() {
        return registry.to_vec();
    }
    if !challenge.is_empty() {
        return challenge.to_vec();
    }
    supported
        .iter()
        .filter(|s| !s.as_bytes().windows(5).any(|w| w.eq_ignore_ascii_case(b"admin")))
        .cloned()
        .collect()
}
