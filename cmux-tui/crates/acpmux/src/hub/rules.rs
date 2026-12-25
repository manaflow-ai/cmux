//! Per-session permission rules, layered above the named policy. A rule
//! set is JSON: `{"autoApprove": [...], "autoDeny": [...], "ask": [...],
//! "default": "approve"|"deny"|"ask"}`. Each entry matches, case-insensitive,
//! against the tool kind, the full title, the title head (before `:` or
//! whitespace), or the raw tool name; a multi-word entry also matches a
//! title that starts with it; `"*"` matches everything. Precedence:
//! deny, approve, ask, default, then the session policy decides.

use serde_json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuleDecision {
    Approve,
    Deny,
    /// Force a client prompt even when the policy would auto-answer.
    Ask,
}

/// Validate a rule set; returns a message when the shape is wrong.
pub fn validate(rules: &Value) -> Result<(), String> {
    let Some(obj) = rules.as_object() else { return Err("rules must be a JSON object".into()) };
    for key in ["autoApprove", "autoDeny", "ask"] {
        if let Some(v) = obj.get(key) {
            let ok = v.as_array().map(|a| a.iter().all(Value::is_string)).unwrap_or(false);
            if !ok {
                return Err(format!("{key} must be an array of strings"));
            }
        }
    }
    if let Some(d) = obj.get("default")
        && !matches!(d.as_str(), Some("approve" | "deny" | "ask"))
    {
        return Err("default must be approve, deny or ask".into());
    }
    for k in obj.keys() {
        if !matches!(k.as_str(), "autoApprove" | "autoDeny" | "ask" | "default") {
            return Err(format!("unknown key {k}"));
        }
    }
    Ok(())
}

/// Borrowed raw tokens from `request.toolCall` without cloning the toolCall JSON object.
fn raw_tokens(request: &Value) -> Vec<&str> {
    let Some(tc) = request.get("toolCall") else { return Vec::new() };
    let mut out = Vec::with_capacity(6);
    if let Some(k) = tc.get("kind").and_then(Value::as_str) {
        out.push(k);
    }
    if let Some(t) = tc.get("title").and_then(Value::as_str) {
        // A subagent's command is matched as it was written, not on the hook's mark line.
        let t = crate::bg_hook::without_subagent_mark(t);
        out.push(t);
        let head = t.split(|c: char| c == ':' || c.is_whitespace()).next().unwrap_or("").trim();
        if !head.is_empty() {
            out.push(head);
        }
    }
    if let Some(raw) = tc.get("rawInput") {
        for key in ["name", "tool", "toolName"] {
            if let Some(n) = raw.get(key).and_then(Value::as_str) {
                out.push(n);
            }
        }
    }
    out
}

/// The tokens a request can be matched on.
pub fn tokens(request: &Value) -> Vec<String> {
    raw_tokens(request).into_iter().map(str::to_lowercase).collect()
}

fn token_matches(tok: &str, pat: &str) -> bool {
    if tok.is_ascii() && pat.is_ascii() {
        if tok.eq_ignore_ascii_case(pat) {
            return true;
        }
        return pat.contains(' ')
            && tok
                .as_bytes()
                .get(..pat.len())
                .is_some_and(|head| head.eq_ignore_ascii_case(pat.as_bytes()));
    }
    let t = tok.to_lowercase();
    let p = pat.to_lowercase();
    t == p || (p.contains(' ') && t.starts_with(&p))
}

fn matches(list: Option<&Value>, toks: &[&str]) -> bool {
    let Some(arr) = list.and_then(Value::as_array) else { return false };
    arr.iter().filter_map(Value::as_str).any(|p| {
        // A multi-word pattern also matches a title that starts with it,
        // so "rm -rf" catches "rm -rf /tmp/x".
        p == "*" || toks.iter().any(|t| token_matches(t, p))
    })
}

/// Decide for one request, or None when no rule applies.
pub fn decide(rules: &Value, request: &Value) -> Option<RuleDecision> {
    let toks = raw_tokens(request);
    if matches(rules.get("autoDeny"), &toks) {
        return Some(RuleDecision::Deny);
    }
    if matches(rules.get("autoApprove"), &toks) {
        return Some(RuleDecision::Approve);
    }
    if matches(rules.get("ask"), &toks) {
        return Some(RuleDecision::Ask);
    }
    match rules.get("default").and_then(Value::as_str) {
        Some("approve") => Some(RuleDecision::Approve),
        Some("deny") => Some(RuleDecision::Deny),
        Some("ask") => Some(RuleDecision::Ask),
        _ => None,
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "rules_tests.rs"]
mod tests;
