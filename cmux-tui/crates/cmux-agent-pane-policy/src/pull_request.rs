//! The decisions of Swift `AgentPanePullRequest` (AgentPanePullRequest.swift): what a
//! `gh pr view --json` answer, or the batched GraphQL read shaped like one, says about a
//! pull request, and how its check rollup is counted. The native host still runs gh,
//! fetches avatars (`AgentReplyAvatars.allowedURL` stays there) and encodes the card.
//!
//! Every rule reads JSON the way Swift's `JSONSerialization` plus `as?` casts read it:
//! - `as? Int` is [`int`] (an integer, an integral float in i64's range, or a bool);
//! - `as? Bool` is a bool or a number that is exactly 0 or 1;
//! - `as? String` is a string only, `as? [[String: Any]]` an array of objects only;
//! - `count`/`prefix(n)` count grapheme clusters; `String ==`, `Set` and `Dictionary`
//!   keys compare by canonical equivalence (NFC), the first inserted bytes kept;
//! - `lowercased()`/`uppercased()` map each scalar alone (no final-sigma context).

use crate::page_request::prefix;
use serde_json::{Map, Value, json};
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

/// The most checks the popover lists.
pub const MAXIMUM_CHECKS: usize = 50;
/// The most labels the card shows.
pub const MAXIMUM_LABELS: usize = 12;
/// The most changed files kept.
pub const MAXIMUM_FILES: usize = 600;

/// Swift `as? Int` on a `JSONSerialization` number.
fn int(value: Option<&Value>) -> Option<i64> {
    match value? {
        Value::Bool(b) => Some(i64::from(*b)),
        Value::Number(n) => n.as_i64().or_else(|| {
            n.as_f64()
                .filter(|f| {
                    f.fract() == 0.0
                        && *f >= -9_223_372_036_854_775_808.0
                        && *f < 9_223_372_036_854_775_808.0
                })
                .and_then(|f| format!("{f:.0}").parse().ok())
        }),
        _ => None,
    }
}

/// Swift `as? Bool` on a `JSONSerialization` value.
fn boolean(value: Option<&Value>) -> Option<bool> {
    match value? {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => match n.as_f64() {
            Some(0.0) => Some(false),
            Some(1.0) => Some(true),
            _ => None,
        },
        _ => None,
    }
}

fn string(value: Option<&Value>) -> Option<&str> {
    value.and_then(Value::as_str)
}

/// Swift `as? [[String: Any]]`: nil unless every element is an object.
fn rows(value: Option<&Value>) -> Option<Vec<&Map<String, Value>>> {
    value?.as_array()?.iter().map(Value::as_object).collect()
}

/// The canonical form two Swift strings compare equal under.
fn canonical(text: &str) -> String {
    if text.is_ascii() { text.to_owned() } else { text.nfc().collect() }
}

fn canonical_cow(text: &str) -> Cow<'_, str> {
    if text.is_ascii() { Cow::Borrowed(text) } else { Cow::Owned(text.nfc().collect()) }
}

/// Swift `text == literal` for an ASCII `literal`.
fn is(text: &str, literal: &str) -> bool {
    if text.is_ascii() { text == literal } else { text.nfc().eq(literal.chars()) }
}

/// Swift `upper(text) == literal` for an uppercase ASCII `literal`.
fn is_upper(text: &str, literal: &str) -> bool {
    if text.is_ascii() { text.eq_ignore_ascii_case(literal) } else { is(&upper(text), literal) }
}

fn lower(text: &str) -> String {
    if text.is_ascii() {
        text.to_ascii_lowercase()
    } else {
        text.chars().flat_map(char::to_lowercase).collect()
    }
}

fn upper(text: &str) -> String {
    if text.is_ascii() {
        text.to_ascii_uppercase()
    } else {
        text.chars().flat_map(char::to_uppercase).collect()
    }
}

/// Swift `text.hasPrefix("https://") && !text.contains(where: \.isWhitespace)`.
pub fn is_https_link(text: &str) -> bool {
    if text.is_ascii() {
        return text.starts_with("https://") && !text.bytes().any(|b| b.is_ascii_whitespace());
    }
    let mut clusters = text.graphemes(true);
    let starts = "https://"
        .chars()
        .all(|c| clusters.next().is_some_and(|g| g.chars().eq(std::iter::once(c))));
    // `Character.isWhitespace` reads a cluster's first scalar.
    starts && !text.graphemes(true).any(|g| g.chars().next().is_some_and(char::is_whitespace))
}

/// A check's name, whichever kind of context it is (Swift `name(_:)`).
pub fn name(check: &Map<String, Value>) -> &str {
    string(check.get("name")).or_else(|| string(check.get("context"))).unwrap_or("check")
}

/// The workflow a context belongs to and its run id; None for a context of no run.
fn run_of(check: &Map<String, Value>) -> Option<(String, i64)> {
    let run = check.get("checkSuite")?.as_object()?.get("workflowRun")?.as_object()?;
    let id = int(run.get("databaseId"))?;
    let workflow = run.get("workflow").and_then(Value::as_object).and_then(|w| {
        int(w.get("databaseId"))
            .map(|n| n.to_string())
            .or_else(|| string(w.get("name")).map(str::to_owned))
    });
    Some((workflow.unwrap_or_default(), id))
}

/// A check's identity across two commits: its workflow, a NUL, and its name.
pub fn identity(check: &Map<String, Value>) -> String {
    let workflow = run_of(check).map(|(w, _)| w).unwrap_or_default();
    format!("{workflow}\u{0}{}", name(check))
}

/// A check run's raw `conclusion` or commit status `state` before uppercasing.
fn raw_conclusion(check: &Map<String, Value>) -> &str {
    string(check.get("conclusion")).or_else(|| string(check.get("state"))).unwrap_or("")
}

/// A check run's `conclusion` or a commit status's `state`, upper-cased.
pub fn conclusion_of(check: &Map<String, Value>) -> String {
    upper(raw_conclusion(check))
}

/// One check's outcome: `passed`, `failed` or `pending`.
pub fn outcome(check: &Map<String, Value>) -> &'static str {
    if let Some(status) = string(check.get("status"))
        && !is_upper(status, "COMPLETED")
    {
        return "pending";
    }
    let raw = raw_conclusion(check);
    if raw.is_ascii() {
        if raw.eq_ignore_ascii_case("SUCCESS")
            || raw.eq_ignore_ascii_case("SKIPPED")
            || raw.eq_ignore_ascii_case("NEUTRAL")
        {
            "passed"
        } else if raw.is_empty()
            || raw.eq_ignore_ascii_case("PENDING")
            || raw.eq_ignore_ascii_case("EXPECTED")
            || raw.eq_ignore_ascii_case("STALE")
        {
            "pending"
        } else {
            "failed"
        }
    } else {
        let conclusion = upper(raw);
        if ["SUCCESS", "SKIPPED", "NEUTRAL"].iter().any(|l| is(&conclusion, l)) {
            "passed"
        } else if ["PENDING", "EXPECTED", "STALE", ""].iter().any(|l| is(&conclusion, l)) {
            "pending"
        } else {
            "failed"
        }
    }
}

/// The indices of `rollup` that Swift `latestRuns(_:)` keeps: every context whose run is its
/// workflow's newest, and every context of no run.
pub fn latest_runs(rollup: &[&Map<String, Value>]) -> Vec<usize> {
    let mut newest: BTreeMap<String, i64> = BTreeMap::new();
    let mut parsed: Vec<Option<(String, i64)>> = Vec::with_capacity(rollup.len());
    for check in rollup {
        if let Some((workflow, run)) = run_of(check) {
            let key = canonical(&workflow);
            let slot = newest.entry(key.clone()).or_insert(run);
            *slot = (*slot).max(run);
            parsed.push(Some((key, run)));
        } else {
            parsed.push(None);
        }
    }
    parsed
        .into_iter()
        .enumerate()
        .filter_map(|(i, entry)| match entry {
            None => Some(i),
            Some((key, run)) => (run >= newest.get(&key).copied().unwrap_or(run)).then_some(i),
        })
        .collect()
}

/// Swift `failing(_:)`: the identity of every check a commit's newest runs report failed,
/// a cancelled one never; canonical duplicates dropped, the first kept, in rollup order.
pub fn failing(rollup: &[&Map<String, Value>]) -> Vec<String> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for i in latest_runs(rollup) {
        let Some(check) = rollup.get(i) else { continue };
        if outcome(check) == "failed" && !is_upper(raw_conclusion(check), "CANCELLED") {
            let id = identity(check);
            if seen.insert(canonical(&id)) {
                out.push(id);
            }
        }
    }
    out
}

/// The workflow, event and name a context is a run of; None unless all three were read.
fn supersession_key(check: &Map<String, Value>) -> Option<(String, i64)> {
    let (workflow, run) = run_of(check)?;
    let event = check
        .get("checkSuite")?
        .as_object()?
        .get("workflowRun")?
        .as_object()?
        .get("event")?
        .as_str()?;
    if workflow.is_empty() || event.is_empty() || !check.get("name").is_some_and(Value::is_string) {
        return None;
    }
    let check_name = name(check);
    let mut raw = String::with_capacity(
        workflow
            .len()
            .saturating_add(event.len())
            .saturating_add(check_name.len())
            .saturating_add(2),
    );
    raw.push_str(&workflow);
    raw.push('\u{0}');
    raw.push_str(event);
    raw.push('\u{0}');
    raw.push_str(check_name);
    let key = if raw.is_ascii() { raw } else { raw.nfc().collect() };
    Some((key, run))
}

/// The indices of `rollup` that Swift `counted(_:)` keeps: skipped contexts dropped, then
/// every run a newer run of the same workflow, event and name proves superseded.
pub fn counted(rollup: &[&Map<String, Value>]) -> Vec<usize> {
    let mut newest: BTreeMap<String, i64> = BTreeMap::new();
    let mut ran: Vec<(usize, Option<(String, i64)>)> = Vec::with_capacity(rollup.len());
    for (i, check) in rollup.iter().enumerate() {
        if is_upper(raw_conclusion(check), "SKIPPED") {
            continue;
        }
        let key_run = supersession_key(check);
        if let Some((key, run)) = &key_run {
            if let Some(slot) = newest.get_mut(key.as_str()) {
                *slot = (*slot).max(*run);
            } else {
                newest.insert(key.clone(), *run);
            }
        }
        ran.push((i, key_run));
    }
    ran.into_iter()
        .filter_map(|(i, key_run)| match key_run {
            None => Some(i),
            Some((key, run)) => (run >= newest.get(&key).copied().unwrap_or(run)).then_some(i),
        })
        .collect()
}

/// Swift `Set<String>.contains` over canonical forms.
fn on_base(set: &BTreeSet<String>, check: &Map<String, Value>) -> bool {
    let id = identity(check);
    set.contains(canonical_cow(&id).as_ref())
}

/// Swift `checkList(_:failingOnBase:)`: failed first, then pending, passed, at most
/// [`MAXIMUM_CHECKS`]; a link only when https; `onBase` only for a failed check.
pub fn check_list(rollup: &[&Map<String, Value>], base: &BTreeSet<String>) -> Vec<Value> {
    let rank = |state: &str| match state {
        "failed" => 0,
        "pending" => 1,
        "passed" => 2,
        _ => 3,
    };
    let mut list: Vec<(usize, &'static str, &Map<String, Value>)> =
        rollup.iter().enumerate().map(|(i, c)| (i, outcome(c), *c)).collect();
    list.sort_by_key(|(i, state, _)| (rank(state), *i));
    list.into_iter()
        .take(MAXIMUM_CHECKS)
        .map(|(_, state, check)| {
            let link = string(check.get("detailsUrl")).or_else(|| string(check.get("targetUrl")));
            let mut row = json!({
                "name": name(check),
                "state": state,
                "onBase": state == "failed" && on_base(base, check),
            });
            if let (Some(url), Some(row)) = (link.filter(|l| is_https_link(l)), row.as_object_mut())
            {
                row.insert("url".into(), json!(url));
            }
            row
        })
        .collect()
}

/// Swift `checks(_:failingOnBase:)`.
pub fn checks(rollup: &[&Map<String, Value>], base: &BTreeSet<String>) -> Value {
    let mut has_failed = false;
    let mut has_pending = false;
    let mut passed = 0usize;
    let mut on = 0usize;
    let check_base = !base.is_empty();
    for check in rollup {
        match outcome(check) {
            "failed" => {
                has_failed = true;
                if check_base && on_base(base, check) {
                    on = on.saturating_add(1);
                }
            }
            "pending" => has_pending = true,
            "passed" => passed = passed.saturating_add(1),
            _ => {}
        }
    }
    let state = if rollup.is_empty() {
        "none"
    } else if has_failed {
        "failing"
    } else if has_pending {
        "pending"
    } else {
        "passing"
    };
    json!({
        "state": state,
        "passed": passed,
        "total": rollup.len(),
        "failingOnBase": on,
    })
}

/// Swift `files(_:)`.
pub fn files(raw: Option<&Value>) -> Vec<Value> {
    rows(raw)
        .unwrap_or_default()
        .into_iter()
        .take(MAXIMUM_FILES)
        .filter_map(|row| {
            let path = string(row.get("path")).filter(|p| !p.is_empty() && p.len() <= 1024)?;
            Some(json!({
                "path": path,
                "additions": int(row.get("additions")).unwrap_or(0),
                "deletions": int(row.get("deletions")).unwrap_or(0),
            }))
        })
        .collect()
}

/// Swift `labels(_:)`.
pub fn labels(raw: Option<&Value>) -> Vec<String> {
    rows(raw)
        .unwrap_or_default()
        .into_iter()
        .filter_map(|row| string(row.get("name")).map(|n| prefix(n, 60)))
        .filter(|n| !n.is_empty())
        .take(MAXIMUM_LABELS)
        .collect()
}

/// Swift `labelColors(_:)`: six ASCII hex digits by kept name, the first label of a name winning.
pub fn label_colors(raw: Option<&Value>) -> Map<String, Value> {
    let Some(all) = rows(raw) else { return Map::new() };
    let kept: BTreeSet<String> = labels(raw).iter().map(|n| canonical(n)).collect();
    let mut taken = BTreeSet::new();
    let mut colors = Map::new();
    for row in all {
        let Some(name) = string(row.get("name")).map(|n| prefix(n, 60)) else { continue };
        let key = canonical(&name);
        if !kept.contains(&key) || taken.contains(&key) {
            continue;
        }
        let Some(color) = string(row.get("color")) else { continue };
        if color.len() != 6 || !color.bytes().all(|b| b.is_ascii_hexdigit()) {
            continue;
        }
        taken.insert(key);
        colors.insert(name, json!(color));
    }
    colors
}

/// Swift `branch(_:)`.
pub fn branch(raw: Option<&Value>) -> String {
    string(raw).map(|b| prefix(b, 200)).unwrap_or_default()
}

/// Swift `commit(_:)`: 40 or 64 lowercase hex digits, else empty.
pub fn commit(raw: Option<&Value>) -> String {
    string(raw)
        .filter(|id| {
            (id.len() == 40 || id.len() == 64)
                && id.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
        })
        .map(str::to_owned)
        .unwrap_or_default()
}

/// Swift `init?(ghView:)` on an already parsed object: None unless it has an https url and a
/// number. `avatarUrl` is the raw link; the host keeps it only when `allowedURL` does.
pub fn view(object: &Map<String, Value>) -> Option<Value> {
    let url = string(object.get("url")).filter(|u| is_https_link(u))?;
    let number = int(object.get("number"))?;
    let state = string(object.get("state")).map(lower).unwrap_or_else(|| "open".into());
    let state = if is(&state, "open") && boolean(object.get("isDraft")) == Some(true) {
        "draft".into()
    } else {
        state
    };
    let head = rows(object.get("statusCheckRollup")).unwrap_or_default();
    let kept = counted(&head);
    let rollup: Vec<&Map<String, Value>> =
        kept.iter().filter_map(|&i| head.get(i).copied()).collect();
    let base_rows = rows(object.get("baseStatusCheckRollup")).unwrap_or_default();
    let base: BTreeSet<String> = failing(&base_rows).iter().map(|id| canonical(id)).collect();
    let mergeable = string(object.get("mergeable")).map(lower).unwrap_or_default();
    let author = object.get("author").and_then(Value::as_object);
    let text = |key: &str| string(object.get(key)).unwrap_or("");
    Some(json!({
        "url": url,
        "number": number,
        "title": text("title"),
        "state": state,
        "isIssue": string(object.get("kind")).is_some_and(|k| is(k, "issue")),
        "review": string(object.get("reviewDecision")).map(lower).unwrap_or_default(),
        "mergeable": if is(&mergeable, "unknown") { String::new() } else { mergeable },
        "checks": checks(&rollup, &base),
        "checkList": check_list(&rollup, &base),
        "createdAt": text("createdAt"),
        "updatedAt": text("updatedAt"),
        "mergedAt": text("mergedAt"),
        "additions": int(object.get("additions")).unwrap_or(0),
        "deletions": int(object.get("deletions")).unwrap_or(0),
        "changedFiles": int(object.get("changedFiles")).unwrap_or(0),
        "files": files(object.get("files")),
        "labels": labels(object.get("labels")),
        "labelColors": label_colors(object.get("labels")),
        "baseRef": branch(object.get("baseRefName")),
        "headRef": branch(object.get("headRefName")),
        "baseCommit": commit(object.get("baseRefOid")),
        "headCommit": commit(object.get("headRefOid")),
        "author": author.and_then(|a| string(a.get("login"))).map(|l| prefix(l, 100)).unwrap_or_default(),
        "avatarUrl": author.and_then(|a| string(a.get("avatarUrl"))),
        "comments": int(object.get("totalCommentsCount")).map(|n| n.max(0)),
        "rollupState": string(object.get("rollupState")).map(upper).unwrap_or_default(),
        "baseRollupState": string(object.get("baseRollupState")).map(upper).unwrap_or_default(),
    }))
}

/// `pull_request_view`: the request is gh's answer itself.
pub fn call_view(request: &Value) -> Option<Value> {
    Some(json!({"pullRequest": view(request.as_object()?)}))
}

/// `pull_request`: `{kind, rollup, failingOnBase?}` for the static rollup helpers. `rollup`
/// must be an array of objects (the Swift side hands its own `[[String: Any]]`).
pub fn call(request: &Value) -> Option<Value> {
    let rollup = rows(request.get("rollup"))?;
    let base = || -> Option<BTreeSet<String>> {
        match request.get("failingOnBase") {
            None | Some(Value::Null) => Some(BTreeSet::new()),
            Some(Value::Array(ids)) => ids.iter().map(|id| id.as_str().map(canonical)).collect(),
            Some(_) => None,
        }
    };
    Some(match request.get("kind")?.as_str()? {
        "counted" => json!({"kept": counted(&rollup)}),
        "latest_runs" => json!({"kept": latest_runs(&rollup)}),
        "failing" => json!({"identities": failing(&rollup)}),
        "identity" => json!({"identities": rollup.iter().map(|c| identity(c)).collect::<Vec<_>>()}),
        "outcome" => json!({"outcomes": rollup.iter().map(|c| outcome(c)).collect::<Vec<_>>()}),
        "checks" => json!({"checks": checks(&rollup, &base()?)}),
        "check_list" => json!({"checkList": check_list(&rollup, &base()?)}),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::page_request::graphemes;

    #[test]
    fn https_needs_a_cluster_boundary_and_no_whitespace() {
        assert!(is_https_link("https://github.com/a/b/pull/1"));
        assert!(!is_https_link("https:/\u{301}/github.com"));
        assert!(!is_https_link("https://a b"));
        assert!(!is_https_link("http://a"));
        // U+0600 is Prepend: it and the space are one cluster whose first scalar is not white.
        assert!(is_https_link("https://a\u{600} b"));
        assert_eq!(graphemes("e\u{301}"), 1);
    }
}
