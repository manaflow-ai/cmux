//! Refreshing installed PR/branch/fork web layers (`cmux customize refresh`).

use cmux_customize::Customize;
use cmux_customize::library::code::{self, CodeKind, CodeLayer};
use serde_json::{Value, json};

use super::pr::{
    App, Http, Published, REPO, ask_publish, failure, install, is_sha, keep_rebuild, layer_from,
    pointer, request_publish,
};
use super::render::Answer;
use super::rebuild::{self, Rebuilds, Verdict};
use super::Failure;

pub(super) fn dev_server_wins(customize: &Customize) -> bool {
    std::fs::read(customize.roots().config_dir.join(code::WEB_DEV))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .is_some_and(|value| value.get("server").is_some_and(Value::is_string))
}

pub(crate) fn short(sha: &str) -> &str {
    sha.get(..12).unwrap_or(sha)
}

/// What GitHub says of a PR: merged, and its merge commit.
fn merged(http: &Http, repo: &str, pr: u64) -> Option<String> {
    let value =
        http.get_json(&format!("https://api.github.com/repos/{repo}/pulls/{pr}")).ok()??;
    value.get("merged").and_then(Value::as_bool).filter(|merged| *merged)?;
    value
        .get("merge_commit_sha")
        .and_then(Value::as_str)
        .filter(|sha| is_sha(sha))
        .map(str::to_owned)
}

/// A branch of manaflow-ai/cmux's tip, `None` when it is gone or GitHub does
/// not answer.
pub(super) fn branch_tip(http: &Http, name: &str) -> Option<String> {
    let url = format!("https://api.github.com/repos/{REPO}/branches/{name}");
    let value = http.get_json(&url).ok()??;
    value
        .pointer("/commit/sha")
        .and_then(Value::as_str)
        .filter(|sha| is_sha(sha))
        .map(str::to_owned)
}

/// Whether `commit` has `merge` in its history (GitHub compare).
fn contains(http: &Http, repo: &str, merge: &str, commit: &str) -> Option<bool> {
    let url = format!("https://api.github.com/repos/{repo}/compare/{merge}...{commit}");
    let value = http.get_json(&url).ok()??;
    Some(matches!(value.get("status").and_then(Value::as_str), Some("ahead" | "identical")))
}

/// What refresh says instead of installing a fork's newer layer. Someone who
/// ran `use OWNER/REPO@REF` agreed to the code they got then; the fork's owner
/// can publish anything later (its layer.json and archive are the fork's own),
/// so new fork code goes in only when the person runs `use` again. Our own
/// PRs, branches and commits come from people with write access here and
/// follow their head.
pub(super) fn fork_update_waits(published: &Published, layer: &CodeLayer) -> Option<String> {
    let Published::Fork { .. } = published else { return None };
    Some(format!(
        "the fork published {} (on {}); fork code changes only when you take it: `cmux customize use {}`",
        short(&layer.head),
        short(&layer.base),
        published.source_text()
    ))
}

/// What refresh does with an entry that has a published layer.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Step {
    /// The branch moved past the layer: ask CI for one at this tip.
    Ask(String),
    /// Turn the entry off, saying why.
    Off(String),
    /// Leave it, saying why.
    Wait(String),
    /// Install the newer layer in the entry's place.
    Take,
    /// Up to date, but built on another commit than this app's (named).
    Behind(String),
    Same,
}

/// A layer whose web part this app cannot serve (another web ABI, or a head
/// with no web change left) turns the entry off before a newer head is
/// considered: installing it would serve nothing.
pub(super) fn refresh_step(
    code: &CodeLayer,
    layer: &CodeLayer,
    published: &Published,
    tip: Option<&str>,
    app_commit: Option<&str>,
) -> Step {
    if let Some(tip) = tip.filter(|tip| *tip != layer.head) {
        return Step::Ask(tip.to_owned());
    }
    if code.has_web() && !layer.has_web() {
        let why = layer.needs_build.first().filter(|line| line.contains("web ABI")).cloned();
        return Step::Off(format!(
            "no longer applies: {}",
            why.unwrap_or_else(|| format!("{} has no web change", short(&layer.head)))
        ));
    }
    let changed = !layer.same(code) || layer.base != code.base || layer.web != code.web;
    if !changed {
        // The newest layer is built on another commit than this app's: the
        // web changes merged since are missing from it, so CI is asked for
        // one on this app (a fork builds its own).
        return match app_commit {
            Some(app) if layer.base != app && !matches!(published, Published::Fork { .. }) => {
                Step::Behind(app.to_owned())
            }
            _ => Step::Same,
        };
    }
    match fork_update_waits(published, layer) {
        Some(waits) => Step::Wait(waits),
        None => Step::Take,
    }
}

/// What [`rebuild_on_app`] did.
struct Rebuilt {
    note: String,
    on: Option<bool>,
    /// Refresh keeps following this rebuild.
    kept: bool,
    /// CI is building it: the waiter picks it up.
    building: bool,
}

/// An entry whose newest layer is built on another commit than the app's
/// (`Step::Behind`): CI is asked to build it on the app's commit once, the
/// current bundle stays on while it builds, and a build that fails turns the
/// entry off with the reason (rebuild.rs). One the person turned off is only
/// named.
fn rebuild_on_app(
    rebuilds: &mut Rebuilds,
    name: &str,
    on: bool,
    published: &Published,
    layer: &CodeLayer,
    app: &str,
    now_ms: u64,
) -> Rebuilt {
    let behind = format!("built on {}, not this app's {}", short(&layer.base), short(app));
    let record = rebuilds.by_name.get(name);
    let quiet = |note: String| Rebuilt { note, on: None, kept: false, building: false };
    if !rebuild::follows(on, record) {
        return quiet(format!("{behind}: web changes since are missing"));
    }
    match rebuild::verdict(record, &layer.head, app, now_ms, rebuild::ask_run) {
        Verdict::Ask => {
            let Some(asked) = ask_publish(published, Some(app)) else {
                return quiet(format!("{behind}: web changes since are missing"));
            };
            if !asked.asked {
                return quiet(format!("{behind}: web changes since are missing; {}", asked.line));
            }
            keep_rebuild(rebuilds, name, published, &asked, &layer.head, app, now_ms);
            Rebuilt {
                note: format!(
                    "{behind}: rebuilding it there, your current one stays on until it is ready; {}",
                    asked.line
                ),
                on: None,
                kept: true,
                building: true,
            }
        }
        Verdict::Wait(note) => Rebuilt { note, on: None, kept: true, building: true },
        Verdict::Off(note) => {
            if let Some(record) = rebuilds.by_name.get_mut(name) {
                record.failed = Some(note.clone());
                record.off_by_rebuild = true;
            }
            Rebuilt { note, on: Some(false), kept: true, building: false }
        }
        Verdict::Failed(note) => Rebuilt { note, on: None, kept: true, building: false },
    }
}

/// `cmux customize library refresh`: every code entry against what is
/// published (a folder: built again) and what this app is.
pub(crate) fn refresh(customize: &Customize, origin: &str, now_ms: u64) -> Result<Answer, Failure> {
    refresh_with(customize, origin, now_ms, true)
}

/// [`refresh`]; `waiter`: start the waiter when a rebuild is building (the
/// waiter's own refreshes do not).
pub(crate) fn refresh_with(
    customize: &Customize,
    origin: &str,
    now_ms: u64,
    waiter: bool,
) -> Result<Answer, Failure> {
    let mut rebuilds = Rebuilds::load(customize);
    let asked_before = rebuilds.by_name.clone();
    let mut kept = std::collections::BTreeSet::new();
    let mut building = false;
    let mut app = App::find();
    let http = Http::new()?;
    app.full_commit(&http);
    let listing = customize.library()?;
    let mut human = String::new();
    let mut results = Vec::new();
    for entry in listing.entries.iter().filter(|entry| entry.code.is_some()) {
        let Some(code) = entry.code.clone() else { continue };
        let name = entry.name.clone();
        let Some(published) = Published::of(&code) else {
            let note = super::dir::refresh_entry(customize, &code, origin, now_ms)?;
            human.push_str(&format!("{name}: {note}\n"));
            results.push(json!({ "name": name, "note": note, "turned_off": false }));
            continue;
        };
        let merge = match &published {
            Published::Pr(pr) => merged(&http, &code.repo, *pr),
            // A branch or a commit is in the build once the build has its head.
            Published::Ref { kind, name } => {
                let head = if *kind == CodeKind::Branch {
                    branch_tip(&http, name).unwrap_or_else(|| code.head.clone())
                } else {
                    code.head.clone()
                };
                Some(head)
            }
            Published::Fork { .. } => None,
        };
        let in_build = match (&merge, app.commit.as_deref()) {
            (Some(merge), Some(commit)) => contains(&http, &code.repo, merge, commit),
            _ => None,
        };
        let (note, on) = if code.kind == CodeKind::Pr && merge.is_some() {
            match in_build {
                Some(true) => ("merged: in your build".to_owned(), Some(false)),
                _ => ("merged: not in your build yet".to_owned(), None),
            }
        } else if code.kind != CodeKind::Pr && in_build == Some(true) {
            ("in your build".to_owned(), Some(false))
        } else if let Some(pointer) = pointer(&http, &published, app.commit.as_deref())? {
            let fork = Some(&published).filter(|p| matches!(p, Published::Fork { .. }));
            let layer = layer_from(&pointer, &app, fork)?;
            let tip = match &published {
                Published::Ref { kind: CodeKind::Branch, name } => branch_tip(&http, name),
                _ => None,
            };
            match refresh_step(&code, &layer, &published, tip.as_deref(), app.commit.as_deref()) {
                Step::Ask(tip) => {
                    let asked =
                        request_publish(&published, app.commit.as_deref()).unwrap_or_default();
                    (format!("the branch is at {}; {asked}", short(&tip)), None)
                }
                Step::Off(note) => (note, Some(false)),
                Step::Wait(note) => (note, None),
                Step::Take => {
                    install(customize, &http, &layer)?;
                    customize.library_update_code(layer.clone(), origin, now_ms)?;
                    // A rebuild that failed turned it off; this one works.
                    let back_on = rebuilds.by_name.get(&name).is_some_and(|r| r.off_by_rebuild);
                    (
                        format!("now at {} on {}", short(&layer.head), short(&layer.base)),
                        back_on.then_some(true),
                    )
                }
                Step::Behind(app) => {
                    let did = rebuild_on_app(
                        &mut rebuilds,
                        &name,
                        entry.on,
                        &published,
                        &layer,
                        &app,
                        now_ms,
                    );
                    if did.kept {
                        kept.insert(name.clone());
                    }
                    building |= did.building;
                    (did.note, did.on)
                }
                Step::Same => (String::new(), None),
            }
        } else {
            ("no published layer".to_owned(), None)
        };
        customize.library_settle_code(&name, &note, on, origin, now_ms)?;
        human.push_str(&format!(
            "{name}: {}\n",
            if note.is_empty() { "up to date" } else { note.as_str() }
        ));
        results.push(json!({ "name": name, "note": note, "turned_off": on == Some(false) }));
    }
    // A rebuild of an entry that is no longer behind (taken, in the build,
    // gone) is done.
    rebuilds.by_name.retain(|name, _| kept.contains(name));
    if rebuilds.by_name != asked_before {
        rebuilds
            .save()
            .map_err(|error| failure(format!("could not keep the rebuilds asked for: {error}")))?;
    }
    if building && waiter {
        rebuild::start_waiter();
    }
    if results.is_empty() {
        human.push_str("no code entries; `cmux customize use pr:N|branch:NAME|sha:SHA|dir:PATH|OWNER/REPO@REF` adds one\n");
    }
    Ok(Answer::Library { json: json!({ "refreshed": results }), human })
}

