//! `settings.set`, `settings.reset`, `settings.reset_all` and
//! `settings.edit` on the file text (Swift `setSetting`, `removePruning`,
//! `resetAllSettings`, the socket's `writeSetting`, and `CmuxConfigFile`'s
//! `apply`, `setUnset` and `removeUnchanged`).

use serde_json::Value;

use super::replay::{Lookup, fingerprint};
use super::{
    Applied, Change, Edit, EditKind, MAX_EDITS, Op, Origin, Outcome, State, Target, WriteMeta, diff,
};
use crate::guard::{managed_key_for_path, managed_key_for_removal};
use crate::history::{self, HistoryEntry};
use crate::jsonc::{self, JsoncError};
use crate::keypath::{RESERVED_SHORTCUT_KEYS, dotted, spelled_parts, spells};
use crate::refusal::Refusal;
use crate::schema::{
    Row, accepts, normalize_backdrop, recents_of, record_recent, replaced_by_row, retired_keys,
    retired_reason,
};
use crate::value::{canonical, is_empty_object, value_at};

fn not_a_write() -> Refusal {
    Refusal::InvalidParams { message: "apply_write takes write ops only".to_string() }
}

pub(super) fn apply_write(
    state: &State,
    op: Op,
    history: &[HistoryEntry],
) -> Result<Applied, Refusal> {
    let meta = match &op {
        Op::Set { meta, .. }
        | Op::Reset { meta, .. }
        | Op::ResetAll { meta }
        | Op::Edit { meta, .. }
        | Op::Undo { meta }
        | Op::Restore { meta, .. }
        | Op::ResetGroup { meta, .. } => meta.clone(),
        _ => return Err(not_a_write()),
    };
    let print = fingerprint(&op);
    if let Some(key) = &meta.idempotency_key {
        match state.replay.lookup(key, &print) {
            Lookup::Replay(outcome) => {
                return Ok(Applied {
                    state: state.clone(),
                    changes: Vec::new(),
                    outcome,
                    write: None,
                    undoes: None,
                });
            }
            Lookup::Conflict(committed_operation) => {
                return Err(Refusal::IdempotencyConflict {
                    idempotency_key: key.clone(),
                    committed_operation,
                });
            }
            Lookup::Miss => {}
        }
    }
    if let Some(expected) = meta.if_revision
        && expected != state.revision
    {
        return Err(Refusal::RevisionConflict { expected, actual: state.revision });
    }
    let source = state.source.as_str();
    // Undo and restore write a saved text back as it was: no background note.
    let recovers = matches!(op, Op::Undo { .. } | Op::Restore { .. });
    let mut undoes = None;
    let (text, applied_edits) = match op {
        Op::Set { target, value, meta } => {
            (set_text(state, source, &target, canonical(value), &meta, true)?, Vec::new())
        }
        Op::Reset { target, meta } => (reset_text(state, source, &target, &meta)?, Vec::new()),
        Op::ResetAll { meta } => (reset_all_text(state, &meta)?, Vec::new()),
        Op::Edit { edits, meta } => edit_text(state, &edits, &meta)?,
        Op::Undo { meta } => {
            writable(state)?;
            let entry =
                history::undo_pick(history, source).ok_or_else(|| Refusal::InvalidParams {
                    message: "nothing to undo: the settings history has no change to take back"
                        .to_string(),
                })?;
            undoes = Some(entry.revision);
            (restore_text(state, &entry.before, &meta)?, Vec::new())
        }
        Op::Restore { revision, meta } => {
            writable(state)?;
            let entry = history::find(history, revision).ok_or_else(|| Refusal::InvalidParams {
                message: format!(
                    "the settings history has no change with revision {revision} (see settings.history)"
                ),
            })?;
            (restore_text(state, &entry.before, &meta)?, Vec::new())
        }
        Op::ResetGroup { group, meta } => (reset_group_text(state, &group, &meta)?, Vec::new()),
        _ => return Err(not_a_write()),
    };
    let mut next = state.clone();
    let mut applied = if text == state.source {
        let outcome = Outcome {
            revision: state.revision,
            keys: Vec::new(),
            replayed: false,
            applied: applied_edits,
        };
        Applied { state: next, changes: Vec::new(), outcome, write: None, undoes: None }
    } else {
        next.read_file(super::FileRead::Text(text.clone()));
        if let Some(problem) = &next.file_problem {
            return Err(Refusal::FileUnreadable { message: problem.clone() });
        }
        next.recompute();
        // Once per write, so an edit batch records the background it started from.
        let text = if recovers {
            text
        } else {
            match record_background(state, &next, text)? {
                Recorded::Same(text) => text,
                Recorded::Changed(text) => {
                    next.read_file(super::FileRead::Text(text.clone()));
                    next.recompute();
                    text
                }
            }
        };
        next.revision = state.revision + 1;
        // Every applied write bumps the revision once, even when no value changed.
        let keys = diff::changed_keys(&state.effective, &next.effective);
        let change =
            Change { revision: next.revision, keys: keys.clone(), origin: meta.origin.recorded() };
        let outcome =
            Outcome { revision: next.revision, keys, replayed: false, applied: applied_edits };
        Applied { state: next, changes: vec![change], outcome, write: Some(text), undoes }
    };
    if let Some(key) = meta.idempotency_key {
        applied.state.replay.insert(key, print, applied.outcome.clone());
    }
    Ok(applied)
}

/// Never rewrite a file the user left broken: they would lose it.
fn writable(state: &State) -> Result<(), Refusal> {
    match &state.file_problem {
        Some(problem) => Err(Refusal::FileUnreadable { message: problem.clone() }),
        None => Ok(()),
    }
}

/// `settings.restore` and `settings.undo`: the earlier file `text` as it
/// stands. It must parse to an object (the write's own read checks again).
/// Managed keys are not checked: the file may hold any value for them and
/// the managed value still wins. An origin other than the person may change
/// only what `settings.set` lets it change: every row whose file value
/// differs passes [`check_agent`], and so does any other path that differs
/// (origin `mcp` may change no path outside the schema).
fn restore_text(state: &State, text: &str, meta: &WriteMeta) -> Result<String, Refusal> {
    writable(state)?;
    let root = match jsonc::parse(text) {
        Ok(root @ Value::Object(_)) => root,
        Ok(_) => {
            return Err(Refusal::FileUnreadable {
                message: "the earlier settings file's root is not an object".to_string(),
            });
        }
        Err(error) => return Err(unreadable(error)),
    };
    if !meta.origin.is_person() || meta.origin == Origin::Claimed {
        let mut refused = Refused::default();
        let current = &state.file_root;
        for row in &state.schema.rows {
            if value_at(current, &row.path) != value_at(&root, &row.path) {
                refused.note(check_agent(state, Some(row), &row.path, meta))?;
            }
        }
        let (current, earlier) = (without_rows(current, state), without_rows(&root, state));
        let mut paths = Vec::new();
        differences(&current, &earlier, &mut Vec::new(), &mut paths);
        for path in paths {
            refused.note(check_agent(state, None, &path, meta))?;
        }
        refused.result(state)?;
    }
    Ok(text.to_string())
}

/// The agent refusals of a write that changes many settings, as one: the person is asked about all of it
/// at once, so the refusal names each key.
#[derive(Default)]
struct Refused(Option<Refusal>);

impl Refused {
    fn note(&mut self, checked: Result<(), Refusal>) -> Result<(), Refusal> {
        match checked {
            Err(next @ Refusal::AgentRefused { .. }) => {
                self.0 = Some(match self.0.take() {
                    Some(first) => first.and(next),
                    None => next,
                });
                Ok(())
            }
            other => other,
        }
    }

    /// The refusal, at the revision of `state`: the person's yes is for this write and no later one.
    fn result(self, state: &State) -> Result<(), Refusal> {
        match self.0 {
            None => Ok(()),
            Some(Refusal::AgentRefused { key, reason, also, .. }) => {
                let revision = Some(state.revision);
                Err(Refusal::AgentRefused { key, reason, also, revision })
            }
            Some(other) => Err(other),
        }
    }
}

/// `root` without the values of schema rows (empty objects left pruned).
fn without_rows(root: &Value, state: &State) -> Value {
    let mut root = root.clone();
    for row in &state.schema.rows {
        remove_value(&mut root, &row.path);
    }
    root
}

/// Removes the member at `path`, and each object the removal left empty.
fn remove_value(value: &mut Value, path: &[String]) {
    let Value::Object(members) = value else { return };
    match path {
        [] => {}
        [last] => {
            members.remove(last);
        }
        [first, rest @ ..] => {
            if let Some(child) = members.get_mut(first) {
                remove_value(child, rest);
                if child.as_object().is_some_and(serde_json::Map::is_empty) {
                    members.remove(first);
                }
            }
        }
    }
}

/// Every path where `a` and `b` differ, added to `found`: objects are compared member by member,
/// and an object only one side has is named by each value inside it, so no name in it goes unseen.
fn differences(a: &Value, b: &Value, path: &mut Vec<String>, found: &mut Vec<Vec<String>>) {
    let none = serde_json::Map::new();
    let (left, right) = match (a, b) {
        (Value::Object(left), Value::Object(right)) => (left, right),
        (Value::Object(left), Value::Null) if !left.is_empty() => (left, &none),
        (Value::Null, Value::Object(right)) if !right.is_empty() => (&none, right),
        _ if a != b => return found.push(path.clone()),
        _ => return,
    };
    let added = right.keys().filter(|name| !left.contains_key(*name));
    for name in left.keys().chain(added) {
        path.push(name.clone());
        match (left.get(name), right.get(name)) {
            (Some(x), Some(y)) => differences(x, y, path, found),
            // A member set to `null` is not a missing one, though both read as no value.
            (Some(Value::Null), None) | (None, Some(Value::Null)) => found.push(path.clone()),
            (x, y) => {
                differences(x.unwrap_or(&Value::Null), y.unwrap_or(&Value::Null), path, found);
            }
        }
        path.pop();
    }
}

/// `settings.reset_group`: removes every row of the group (or section) the
/// file sets, with the replaced old key, in one text; managed rows stay
/// (as in `settings.reset_all`), and each removed row passes the agent
/// check of `settings.reset`. Unlike reset_all, `kept_on_reset_all` rows of
/// the group reset too: the caller named this area.
fn reset_group_text(state: &State, group: &str, meta: &WriteMeta) -> Result<String, Refusal> {
    writable(state)?;
    let rows = state.schema.rows_in_group(group);
    if rows.is_empty() {
        return Err(Refusal::InvalidParams {
            message: format!(
                "unknown settings group '{group}'; groups are: {}",
                state.schema.group_names().join(", ")
            ),
        });
    }
    let managed = &state.effective.managed_keys;
    let file = &state.file_root;
    let mut text = state.source.clone();
    let mut refused = Refused::default();
    for row in rows {
        let replaced =
            replaced_by_row(&row.path).any(|replaced| value_at(file, &replaced.old).is_some());
        if value_at(file, &row.path).is_none() && !replaced {
            continue;
        }
        if managed.contains_key(&row.key)
            || managed_key_for_removal(managed, row.path.as_slice()).is_some()
        {
            continue;
        }
        refused.note(check_agent(state, Some(row), &row.path, meta))?;
        text = remove_pruning(without_replaced(text, &row.path)?, &row.path)?;
    }
    refused.result(state)?;
    Ok(text)
}

fn writable_path(state: &State, target: &Target) -> Result<Vec<String>, Refusal> {
    writable(state)?;
    let path = target.path();
    if path.is_empty() {
        return Err(Refusal::InvalidParams { message: "invalid settings path ''".to_string() });
    }
    Ok(path)
}

/// A user-only row (`agent_settable: false`) changes only for origin `user`
/// or `app` (the person, through the app or `--origin user`), like the app
/// socket's user-only refusal. Origin `mcp` may change only agent-settable
/// rows. Origins are declared by the client: this stops cooperative agents
/// and scripts; sandboxed apps and remote peers are always `mcp`.
///
/// A security row ([`Row::needs_person`]) also needs the proof: a caller that
/// only declares the person ([`Origin::Claimed`]) is refused, as is any
/// other caller's write to the object above such a row (a reset removes it).
///
/// A path with no row that spells a user-only or security row another way (`["agents.trust",
/// "autoTrust"]`, another case, an empty part) is that row: a reader of the file may take it so.
fn check_agent(
    state: &State,
    row: Option<&Row>,
    path: &[String],
    meta: &WriteMeta,
) -> Result<(), Refusal> {
    if meta.origin == Origin::Claimed || !meta.origin.is_person() {
        let spelled = spelled_parts(path);
        let user_only = |row: &&Row| {
            !row.agent_settable && !row.path.starts_with(path) && spells(&spelled, &row.key)
        };
        let guarded = state.schema.person_row(path).or_else(|| {
            let mut rows = state.schema.rows.iter().filter(|_| !meta.origin.is_person());
            rows.find(user_only)
        });
        if let Some(row) = guarded {
            return Err(agent_refused(row));
        }
    }
    if meta.origin.is_person() {
        return Ok(());
    }
    match row {
        None if meta.origin != Origin::Mcp => Ok(()),
        None => Err(Refusal::AgentRefused {
            key: dotted(path),
            reason: None,
            also: Vec::new(),
            revision: None,
        }),
        Some(row) if !row.agent_settable => Err(agent_refused(row)),
        Some(_) => Ok(()),
    }
}

fn agent_refused(row: &Row) -> Refusal {
    Refusal::AgentRefused {
        key: row.key.clone(),
        reason: row.agent_refusal.clone(),
        also: Vec::new(),
        revision: None,
    }
}

fn check_managed(state: &State, path: &[String]) -> Result<(), Refusal> {
    match managed_key_for_path(&state.effective.managed_keys, path) {
        Some((key, source)) => {
            Err(Refusal::Managed { key: key.to_string(), source: source.clone() })
        }
        None => Ok(()),
    }
}

/// `settings.edit`: each edit on the text the edits before it left, with
/// the checks of `settings.set` and `settings.reset`; the managed keys, the
/// layers below the file and the domains are the state's. Returns the text
/// and the indexes of the edits that applied.
fn edit_text(
    state: &State,
    edits: &[Edit],
    meta: &WriteMeta,
) -> Result<(String, Vec<usize>), Refusal> {
    if edits.is_empty() || edits.len() > MAX_EDITS {
        return Err(Refusal::InvalidParams {
            message: format!("settings.edit takes 1 to {MAX_EDITS} edits, not {}", edits.len()),
        });
    }
    if let Some(problem) = &state.file_problem {
        // Never rewrite a file the user left broken, even when no condition holds.
        return Err(Refusal::FileUnreadable { message: problem.clone() });
    }
    let mut text = state.source.clone();
    let mut applied = Vec::new();
    for (index, edit) in edits.iter().enumerate() {
        let holds = match &edit.kind {
            EditKind::Set(_) | EditKind::SetExact(_) | EditKind::Reset => true,
            EditKind::SetUnset(_) => file_value(&text, &edit.target)?.is_none(),
            EditKind::ResetUnchanged(expected) => {
                file_value(&text, &edit.target)?.map(canonical) == Some(canonical(expected.clone()))
            }
        };
        if !holds {
            continue;
        }
        text = match &edit.kind {
            EditKind::Set(value) | EditKind::SetUnset(value) => {
                set_text(state, &text, &edit.target, canonical(value.clone()), meta, true)?
            }
            EditKind::SetExact(value) => {
                set_text(state, &text, &edit.target, canonical(value.clone()), meta, false)?
            }
            EditKind::Reset | EditKind::ResetUnchanged(_) => {
                reset_text(state, &text, &edit.target, meta)?
            }
        };
        applied.push(index);
    }
    Ok((text, applied))
}

/// The value `text` holds at the target's path, if any.
fn file_value(text: &str, target: &Target) -> Result<Option<Value>, Refusal> {
    let root = jsonc::parse(text).map_err(unreadable)?;
    Ok(value_at(&root, &target.path()).cloned())
}

/// `remove_default`: a schema row set to its default loses its key
/// (`settings.set`); `set_exact` passes false and keeps it.
fn set_text(
    state: &State,
    source: &str,
    target: &Target,
    value: Value,
    meta: &WriteMeta,
    remove_default: bool,
) -> Result<String, Refusal> {
    let path = writable_path(state, target)?;
    if let Some(reason) = retired_reason(&path) {
        return Err(Refusal::Removed { key: dotted(&path), reason: reason.to_string() });
    }
    let row = state.schema.row_at(&path);
    check_agent(state, row, &path, meta)?;
    check_managed(state, &path)?;
    // A pasted YouTube address in a background row is stored as its `youtube:` id.
    let value = match row {
        Some(row) if row.key == crate::theme_sides::THEME_KEY => place_theme(source, value),
        Some(row) => normalize_backdrop(row, value),
        None => value,
    };
    if let Some(row) = row {
        accepts(row, &value, &state.domains)?;
        // The default's own value removes the key, so it keeps following the default when a later
        // release changes it (Swift `isUnsetValue`); not when a layer below the file fills the key.
        if remove_default
            && row.default.clone().map(canonical).as_ref() == Some(&value)
            && !state.managed.recommended.contains_key(&row.key)
            && !state.team.defaults.contains_key(&row.key)
            && !overrides_group_background(state, source, row, &value)?
        {
            let text = remove_pruning(without_replaced(source.to_string(), &path)?, &path)?;
            return Ok(text);
        }
    }
    if row.is_none() {
        check_row_overlap(state, &path)?;
    }
    let text = without_replaced(source.to_string(), &path)?;
    jsonc::set(&text, &path, &value).map_err(unreadable)
}

/// One scheme name written to `appearance.theme` edits its light or dark slot and keeps the other
/// (`crate::theme_sides::placed`); a pair or a theme of no known side is stored as written.
fn place_theme(source: &str, value: Value) -> Value {
    let Value::String(text) = &value else { return value };
    let root = jsonc::parse(source).ok();
    let current = root.as_ref().and_then(crate::theme_sides::stored);
    match crate::theme_sides::placed(text, current, crate::theme_sides::builtin_side) {
        Some(pair) => Value::String(pair),
        None => value,
    }
}

fn overrides_group_background(
    state: &State,
    source: &str,
    row: &Row,
    value: &Value,
) -> Result<bool, Refusal> {
    if row.key != crate::sidebar_look::GROUP_BACKGROUND || source == state.source {
        return Ok(state.overrides_group_background(row, value));
    }
    // Earlier edits in this batch may have changed the selected look or its theme.
    let mut pending = state.clone();
    pending.file_root = jsonc::parse(source).map_err(unreadable)?;
    pending.recompute();
    Ok(pending.overrides_group_background(row, value))
}

const BACKGROUND: [&str; 2] = ["appearance", "background"];
const BACKGROUND_RECENTS: [&str; 2] = ["appearance", "backgroundRecents"];

enum Recorded {
    Same(String),
    Changed(String),
}

/// The background cmux shows: the effective value (theme, file, team defaults, recommended), else
/// the schema default.
fn shown_background(state: &State) -> Option<String> {
    let path = parts(&BACKGROUND);
    value_at(&state.effective.root, &path)
        .cloned()
        .or_else(|| state.schema.row_at(&path).and_then(|row| row.default.clone()))
        .and_then(|value| value.as_str().map(str::to_string))
}

/// After a write that changes the background shown, from any surface, the background it replaced
/// goes first in `appearance.backgroundRecents` (Leo, 2026-11-22: "it was cumbersome back then to
/// switch back"), and the new one leaves the list. Nothing is recorded when the shown value did
/// not change or a policy manages the recents.
fn record_background(state: &State, next: &State, text: String) -> Result<Recorded, Refusal> {
    let recents_path = parts(&BACKGROUND_RECENTS);
    if check_managed(state, &recents_path).is_err() {
        return Ok(Recorded::Same(text));
    }
    let (Some(previous), now) = (shown_background(state), shown_background(next)) else {
        return Ok(Recorded::Same(text));
    };
    if now.as_deref() == Some(previous.as_str()) {
        return Ok(Recorded::Same(text));
    }
    let root = jsonc::parse(&text).map_err(unreadable)?;
    let old = recents_of(value_at(&root, &recents_path));
    // The background now shown is not a recent one: the list is what one click goes back to.
    let mut recents = record_recent(&old, &previous);
    recents.retain(|recent| Some(recent) != now.as_ref());
    if recents == old {
        return Ok(Recorded::Same(text));
    }
    let value = Value::Array(recents.into_iter().map(Value::String).collect());
    Ok(Recorded::Changed(jsonc::set(&text, &recents_path, &value).map_err(unreadable)?))
}

/// `text` without the retired keys the row at `path` replaced, so no old key
/// applies behind a write or reset of the row (`schema::retired`).
fn without_replaced(mut text: String, path: &[String]) -> Result<String, Refusal> {
    for replaced in replaced_by_row(path) {
        let root = jsonc::parse(&text).map_err(unreadable)?;
        if value_at(&root, &replaced.old).is_some() {
            text = remove_pruning(text, &replaced.old)?;
        }
    }
    Ok(text)
}

/// A non-row path may not hold or sit inside a row: writing an ancestor
/// object would replace rows without validating them, and writing below a
/// row would turn its value into an object. A path that only spells a row
/// another way is refused too, for every writer: a setting has one place.
fn check_row_overlap(state: &State, path: &[String]) -> Result<(), Refusal> {
    let spelled = spelled_parts(path);
    let overlapping = state.schema.rows.iter().find(|row| spells(&spelled, &row.key));
    match overlapping {
        None => Ok(()),
        Some(row) => Err(Refusal::InvalidParams {
            message: format!(
                "'{}' overlaps the setting '{}'; set each setting by its own key",
                dotted(path),
                row.key
            ),
        }),
    }
}

fn reset_text(
    state: &State,
    source: &str,
    target: &Target,
    meta: &WriteMeta,
) -> Result<String, Refusal> {
    let path = writable_path(state, target)?;
    let row = state.schema.row_at(&path);
    check_agent(state, row, &path, meta)?;
    check_managed(state, &path)?;
    // A retired key may be removed from an old file (pruning like a row).
    let text = without_replaced(source.to_string(), &path)?;
    let text = if row.is_some() || retired_reason(&path).is_some() {
        remove_pruning(text, &path)?
    } else {
        jsonc::remove(&text, &path).map_err(unreadable)?
    };
    Ok(text)
}

/// Removes every schema key and every shortcut override. Custom actions,
/// tab bar buttons, keys the schema does not know, `kept_on_reset_all` rows
/// and managed keys stay.
fn reset_all_text(state: &State, meta: &WriteMeta) -> Result<String, Refusal> {
    if !meta.origin.is_person() {
        return Err(Refusal::AgentRefused {
            key: "settings.reset_all".to_string(),
            reason: Some("destructive".to_string()),
            also: Vec::new(),
            revision: None,
        });
    }
    writable_path(state, &Target::Key("settings".to_string()))?;
    let managed = &state.effective.managed_keys;
    let removable = |path: &[String]| managed_key_for_removal(managed, path).is_none();
    let mut text = state.source.clone();
    let mut refused = Refused::default();
    for row in &state.schema.rows {
        if managed.contains_key(&row.key)
            || row.kept_on_reset_all
            || !removable(row.path.as_slice())
        {
            continue;
        }
        if value_at(&state.file_root, &row.path).is_some()
            || replaced_by_row(&row.path).any(|old| value_at(&state.file_root, &old.old).is_some())
        {
            refused.note(check_agent(state, Some(row), &row.path, meta))?;
        }
        text = remove_pruning(text, &row.path)?;
    }
    refused.result(state)?;
    // Retired keys go too, as in Swift `resetAllSettings`: an old key a row
    // replaced would apply again behind the reset.
    for (key, _) in retired_keys() {
        let path: Vec<String> = key.split('.').map(str::to_string).collect();
        if removable(path.as_slice()) && !managed.contains_key(key) {
            text = remove_pruning(text, &path)?;
        }
    }
    let bindings = parts(&["shortcuts", "bindings"]);
    if removable(bindings.as_slice()) {
        text = jsonc::remove(&text, &bindings).map_err(unreadable)?;
    }
    let root = jsonc::parse(&text).map_err(unreadable)?;
    if let Some(Value::Object(members)) = value_at(&root, &["shortcuts"]) {
        for key in members.keys().filter(|key| !RESERVED_SHORTCUT_KEYS.contains(&key.as_str())) {
            let shortcut = parts(&["shortcuts", key.as_str()]);
            if removable(shortcut.as_slice()) {
                text = jsonc::remove(&text, &shortcut).map_err(unreadable)?;
            }
        }
    }
    prune_empty(&mut text, &parts(&["shortcuts"]))?;
    Ok(text)
}

/// Removes `path`, then each parent object that became empty.
fn remove_pruning(text: String, path: &[String]) -> Result<String, Refusal> {
    let mut text = jsonc::remove(&text, path).map_err(unreadable)?;
    let mut parent = path.split_last().map(|(_, parent)| parent.to_vec()).unwrap_or_default();
    while !parent.is_empty() && prune_empty(&mut text, &parent)? {
        parent.pop();
    }
    Ok(text)
}

/// Removes the object at `path` when it has no members. True when removed.
fn prune_empty(text: &mut String, path: &[String]) -> Result<bool, Refusal> {
    let root = jsonc::parse(text).map_err(unreadable)?;
    if !is_empty_object(value_at(&root, path)) {
        return Ok(false);
    }
    *text = jsonc::remove(text, path).map_err(unreadable)?;
    Ok(true)
}

fn parts(names: &[&str]) -> Vec<String> {
    names.iter().map(|name| name.to_string()).collect()
}

fn unreadable(error: JsoncError) -> Refusal {
    Refusal::FileUnreadable { message: error.to_string() }
}
