//! `spec/api-registry.json`: one row per daemon surface cmux serves, so one
//! place answers "which daemon serves which methods, from which spec, and does
//! it describe itself over its own socket" (hq RFD versioned-method-registry).
//!
//! Each row names its spec file (paths from the repository root) and the JSON
//! pointers of its method lists. [`check`] recomputes every row's counts and
//! digest from the spec and fails on drift, on a row whose spec is gone, and on
//! a method-list spec in the scanned folders that no row and no `not_api`
//! entry names. A surface with no machine-readable spec yet (the device hub)
//! keeps `spec: null` and must say why in `gap`.
//!
//! The digest is FNV-1a 64 over the sorted method names of every list. It
//! detects added, removed and renamed methods; schema changes inside a method
//! are `api-compat-check`'s job, not this one's.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use serde_json::{Map, Value, json};

/// The folders scanned for method-list specs, from the repository root, and
/// the top-level keys that mark a file as one.
pub const SCAN_DIRS: &[&str] =
    &["cmux-tui/spec", "cmux-tui/crates/*/spec", "cmux-next-ios/rust/crates/*"];
pub const LIST_KEYS: &[&str] = &["commands", "methods", "operations"];

/// The names in one method list: an object's keys, or each array element's
/// `name` (or `method`).
pub fn names(list: &Value) -> Result<Vec<String>, String> {
    let mut out: Vec<String> = match list {
        Value::Object(map) => map.keys().cloned().collect(),
        Value::Array(items) => items
            .iter()
            .map(|item| {
                item.get("name")
                    .or_else(|| item.get("method"))
                    .and_then(Value::as_str)
                    .map(str::to_owned)
                    .ok_or_else(|| format!("a list entry has no name: {item}"))
            })
            .collect::<Result<_, _>>()?,
        other => return Err(format!("a method list is neither an object nor an array: {other}")),
    };
    out.sort();
    Ok(out)
}

fn fnv1a64(bytes: impl IntoIterator<Item = u8>, mut hash: u64) -> u64 {
    for byte in bytes {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}

/// Counts and digest of a spec for the given `lists` (name -> JSON pointer).
pub fn measure(
    spec: &Value,
    lists: &BTreeMap<String, String>,
) -> Result<(BTreeMap<String, usize>, String), String> {
    let mut counts = BTreeMap::new();
    let mut hash = 0xcbf2_9ce4_8422_2325_u64;
    for (list, pointer) in lists {
        let value =
            spec.pointer(pointer).ok_or_else(|| format!("{list}: no value at {pointer}"))?;
        let found = names(value)?;
        hash = fnv1a64(list.bytes().chain(*b":\n"), hash);
        for name in &found {
            hash = fnv1a64(name.bytes().chain(*b"\n"), hash);
        }
        counts.insert(list.clone(), found.len());
    }
    Ok((counts, format!("fnv1a64:{hash:016x}")))
}

/// Specs under [`SCAN_DIRS`] with a top-level [`LIST_KEYS`] key, as
/// repository-relative paths.
pub fn scan(repo: &Path) -> Vec<String> {
    let mut out = BTreeSet::new();
    for pattern in SCAN_DIRS {
        let mut dirs = vec![repo.to_path_buf()];
        for part in pattern.split('/') {
            let mut next = Vec::new();
            for dir in dirs {
                if part == "*" {
                    if let Ok(entries) = std::fs::read_dir(&dir) {
                        next.extend(entries.flatten().map(|e| e.path()).filter(|p| p.is_dir()));
                    }
                } else {
                    next.push(dir.join(part));
                }
            }
            dirs = next;
        }
        for dir in dirs {
            let Ok(entries) = std::fs::read_dir(&dir) else { continue };
            for path in entries.flatten().map(|e| e.path()) {
                if path.extension().is_none_or(|ext| ext != "json") {
                    continue;
                }
                let Ok(bytes) = std::fs::read(&path) else { continue };
                let Ok(Value::Object(top)) = serde_json::from_slice::<Value>(&bytes) else {
                    continue;
                };
                if LIST_KEYS.iter().any(|key| top.contains_key(*key))
                    && let Ok(rel) = path.strip_prefix(repo)
                {
                    out.insert(rel.to_string_lossy().replace('\\', "/"));
                }
            }
        }
    }
    out.into_iter().collect()
}

fn lists_of(row: &Map<String, Value>) -> Result<BTreeMap<String, String>, String> {
    let id = row.get("id").and_then(Value::as_str).unwrap_or("?");
    row.get("lists")
        .and_then(Value::as_object)
        .ok_or_else(|| format!("{id}: a row with a spec needs `lists`"))?
        .iter()
        .map(|(k, v)| {
            v.as_str()
                .map(|p| (k.clone(), p.to_owned()))
                .ok_or_else(|| format!("{id}: list {k} is not a JSON pointer string"))
        })
        .collect()
}

/// Every surface must describe itself to a peer of another build (version,
/// min_version, capabilities, digest; hq RFD versioned-method-registry). A row
/// with `served_by: null` is a problem unless the top-level `describe_pending`
/// map names it with a reason, and a pending entry whose row now has a
/// `served_by` is a problem too (remove it), so the list only shrinks.
pub fn describe_problems(registry: &Value) -> Vec<String> {
    let mut problems = Vec::new();
    let pending = registry.get("describe_pending").and_then(Value::as_object);
    let rows = registry.get("surfaces").and_then(Value::as_array).into_iter().flatten();
    let mut seen = BTreeSet::new();
    for row in rows {
        let id = row.get("id").and_then(Value::as_str).unwrap_or("");
        seen.insert(id.to_owned());
        let served = row.get("served_by").and_then(Value::as_str).is_some_and(|s| !s.is_empty());
        let reason = pending.and_then(|p| p.get(id)).and_then(Value::as_str);
        match (served, reason) {
            (false, None | Some("")) => problems.push(format!(
                "{id}: no `describe` method (`served_by` is null): serve one that returns version, min_version and capabilities, or name it in `describe_pending` with why"
            )),
            (true, Some(_)) => problems.push(format!(
                "{id}: `served_by` is set, so remove it from `describe_pending`"
            )),
            _ => {}
        }
    }
    for id in pending.into_iter().flat_map(|p| p.keys()) {
        if !seen.contains(id) {
            problems.push(format!("describe_pending names {id:?}, which has no surface row"));
        }
    }
    problems
}

/// Every problem with `registry` against the specs under `repo`; empty when
/// clean. With `write`, rewrites counts and digests in `registry` instead of
/// reporting their drift (structural problems are still reported).
pub fn check(registry: &mut Value, repo: &Path, write: bool) -> Vec<String> {
    let mut problems = describe_problems(registry);
    let mut named = BTreeSet::new();
    if let Some(not_api) = registry.get("not_api").and_then(Value::as_object) {
        named.extend(not_api.keys().cloned());
    }
    let Some(rows) = registry.get_mut("surfaces").and_then(Value::as_array_mut) else {
        return vec!["api-registry.json has no `surfaces` array".into()];
    };
    let mut ids = BTreeSet::new();
    for row in rows.iter_mut() {
        let Some(row) = row.as_object_mut() else {
            problems.push("a surface row is not an object".into());
            continue;
        };
        let id = row.get("id").and_then(Value::as_str).unwrap_or("").to_owned();
        if id.is_empty() || !ids.insert(id.clone()) {
            problems.push(format!("surface id {id:?} is empty or repeated"));
        }
        for key in ["daemon", "transport"] {
            if row.get(key).and_then(Value::as_str).is_none_or(str::is_empty) {
                problems.push(format!("{id}: `{key}` is required"));
            }
        }
        if !row.contains_key("served_by") {
            problems.push(format!(
                "{id}: `served_by` is required (the method that describes it over its own socket, or null)"
            ));
        }
        let Some(spec) = row.get("spec").and_then(Value::as_str).map(str::to_owned) else {
            if row.get("gap").and_then(Value::as_str).is_none_or(str::is_empty) {
                problems.push(format!("{id}: a row with `spec: null` must say why in `gap`"));
            }
            continue;
        };
        named.insert(spec.clone());
        let parsed =
            std::fs::read(repo.join(&spec)).map_err(|e| format!("{id}: {spec}: {e}")).and_then(
                |b| serde_json::from_slice::<Value>(&b).map_err(|e| format!("{id}: {spec}: {e}")),
            );
        let measured = parsed.and_then(|value| {
            let lists = lists_of(row)?;
            measure(&value, &lists).map_err(|e| format!("{id}: {e}"))
        });
        let (counts, digest) = match measured {
            Ok(m) => m,
            Err(e) => {
                problems.push(e);
                continue;
            }
        };
        let counts = json!(counts);
        if write {
            row.insert("counts".into(), counts);
            row.insert("digest".into(), json!(digest));
            continue;
        }
        if row.get("counts") != Some(&counts) {
            problems.push(format!(
                "{id}: {spec} now has {counts}, the registry says {}",
                row.get("counts").unwrap_or(&Value::Null)
            ));
        }
        if row.get("digest").and_then(Value::as_str) != Some(digest.as_str()) {
            problems.push(format!(
                "{id}: {spec}'s method names changed (digest {digest}, the registry says {})",
                row.get("digest").unwrap_or(&Value::Null)
            ));
        }
    }
    for spec in scan(repo) {
        if !named.contains(&spec) {
            problems.push(format!(
                "{spec} lists methods but no surface row names it: add a row (or a `not_api` entry saying why it is not served)"
            ));
        }
    }
    problems
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lists(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
        pairs.iter().map(|(k, v)| ((*k).into(), (*v).into())).collect()
    }

    #[test]
    fn object_and_array_lists_give_the_same_sorted_names() {
        let object = json!({"b": {}, "a": {}});
        let array = json!([{"name": "b"}, {"method": "a"}]);
        assert_eq!(names(&object).unwrap(), vec!["a", "b"]);
        assert_eq!(names(&array).unwrap(), vec!["a", "b"]);
        assert!(names(&json!([{"x": 1}])).is_err());
    }

    #[test]
    fn digest_moves_on_add_remove_and_rename_not_on_order() {
        let l = lists(&[("methods", "/methods")]);
        let base = measure(&json!({"methods": [{"name": "a"}, {"name": "b"}]}), &l).unwrap();
        let reordered = measure(&json!({"methods": [{"name": "b"}, {"name": "a"}]}), &l).unwrap();
        let renamed = measure(&json!({"methods": [{"name": "a"}, {"name": "c"}]}), &l).unwrap();
        let added = measure(&json!({"methods": [{"name": "a"}, {"name": "b"}, {"name": "c"}]}), &l)
            .unwrap();
        assert_eq!(base, reordered);
        assert_ne!(base.1, renamed.1);
        assert_eq!(base.0, renamed.0, "a rename keeps the count; only the digest catches it");
        assert_ne!(base.1, added.1);
        assert_eq!(added.0["methods"], 3);
    }

    #[test]
    fn the_list_name_is_part_of_the_digest() {
        let spec = json!({"commands": {"a": {}}, "events": {"a": {}}});
        let commands = measure(&spec, &lists(&[("commands", "/commands")])).unwrap();
        let events = measure(&spec, &lists(&[("events", "/events")])).unwrap();
        assert_ne!(commands.1, events.1);
    }

    #[test]
    fn a_surface_without_describe_fails_unless_pending_and_pending_only_shrinks() {
        let rows = |served: Value| json!({"surfaces": [{"id": "a", "served_by": served}]});
        assert!(describe_problems(&rows(json!("a.describe"))).is_empty());
        let missing = describe_problems(&rows(Value::Null));
        assert!(missing.len() == 1 && missing[0].contains("no `describe` method"), "{missing:?}");
        let mut pending = rows(Value::Null);
        pending["describe_pending"] = json!({"a": "not built yet"});
        assert!(describe_problems(&pending).is_empty());
        let mut stale = rows(json!("a.describe"));
        stale["describe_pending"] = json!({"a": "not built yet"});
        assert!(describe_problems(&stale)[0].contains("remove it"));
        let mut orphan = rows(json!("a.describe"));
        orphan["describe_pending"] = json!({"b": "gone"});
        assert!(describe_problems(&orphan)[0].contains("no surface row"));
    }

    #[test]
    fn the_committed_registry_has_describe_on_every_surface() {
        let registry: Value =
            serde_json::from_str(include_str!("../../../spec/api-registry.json")).unwrap();
        assert_eq!(describe_problems(&registry), Vec::<String>::new());
    }

    #[test]
    fn a_missing_pointer_is_an_error() {
        assert!(measure(&json!({}), &lists(&[("methods", "/methods")])).is_err());
    }
}
