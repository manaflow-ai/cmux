//! Read-only GitHub discovery for a Cloud machine. The agent owns the bearer,
//! environment and team; its unprivileged caller supplies only search/cursor.
//!
//! The listing is cmux-api's `GET /v1/integrations/github/repos` as this
//! machine's `vm` install, the route that answers a machine in every
//! environment under the same gate as its token mint (the platform's
//! `/v1/connectors/github/repos` is off on staging and never listed for a
//! machine outside development). A machine cannot issue `integration.connect`,
//! so a missing or expired link answers `connect: {}` and the linked Mac
//! supplies the install link.

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::github::{rate_limited, refusal, retry_after_of, transient_refusal, valid_repo};
use super::sender::Answer;

pub const REQUEST_KEY: &str = "github_repos";
const REPOS_PATH: &str = "/v1/integrations/github/repos";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReposAsk {
    pub query: Option<String>,
    pub cursor: Option<String>,
}

impl ReposAsk {
    pub fn from_json(value: &Value) -> Result<Self, String> {
        let object = value.as_object().ok_or("Pass an object with query and cursor.")?;
        if object.keys().any(|key| key != "query" && key != "cursor") {
            return Err("Pass only query and cursor; the machine selects its own team.".to_owned());
        }
        let field = |key: &str, max: usize| -> Result<Option<String>, String> {
            match object.get(key) {
                None | Some(Value::Null) => Ok(None),
                Some(Value::String(s)) if s.len() <= max && !s.chars().any(char::is_control) => {
                    Ok(Some(s.clone()))
                }
                _ => Err(format!("Pass a {key} string of at most {max} bytes.")),
            }
        };
        Ok(Self { query: field("query", 256)?, cursor: field("cursor", 4096)? })
    }

    pub fn to_line(&self) -> String {
        json!({REQUEST_KEY: {"query": self.query, "cursor": self.cursor}}).to_string()
    }

    fn path(&self, team: &str) -> String {
        let extra = self.query.as_ref().map_or(0, |v| 7 + v.len())
            + self.cursor.as_ref().map_or(0, |v| 8 + v.len());
        let mut path = String::with_capacity(REPOS_PATH.len() + 6 + team.len() + extra);
        path.push_str(REPOS_PATH);
        path.push_str("?team=");
        push_percent_encoded(&mut path, team);
        for (key, value) in [("query", &self.query), ("cursor", &self.cursor)] {
            if let Some(value) = value {
                path.push('&');
                path.push_str(key);
                path.push('=');
                push_percent_encoded(&mut path, value);
            }
        }
        path
    }
}

#[inline]
fn hex_digit_upper(nibble: u8) -> u8 {
    if nibble < 10 { b'0' + nibble } else { b'A' + (nibble - 10) }
}

fn push_percent_encoded(out: &mut String, text: &str) {
    out.reserve(text.len());
    let mut run_start = 0usize;
    let bytes = text.as_bytes();
    for (idx, &byte) in bytes.iter().enumerate() {
        if !(byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~')) {
            if let Some(plain) = text.get(run_start..idx) {
                out.push_str(plain);
            }
            let enc = [b'%', hex_digit_upper(byte >> 4), hex_digit_upper(byte & 0x0f)];
            if let Ok(s) = std::str::from_utf8(&enc) {
                out.push_str(s);
            }
            run_start = idx + 1;
        }
    }
    if let Some(tail) = text.get(run_start..) {
        out.push_str(tail);
    }
}

/// The machine is not linked to GitHub (or the link needs renewing): a
/// recoverable state with no list, never a failure.
fn connect() -> Value {
    json!({"ok": true, "repos": [], "connect": {}})
}

fn failure(answer: &Answer) -> Value {
    match answer {
        // The machine already waited out a short outage (`client::patiently`).
        Answer::Transport => transient_refusal(
            "integration.unreachable",
            "This Cloud machine could not reach cmux Cloud to list repositories.",
        ),
        Answer::Http { status: 429, body } => rate_limited("GitHub", retry_after_of(body)),
        Answer::Http { status, body } => {
            let error = body.get("error");
            let api_code = error.and_then(|e| e.get("code")).and_then(Value::as_str);
            let api_message =
                error.and_then(|e| e.get("message")).and_then(Value::as_str).unwrap_or("");
            let code = match (status, api_code) {
                (400, _) if api_message.contains("cursor") => "cursor_stale",
                (403, Some("policy.denied")) => "repo.no_access",
                (400, _) => "request.invalid",
                (401, _) => "auth.required",
                (403, _) => "auth.forbidden",
                _ => "integration.unavailable",
            };
            let message = match code {
                "cursor_stale" => {
                    "The repository selection changed. List repositories again from the first page."
                }
                "repo.no_access" => "Ask your team administrator to allow GitHub access.",
                "request.invalid" => {
                    "Check the repository search and list again from the first page."
                }
                "auth.required" => {
                    "This machine's cmux Cloud sign-in needs renewing: reconnect to the machine."
                }
                // Not a sign-in to renew: the machine is not live, or it, its team or the person may not use GitHub.
                "auth.forbidden" => {
                    "cmux Cloud refused GitHub for this machine. Check that it is running and you are still in its team."
                }
                _ => "GitHub did not answer the repository list.",
            };
            if code == "integration.unavailable" {
                transient_refusal(code, message)
            } else {
                refusal(code, message)
            }
        }
    }
}

/// One page, preserving the opaque next cursor. A connected account with
/// zero repos remains connected; it is never confused with a missing link.
/// The caller follows `next_cursor` until absent before resolving a name.
/// Rows keep the socket's `fullName` / `private` shape.
pub fn answer(ask: &ReposAsk, team: &str, mut get: impl FnMut(&str) -> Answer) -> Value {
    let listed = get(&ask.path(team));
    match &listed {
        Answer::Http { status: 200, body } => {
            let Some(rows) = body.get("repos").and_then(Value::as_array) else {
                return refusal(
                    "integration.bad_answer",
                    "GitHub returned an invalid repository list.",
                );
            };
            let mut repos = Vec::with_capacity(rows.len());
            for row in rows {
                let name =
                    row.get("full_name").and_then(Value::as_str).filter(|name| valid_repo(name));
                let private = row.get("private").and_then(Value::as_bool);
                let (Some(name), Some(private)) = (name, private) else {
                    return refusal(
                        "integration.bad_answer",
                        "GitHub returned an invalid repository.",
                    );
                };
                repos.push(json!({"fullName": name, "private": private}));
            }
            let mut reply = json!({"ok": true, "repos": repos});
            match body.get("cursor") {
                None | Some(Value::Null) => {}
                Some(Value::String(cursor)) if !cursor.is_empty() => {
                    reply.set("next_cursor", json!(cursor));
                }
                _ => {
                    return refusal(
                        "integration.bad_answer",
                        "GitHub returned an invalid cursor. List repositories again from the first page.",
                    );
                }
            }
            reply
        }
        Answer::Http { status: 404 | 409, body }
            if matches!(
                body.get("error").and_then(|e| e.get("code")).and_then(Value::as_str),
                Some("integration.not_found" | "needs_reauth")
            ) =>
        {
            connect()
        }
        _ => failure(&listed),
    }
}
