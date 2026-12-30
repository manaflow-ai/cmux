//! Scope risk classes (`cmux-app-host/schema/v2/scope-classes.json`): one
//! table for the validator, the supervisor's consent sheet and the store.

use regex::{Regex, RegexSet};
use serde_json::Value;
use std::sync::OnceLock;

/// The scope class table, embedded so every consumer classifies identically.
pub const SCOPE_CLASSES: &str = include_str!("../../cmux-app-host/schema/v2/scope-classes.json");

/// How much review a scope needs before an app may hold it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScopeClass {
    /// Granted with the app; listed in Settings and revocable.
    Standard,
    /// Highlighted on the consent sheet; revocable.
    Sensitive,
    /// First-party apps, or Verified apps whose review covers the scope.
    Restricted,
    /// Never granted at install; any tier gets it only by an explicit user
    /// grant in the native confirmation sheet, with a warning.
    Elevated,
}

/// A scope's class and whether only an app server may hold it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScopeInfo {
    pub class: ScopeClass,
    pub server_only: bool,
}

pub(crate) struct ScopeRules {
    set: RegexSet,
    infos: Vec<ScopeInfo>,
}

impl ScopeRules {
    pub(crate) fn classify(&self, scope: &str) -> Option<ScopeInfo> {
        let idx = self.set.matches(scope).iter().next()?;
        self.infos.get(idx).copied()
    }
}

pub(crate) fn parse_rules(raw: &str) -> Result<ScopeRules, String> {
    let table: Value =
        serde_json::from_str(raw).map_err(|e| format!("scope classes are not JSON: {e}"))?;
    let raw_rules =
        table.get("rules").and_then(Value::as_array).ok_or("scope classes have no rules")?;
    let mut patterns = Vec::with_capacity(raw_rules.len());
    let mut infos = Vec::with_capacity(raw_rules.len());
    for r in raw_rules {
        let class = match r.get("class").and_then(Value::as_str) {
            Some("standard") => ScopeClass::Standard,
            Some("sensitive") => ScopeClass::Sensitive,
            Some("restricted") => ScopeClass::Restricted,
            Some("elevated") => ScopeClass::Elevated,
            other => return Err(format!("unknown scope class {other:?}")),
        };
        let pattern =
            r.get("pattern").and_then(Value::as_str).ok_or("a scope rule has no pattern")?;
        patterns.push(pattern);
        infos.push(ScopeInfo {
            class,
            server_only: r.get("serverOnly").and_then(Value::as_bool).unwrap_or(false),
        });
    }
    let set = RegexSet::new(&patterns).map_err(|e| {
        for pattern in &patterns {
            if let Err(err) = Regex::new(pattern) {
                return format!("scope rule {pattern:?}: {err}");
            }
        }
        format!("scope rules: {e}")
    })?;
    Ok(ScopeRules { set, infos })
}

/// The embedded rules, or `Err` when they do not load (a unit test loads them).
pub(crate) fn rules() -> Result<&'static ScopeRules, &'static str> {
    static RULES: OnceLock<Result<ScopeRules, String>> = OnceLock::new();
    RULES.get_or_init(|| parse_rules(SCOPE_CLASSES)).as_ref().map_err(String::as_str)
}

/// The class of `scope`, or `None` when no rule knows it (also when the
/// embedded rules do not load: an unknown scope is refused, fail closed).
pub fn scope_info(scope: &str) -> Option<ScopeInfo> {
    rules().ok()?.classify(scope)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn linear_scope_info(scope: &str) -> Option<ScopeInfo> {
        let table: Value = serde_json::from_str(SCOPE_CLASSES).expect("valid json");
        for r in table["rules"].as_array().expect("rules array") {
            let re = Regex::new(r["pattern"].as_str().expect("pattern")).expect("regex");
            if re.is_match(scope) {
                let class = match r["class"].as_str() {
                    Some("standard") => ScopeClass::Standard,
                    Some("sensitive") => ScopeClass::Sensitive,
                    Some("restricted") => ScopeClass::Restricted,
                    Some("elevated") => ScopeClass::Elevated,
                    other => panic!("unknown class {other:?}"),
                };
                return Some(ScopeInfo {
                    class,
                    server_only: r["serverOnly"].as_bool().unwrap_or(false),
                });
            }
        }
        None
    }

    #[test]
    fn regex_set_scope_info_matches_linear_priority_order() {
        let samples = [
            "process:spawn:ffmpeg",
            "op:fs.read",
            "terminal:backend",
            "project:read",
            "project:write",
            "palette_usage:read",
            "stash:write",
            "sidebar:write",
            "sidebar_layout:write",
            "feed:answer",
            "terminal:input",
            "fs:write",
            "clipboard:write",
            "mcp:expose",
            "usage:read",
            "effect:write",
            "terminal_typing:read",
            "custom:answer",
            "custom:input",
            "coderouter:keys",
            "page:read",
            "system_calendar:read",
            "integration:read",
            "notes:read",
            "integration:github:read",
            "storage:local",
            "storage:synced",
            "embed:run",
            "notes:write",
            "actions:run",
            "net:*.example.com",
            "integration:github",
            "unknown:bogus:scope",
            "",
        ];
        for s in samples {
            assert_eq!(scope_info(s), linear_scope_info(s), "mismatch for {s:?}");
        }
    }
}
