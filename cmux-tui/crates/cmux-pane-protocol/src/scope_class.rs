//! Scope classes (decision 27), derived from the app platform's table
//! `cmux-tui/crates/cmux-app-host/schema/v2/scope-classes.json`. The table is
//! compiled in, so `emit-ir --check` fails when it changes and the IR was not
//! regenerated. Rules apply in order; the first match wins.

use std::sync::LazyLock;

use regex::RegexSet;
use serde_json::Value;

/// The table, read at build time. This crate never edits it.
pub const TABLE: &str = include_str!("../../cmux-app-host/schema/v2/scope-classes.json");

struct RuleOutcome {
    class: String,
    server_only: bool,
}

struct CompiledRules {
    set: RegexSet,
    outcomes: Vec<RuleOutcome>,
}

static RULES: LazyLock<Result<CompiledRules, String>> = LazyLock::new(|| {
    let table: Value =
        serde_json::from_str(TABLE).map_err(|e| format!("scope-classes.json: {e}"))?;
    let rules =
        table.get("rules").and_then(Value::as_array).ok_or("scope-classes.json has no rules")?;
    let mut patterns = Vec::with_capacity(rules.len());
    let mut outcomes = Vec::with_capacity(rules.len());
    for rule in rules {
        let pattern = rule.get("pattern").and_then(Value::as_str).ok_or("a rule has no pattern")?;
        let class = rule.get("class").and_then(Value::as_str).ok_or("a rule has no class")?;
        patterns.push(pattern);
        outcomes.push(RuleOutcome {
            class: class.to_owned(),
            server_only: rule.get("serverOnly").and_then(Value::as_bool).unwrap_or(false),
        });
    }
    let set = RegexSet::new(&patterns).map_err(|e| format!("scope-classes.json regex set: {e}"))?;
    Ok(CompiledRules { set, outcomes })
});

/// Borrowed variant of [`classify`] avoiding a per-lookup `String` clone.
pub(crate) fn classify_ref(scope: &str) -> Result<(&'static str, bool), String> {
    let compiled = RULES.as_ref().map_err(Clone::clone)?;
    let first = compiled.set.matches(scope).into_iter().next();
    first
        .and_then(|idx| compiled.outcomes.get(idx))
        .map(|outcome| (outcome.class.as_str(), outcome.server_only))
        .ok_or_else(|| format!("scope {scope:?} matches no rule in scope-classes.json"))
}

/// The class of `scope` and whether its rule is server-only, or an error
/// when no rule matches (or the table is broken).
pub fn classify(scope: &str) -> Result<(String, bool), String> {
    classify_ref(scope).map(|(class, server_only)| (class.to_owned(), server_only))
}
