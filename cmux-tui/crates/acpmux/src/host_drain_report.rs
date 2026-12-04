//! Part of `host_drain.rs`: what a drain's run does with a plan each pass, the receipt of each
//! move, and the report a drain ends with. Pure, like the plan.

use super::{Plan, SCHEMA, SessionPlan, VERSION, Verdict, span};
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// One pass's reading of a plan.
#[derive(Debug, Default)]
pub struct Pass<'a> {
    /// Chats that move this pass: those that hold nothing, and those that wait only for their
    /// turn (the move waits for it itself, `session move --after-turn`).
    pub movers: Vec<&'a SessionPlan>,
    /// Chats that wait for a thing a move cannot wait for: the next pass plans them again.
    pub waiting: Vec<&'a SessionPlan>,
    /// Chats that stay: held, or their move failed too often (`gave_up`).
    pub stays: Vec<&'a SessionPlan>,
}

/// Splits `plan` for one pass. `gave_up`: whether a chat's move failed too often this run.
pub fn pass<'a>(plan: &'a Plan, gave_up: impl Fn(&str) -> bool) -> Pass<'a> {
    let mut p = Pass::default();
    for s in &plan.sessions {
        match s.verdict {
            _ if gave_up(&s.session_id) => p.stays.push(s),
            Verdict::Held => p.stays.push(s),
            Verdict::Move => p.movers.push(s),
            Verdict::Wait if s.turn_only() => p.movers.push(s),
            Verdict::Wait => p.waiting.push(s),
        }
    }
    p
}

/// What one move did.
#[derive(Clone, Debug)]
pub struct Done {
    pub host: String,
    pub at_ms: u64,
    pub plan: SessionPlan,
    /// Where it is now: the destination's host and its session id there.
    pub there: Option<(String, String)>,
    pub error: Option<String>,
    /// The move's wall time: the longest the chat could not take a prompt.
    pub unavailable_ms: u64,
    /// Its waits' handoff (`_acpmux/bg/rearm`), when it had any.
    pub rearm: Option<Value>,
    /// Its folder's unsynced state before the move (`_acpmux/transfer_interrupts` `files`).
    pub files: Option<Value>,
    /// What the move carried of its uncommitted changes (`session move --json` `carried`).
    pub carried_changes: Option<Value>,
}

/// A move's receipt: one JSON line in the drain log.
pub fn receipt(d: &Done) -> Value {
    json!({
        "schema": SCHEMA, "version": VERSION, "kind": "move", "atMs": d.at_ms, "host": d.host,
        "sessionId": d.plan.session_id, "name": d.plan.name, "target": d.plan.target,
        "ok": d.error.is_none(),
        "there": d.there.as_ref().map(|(h, s)| json!({"host": h, "sessionId": s})),
        "error": d.error, "unavailableMs": d.unavailable_ms,
        "carried": d.plan.carried, "restarted": d.plan.restarted, "lost": d.plan.lost,
        "rearm": d.rearm, "files": d.files, "carriedChanges": d.carried_changes,
    })
}

/// What a drain's report reads.
#[derive(Debug)]
pub struct Outcome<'a> {
    pub host: &'a str,
    pub since_ms: u64,
    pub at_ms: u64,
    /// Every move receipt of this drain, oldest first (a resumed drain's earlier runs too).
    pub receipts: &'a [Value],
    /// The machine's plan after the last pass; `None` when it could not be read.
    pub left: Option<&'a Plan>,
    /// Chats whose move failed this run, with the last error.
    pub failures: &'a BTreeMap<String, String>,
    /// The machine's roles in the registry: work beside its chats that no move takes.
    pub roles: Vec<String>,
    /// The hold ended (`machine undrain`) while the drain ran.
    pub released: bool,
}

fn num(v: &Value, pointer: &str) -> u64 {
    v.pointer(pointer).and_then(Value::as_u64).unwrap_or(0)
}

/// The drain's report: the chats moved and how long each was unavailable, what was carried,
/// started again or lost by name, every chat that stays with what holds it, and what is still
/// only on the machine.
pub fn report(o: &Outcome<'_>) -> Value {
    // A chat's last receipt wins: one that failed and then moved has moved.
    let mut last: BTreeMap<&str, &Value> = BTreeMap::new();
    for r in o.receipts {
        if let Some(id) = r.get("sessionId").and_then(Value::as_str) {
            last.insert(id, r);
        }
    }
    let moved: Vec<&Value> = last.values().copied().filter(|r| r["ok"] == true).collect();
    let mut times: Vec<u64> = moved.iter().map(|r| num(r, "/unavailableMs")).collect();
    times.sort_unstable();
    let list = |key: &str| -> Vec<Value> {
        moved
            .iter()
            .flat_map(|r| {
                let name = r["name"].as_str().unwrap_or_default().to_owned();
                r[key].as_array().cloned().unwrap_or_default().into_iter().map(move |item| {
                    json!(format!("{name}: {}", item.as_str().unwrap_or_default()))
                })
            })
            .collect()
    };
    let stays: Vec<Value> = o
        .left
        .map(|p| {
            p.sessions
                .iter()
                .map(|s| {
                    let mut why: Vec<String> = s.held.clone();
                    why.extend(s.waited.iter().map(|w| format!("still waiting for {w}")));
                    if let Some(e) = o.failures.get(&s.session_id) {
                        why.push(format!("its move failed, and it is here as it was: {e}"));
                    }
                    if why.is_empty() {
                        why.push("it arrived, or became free, after the last pass".into());
                    }
                    json!({"sessionId": s.session_id, "name": s.name, "status": s.status,
                           "why": why})
                })
                .collect()
        })
        .unwrap_or_default();
    let changed: Vec<&&Value> = moved.iter().filter(|r| num(r, "/files/changed") > 0).collect();
    let unpushed: Vec<&&Value> =
        moved.iter().filter(|r| num(r, "/files/unpushedCommits") > 0).collect();
    let mut only_here: Vec<String> = Vec::new();
    if let Some(n) = o.left.map(|p| p.closed).filter(|n| *n > 0) {
        only_here.push(format!(
            "{n} closed chat{}: history on this machine only (a move takes open chats)",
            if n == 1 { "" } else { "s" }
        ));
    }
    if !o.roles.is_empty() {
        only_here.push(format!(
            "the machine's roles ({}): give them to another machine before it goes",
            o.roles.join(", ")
        ));
    }
    only_here.push(
        "files outside the chats' folders were not looked at: a move takes a chat's folder only"
            .into(),
    );
    let waits: u64 = moved
        .iter()
        .map(|r| r.pointer("/rearm/armed/rearmed").and_then(Value::as_array).map_or(0, Vec::len))
        .sum::<usize>() as u64;
    json!({
        "schema": SCHEMA, "version": VERSION, "kind": "report", "atMs": o.at_ms,
        "host": o.host, "sinceMs": o.since_ms, "released": o.released,
        "empty": o.left.is_some_and(|p| p.sessions.is_empty()),
        "leftUnread": o.left.is_none(),
        "moved": moved.iter().map(|r| json!({"sessionId": r["sessionId"], "name": r["name"],
            "to": r["there"], "unavailableMs": r["unavailableMs"]})).collect::<Vec<_>>(),
        "unavailableMs": {
            "median": times.get(times.len() / 2).copied(),
            "max": times.last().copied(),
            "total": times.iter().sum::<u64>(),
        },
        "carried": list("carried"), "restarted": list("restarted"), "lost": list("lost"),
        "waitsRearmed": waits,
        "waitsLeftRunning": moved.iter().filter_map(|r| r.pointer("/rearm/error")).cloned()
            .collect::<Vec<_>>(),
        "uncommitted": {
            "chats": changed.len(),
            "files": changed.iter().map(|r| num(r, "/files/changed")).sum::<u64>(),
        },
        "unpushed": {
            "chats": unpushed.len(),
            "commits": unpushed.iter().map(|r| num(r, "/files/unpushedCommits")).sum::<u64>(),
        },
        "stays": stays,
        "onlyHere": only_here,
    })
}

/// The report as a person reads it.
pub fn report_lines(r: &Value) -> Vec<String> {
    let host = r["host"].as_str().unwrap_or_default();
    let n = |key: &str| r[key].as_array().map_or(0, Vec::len);
    let s = |n: usize| if n == 1 { "" } else { "s" };
    let mut out = Vec::new();
    let state = if r["released"] == true {
        "released before it was empty"
    } else if r["empty"] == true {
        "empty"
    } else if r["leftUnread"] == true {
        "what is left could not be read"
    } else {
        "not empty"
    };
    out.push(format!("{host}: {state}; {} chat{} moved", n("moved"), s(n("moved"))));
    if n("moved") > 0 {
        out.push(format!(
            "  each could not take a prompt for {} at the median, {} at most",
            span(num(r, "/unavailableMs/median")),
            span(num(r, "/unavailableMs/max"))
        ));
    }
    if num(r, "/waitsRearmed") > 0 {
        out.push(format!("  {} wait(s) started again where their chats landed", r["waitsRearmed"]));
    }
    for e in r["waitsLeftRunning"].as_array().into_iter().flatten().filter_map(Value::as_str) {
        out.push(format!("  waits: {e}"));
    }
    if num(r, "/uncommitted/chats") + num(r, "/unpushed/chats") > 0 {
        // Each as the report holds it, `null` when it is missing.
        let at = |pointer: &str| r.pointer(pointer).unwrap_or(&Value::Null);
        out.push(format!(
            "  {} chat(s) had uncommitted changes ({} files) and {} had commits no remote held \
             ({}): a move carries the changes and pushes the branch or bundles the repository; \
             what one left behind by name is in its receipt",
            at("/uncommitted/chats"),
            at("/uncommitted/files"),
            at("/unpushed/chats"),
            at("/unpushed/commits")
        ));
    }
    for (label, key) in [("started again", "restarted"), ("lost, as named before", "lost")] {
        for item in r[key].as_array().into_iter().flatten().filter_map(Value::as_str) {
            out.push(format!("  {label}: {item}"));
        }
    }
    if n("stays") > 0 {
        out.push(format!("  {} chat{} still here:", n("stays"), s(n("stays"))));
    }
    for stay in r["stays"].as_array().into_iter().flatten() {
        out.push(format!(
            "    {} ({}, {})",
            stay["name"].as_str().unwrap_or_default(),
            stay["sessionId"].as_str().unwrap_or_default(),
            stay["status"].as_str().unwrap_or_default()
        ));
        for why in stay["why"].as_array().into_iter().flatten().filter_map(Value::as_str) {
            out.push(format!("      {why}"));
        }
    }
    out.push("  still only on this machine:".into());
    for item in r["onlyHere"].as_array().into_iter().flatten().filter_map(Value::as_str) {
        out.push(format!("    {item}"));
    }
    out
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "host_drain_report_tests.rs"]
mod tests;
