//! `cmux-next.json` and `keybindings.json`, merged entry by entry.
//!
//! A setting is a leaf: a value with a row in the settings schema, a value
//! that is not an object, or an entry of a map whose members are whole
//! values (`shortcuts.bindings.<action>`, `agents.harnesses.<name>`). The
//! merge adds the leaves this build lacks; a leaf it has with another value
//! is listed as differing and replaced only with consent. Writes go through
//! `cmux_config::jsonc::set`, so the person's comments and order stay.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use cmux_config::jsonc;
use cmux_config::person::Kept;
use cmux_config::schema::Schema;
use serde_json::{Map, Value, json};

use crate::plan::{Action, Category, Item, Write};

/// Settings as key paths and values.
pub type Members = Vec<(Vec<String>, Value)>;

/// Top-level members that describe the file, not a setting.
const FILE_KEYS: &[&str] = &["$schema", "schemaVersion"];

/// Maps whose members are each one whole value.
const MAP_ROOTS: &[&[&str]] = &[&["shortcuts", "bindings"], &["agents", "harnesses"]];

/// Leaves of `value` below `path`: (key path, value).
pub fn leaves(value: &Value, schema: &Schema) -> Members {
    let mut out = Vec::new();
    let mut path = Vec::new();
    if let Value::Object(members) = value {
        for (key, child) in members {
            if FILE_KEYS.contains(&key.as_str()) {
                continue;
            }
            path.push(key.clone());
            walk(&mut path, child, schema, &mut out);
            path.pop();
        }
    }
    out
}

fn walk(path: &mut Vec<String>, value: &Value, schema: &Schema, out: &mut Members) {
    let parent_is_map = path.len() > 1
        && MAP_ROOTS.iter().any(|root| {
            root.len() == path.len() - 1 && root.iter().zip(path.iter()).all(|(a, b)| a == b)
        });
    match value {
        Value::Object(members)
            if !parent_is_map && schema.row_at(path).is_none() && !members.is_empty() =>
        {
            for (key, child) in members {
                path.push(key.clone());
                walk(path, child, schema, out);
                path.pop();
            }
        }
        _ => out.push((path.clone(), value.clone())),
    }
}

/// The value at `path` in `root`; `Err(prefix)` when a shorter prefix holds
/// a value that is not an object (the leaf would replace it).
fn lookup<'a>(root: &'a Value, path: &[String]) -> Result<Option<&'a Value>, usize> {
    let mut node = root;
    for (index, key) in path.iter().enumerate() {
        match node {
            Value::Object(members) => match members.get(key) {
                Some(child) => node = child,
                None => return Ok(None),
            },
            _ => return Err(index),
        }
    }
    Ok(Some(node))
}

/// The merge of `source`'s settings into `target`'s: (added, differing).
pub fn merge_members(source: &Value, target: &Value, schema: &Schema) -> (Members, Members) {
    let (mut added, mut differing) = (Vec::new(), Vec::new());
    let mut seen_prefixes: HashSet<Vec<String>> = HashSet::new();
    for (path, value) in leaves(source, schema) {
        match lookup(target, &path) {
            Ok(None) => added.push((path, value)),
            Ok(Some(existing)) if *existing == value => {}
            Ok(Some(_)) => differing.push((path, value)),
            Err(prefix) => {
                let prefix = path.get(..prefix.max(1)).unwrap_or(&path).to_vec();
                if seen_prefixes.insert(prefix.clone())
                    && !differing.iter().any(|(existing, _)| *existing == prefix)
                {
                    let whole =
                        lookup(source, &prefix).ok().flatten().cloned().unwrap_or(Value::Null);
                    differing.push((prefix, whole));
                }
            }
        }
    }
    (added, differing)
}

fn dotted(path: &[String]) -> String {
    path.join(".")
}

fn read_doc(path: &Path) -> Option<(String, Value)> {
    let text = std::fs::read_to_string(path).ok()?;
    let value = jsonc::parse(&text).ok()?;
    Some((text, value))
}

fn unreadable(category: Category, id: &str, source: &Path, target: &Path, why: &str) -> Item {
    let mut item = Item::file(category, id.into(), source, target, Action::Skip);
    item.note = Some(why.into());
    item.write = Write::None;
    item
}

/// Takes the members that change a security setting (cmux-config `Row::needs_person`) out: another
/// build's file is no proof of the person at this one.
fn take_security(members: &mut Members, left: &mut Vec<String>) {
    members.retain(|(path, _)| {
        let row = Schema::embedded().person_row(path);
        left.extend(row.map(|_| dotted(path)));
        row.is_none()
    });
}

/// The note that names the security settings that stayed behind.
fn left_note(mut left: Vec<String>) -> Option<String> {
    left.sort();
    left.dedup();
    (!left.is_empty()).then(|| {
        format!("security settings do not come over, set them in Settings: {}", left.join(", "))
    })
}

/// The `cmux-next.json` item, `None` when the source has none.
pub fn plan_settings(from: &Path, to: &Path) -> Option<Item> {
    let name = cmux_config::location::NEXT_FILE_NAME;
    let (source, target) = (from.join(name), to.join(name));
    if !source.is_file() {
        return None;
    }
    let refused = |why| Some(unreadable(Category::Settings, name, &source, &target, why));
    let Some((source_text, source_value)) = read_doc(&source) else {
        return refused("the source settings file does not parse");
    };
    if !target.exists() {
        let mut item = Item::file(Category::Settings, name.into(), &source, &target, Action::Add);
        let left = cmux_config::person::settings(&source_value);
        // The answer is checked: the paths of the security settings that would still come over.
        let text = match cmux_config::person::keep_settings(&json!({}), &source_text) {
            Ok(Kept::Text(text)) => text,
            Ok(Kept::Stuck(paths)) => {
                let keys: Vec<_> = paths.iter().map(|path| dotted(path)).collect();
                return refused(&format!(
                    "the source settings file has a security setting that cannot be left out: {}",
                    keys.join(", ")
                ));
            }
            Err(_) => return refused("the source settings file does not parse"),
        };
        if !left.is_empty() {
            item.write = Write::Text(text);
            item.note = left_note(left.iter().map(|(path, _)| dotted(path)).collect());
        }
        return Some(item);
    }
    let Some((_, target_value)) = read_doc(&target) else {
        return refused("this build's settings file does not parse");
    };
    let (mut added, mut differing) =
        merge_members(&source_value, &target_value, Schema::embedded());
    let mut left = Vec::new();
    take_security(&mut added, &mut left);
    take_security(&mut differing, &mut left);
    let action =
        if added.is_empty() && differing.is_empty() { Action::Same } else { Action::Merge };
    let mut item = Item::file(Category::Settings, name.into(), &source, &target, action);
    item.added = added.iter().map(|(path, _)| dotted(path)).collect();
    item.differing = differing.iter().map(|(path, _)| dotted(path)).collect();
    item.note = left_note(left);
    item.write = if action == Action::Same {
        Write::None
    } else {
        Write::Members { add: added, replace: differing }
    };
    Some(item)
}

/// A binding's borrowed identity: its key chord and `when` clause.
fn binding_slot_ref(entry: &Value) -> Option<(&str, &str)> {
    let key = entry.get("key")?.as_str()?;
    let when = entry.get("when").and_then(Value::as_str).unwrap_or_default();
    Some((key, when))
}

fn binding_label(entry: &Value) -> String {
    let command = entry.get("command").and_then(Value::as_str).unwrap_or("?");
    match binding_slot_ref(entry) {
        Some((key, "")) => format!("{key} → {command}"),
        Some((key, when)) => format!("{key} → {command} (when {when})"),
        None => command.to_owned(),
    }
}

/// Bindings `source` has that `target` lacks, and ones whose key and
/// `when` this build binds to another command (with the target's index).
pub fn merge_entries(source: &[Value], target: &[Value]) -> (Vec<Value>, Vec<(usize, Value)>) {
    let mut by_slot: HashMap<(&str, &str), (usize, Vec<&Value>)> =
        HashMap::with_capacity(target.len());
    let mut no_slot: Vec<&Value> = Vec::new();
    for (index, entry) in target.iter().enumerate() {
        if let Some(slot) = binding_slot_ref(entry) {
            by_slot.entry(slot).or_insert_with(|| (index, Vec::new())).1.push(entry);
        } else {
            no_slot.push(entry);
        }
    }
    let (mut added, mut differing) = (Vec::new(), Vec::new());
    for entry in source {
        if let Some(slot) = binding_slot_ref(entry) {
            if let Some((first_index, existing)) = by_slot.get(&slot) {
                if existing.contains(&entry) {
                    continue;
                }
                differing.push((*first_index, entry.clone()));
            } else {
                added.push(entry.clone());
            }
        } else if !no_slot.contains(&entry) {
            added.push(entry.clone());
        }
    }
    (added, differing)
}

/// The `keybindings.json` item, `None` when the source has none.
pub fn plan_keybindings(from: &Path, to: &Path) -> Option<Item> {
    let name = "keybindings.json";
    let (source, target) = (from.join(name), to.join(name));
    if !source.is_file() {
        return None;
    }
    let Some((_, Value::Array(source_entries))) = read_doc(&source) else {
        return Some(unreadable(
            Category::Keybindings,
            name,
            &source,
            &target,
            "the source keybindings file is not a list",
        ));
    };
    if !target.exists() {
        return Some(Item::file(Category::Keybindings, name.into(), &source, &target, Action::Add));
    }
    let Some((_, Value::Array(target_entries))) = read_doc(&target) else {
        return Some(unreadable(
            Category::Keybindings,
            name,
            &source,
            &target,
            "this build's keybindings file is not a list",
        ));
    };
    let (added, differing) = merge_entries(&source_entries, &target_entries);
    let action =
        if added.is_empty() && differing.is_empty() { Action::Same } else { Action::Merge };
    let mut item = Item::file(Category::Keybindings, name.into(), &source, &target, action);
    item.added = added.iter().map(binding_label).collect();
    item.differing = differing.iter().map(|(_, entry)| binding_label(entry)).collect();
    item.write = if action == Action::Same {
        Write::None
    } else {
        Write::Entries { add: added, replace: differing }
    };
    Some(item)
}

/// `text` with `members` set (comments and order kept).
pub fn set_members(mut text: String, members: &[(Vec<String>, Value)]) -> Result<String, String> {
    if text.trim().is_empty() {
        text = "{}\n".into();
    }
    for (path, value) in members {
        text = jsonc::set(&text, path, value)
            .map_err(|error| format!("{}: {error:?}", dotted(path)))?;
    }
    Ok(text)
}

/// `text` (a JSONC array) with `add` appended and `replace` put in place.
pub fn set_entries(
    mut text: String,
    add: &[Value],
    replace: &[(usize, Value)],
) -> Result<String, String> {
    if text.trim().is_empty() {
        text = "[]\n".into();
    }
    for (index, value) in replace {
        text = jsonc::array_replace(&text, *index, value)
            .map_err(|error| format!("binding {index}: {error:?}"))?;
    }
    for value in add {
        text = jsonc::array_append(&text, value).map_err(|error| format!("binding: {error:?}"))?;
    }
    Ok(text)
}

/// Settings to set in `target` (a JSONC document) from `wanted` leaves, as
/// [`merge_members`] splits them (Ghostty's mapped values).
pub fn split_wanted(wanted: &Map<String, Value>, target: &Value) -> (Members, Members) {
    let (mut added, mut differing) = (Vec::new(), Vec::new());
    for (key, value) in wanted {
        let path: Vec<String> = key.split('.').map(str::to_owned).collect();
        match lookup(target, &path) {
            Ok(None) => added.push((path, value.clone())),
            Ok(Some(existing)) if existing == value => {}
            _ => differing.push((path, value.clone())),
        }
    }
    (added, differing)
}

#[cfg(test)]
#[path = "settings_tests.rs"]
mod tests;
