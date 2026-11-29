//! Each host's broken harness sign-ins, which the automatic pick skips for the harness family it
//! places (`placement::signin_refusal`). A Claude host with no sign-in for a start from another
//! machine already says so (`signIn.claude.remote: false`, `placement::claude_signin_refusal`);
//! a lane of any other family still went to a host where its agent could not sign in (Codex with
//! a refresh token the server had invalidated), and its first turn failed with a 401. A host's
//! health (`server/peer_status.rs`) carries, beside `remote`, `signIn`:
//! `{FAMILY: {"state": "signedOut"|"expired", "ageMs": N, "detail": TEXT}}`, one entry for each
//! harness family whose newest evidence there says its sign-in is broken:
//!
//! - a turn that failed on the agent's own login (`hub/session_auth.rs` `turn_evidence`);
//! - the harness check that read it signed out or expired (`harness_health`).
//!
//! A later completed turn, or credentials changed since the failed turn (a login), clears it.
//! A check that reads it signed in does not: `codex login status` passes with a refresh token
//! the server refuses. Evidence older than [`FRESH_MS`] is dropped, so a host is tried again.
//! `ageMs` is the evidence's age on that host's clock when the reading was taken: no two
//! hosts' clocks are compared.

use serde_json::{Map, Value, json};

/// How long a broken sign-in keeps a host out of placement.
pub const FRESH_MS: u64 = 6 * 60 * 60 * 1000;

/// What one piece of evidence says of a harness's sign-in on this host.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Seen {
    /// A turn completed.
    Ready,
    /// The sign-in is gone.
    SignedOut,
    /// The sign-in expired (a refused refresh token).
    Expired,
    /// The credentials changed since the last failure: nothing is known until the next turn.
    Changed,
}

/// One piece of evidence: the harness family, when it was seen (ms since the epoch), what it says
/// and why.
#[derive(Debug, Clone)]
pub struct Evidence {
    pub harness: String,
    pub at: u64,
    pub seen: Seen,
    pub detail: String,
}

/// The longest `detail` a host's health carries.
const DETAIL_CHARS: usize = 160;

/// `signIn` for a host's health from its evidence at `now`: the harnesses whose newest fresh
/// evidence says signed out or expired. Empty when none.
pub fn census(evidence: impl IntoIterator<Item = Evidence>, now: u64) -> Value {
    let mut newest: std::collections::BTreeMap<String, Evidence> = Default::default();
    for e in evidence {
        if now.saturating_sub(e.at) > FRESH_MS {
            continue;
        }
        if newest.get(&e.harness).is_some_and(|b| b.at >= e.at) {
            continue;
        }
        newest.insert(e.harness.clone(), e);
    }
    let mut out = Map::new();
    for (harness, e) in newest {
        let state = match e.seen {
            Seen::SignedOut => "signedOut",
            Seen::Expired => "expired",
            Seen::Ready | Seen::Changed => continue,
        };
        let detail: String = e.detail.chars().take(DETAIL_CHARS).collect();
        out.insert(
            harness,
            json!({"state": state, "ageMs": now.saturating_sub(e.at), "detail": detail}),
        );
    }
    Value::Object(out)
}

/// Why a host whose health is `health`, read `since_ms` ago, cannot take a new `harness` lane:
/// its `signIn` says that harness is signed out or expired there, and that evidence is fresh.
pub fn broken(health: &Value, harness: &str, since_ms: u64) -> Option<String> {
    let entry = health.get("signIn")?.get(harness)?;
    let age = entry.get("ageMs").and_then(Value::as_u64)?.saturating_add(since_ms);
    if age > FRESH_MS {
        return None;
    }
    let state = match entry.get("state").and_then(Value::as_str)? {
        "signedOut" => "is signed out",
        "expired" => "has an expired sign-in",
        _ => return None,
    };
    let mins = age / 60_000;
    let detail = entry.get("detail").and_then(Value::as_str).unwrap_or_default();
    let detail = if detail.is_empty() { String::new() } else { format!(": {detail}") };
    Some(format!("{harness} {state} here (seen {mins} min ago{detail})"))
}

#[cfg(test)]
#[path = "placement_sign_in_tests.rs"]
mod tests;
