//! The Rust catalog is the Swift catalog it replaces, field for field.
//!
//! - `plans/cmux-next/action-catalog.json` is every field of every Swift descriptor as the app
//!   resolved it (`ActionCatalogDumpTests`, run on a fleet Mac), plus the key binding defaults,
//!   palette tables, categories and menu folders. The English catalog JSON must equal it.
//! - `plans/cmux-next/action-surfaces.json` is what `action.list`, the CLI and the docs read:
//!   each action's CLI name, surfaces, menu, title and its key, shortcut, chord, palette
//!   suggestion rank and arguments must match.
//! - Every translation must equal the app's string catalogs (`CmuxNextActions/*.xcstrings`),
//!   in every language.
//!
//! The app reads this crate since step B, so the export is written from it; the string
//! catalogs still hold the same translations until the Swift string tables are trimmed.

use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

fn repo() -> PathBuf {
    // affected-reads: plans/cmux-next/action-catalog.json plans/cmux-next/action-surfaces.json Packages/macOS/CmuxNext/Sources cmux-tui/crates/cmux-action-catalog
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

/// The markers for what this crate has and the pinned app FFI does not yet (step A of an app FFI
/// change, docs/ci/app-ffi-release.md), one file per entry under `tests/awaiting-repin/`. Adding
/// an entry is creating its file and the re-pin deletes it, so two pull requests that mark or
/// clear different ids never touch the same path and never conflict here (they did in a shared
/// Rust list: one side clearing ids the re-pin landed while another added ids next to them).
/// Leo, 2026-11-15: "conflicts/falling behind branch idk i feel like there should be better
/// solutions to this".
///
/// - `actions/<id>`: an action the exports do not have yet; both leave its row out.
/// - `shortcut/<id>`: a default shortcut the exports do not show yet (they may show none).
/// - `shortcut-removal/<id>`: a default shortcut this crate dropped that the exports still show.
/// - `fields/<id>`: fields of an existing action this crate changed, one JSON pointer into the
///   action's catalog row per line (`/surfacePlan/palette`); the dump keeps the old value of each.
/// - `aliases/<id>`: palette aliases of an existing action this crate changed; the dump's (or none)
///   stand for them until the re-pin.
/// - `family/<family>/<id>`: a palette family member the dump does not have yet.
/// - `members/<name>`: a top-level catalog member the dump does not have yet.
/// - `tier/<list>/<id>`: an id the crate added to the palette tier list `daily` or `niche`.
/// - `removal/<id>`: an action this crate removed that the exports still have; both leave its
///   row out of the exports' side.
/// - `bindings/<list>`: binding fields of `key_binding_defaults.<list>` this crate changed, one JSON
///   pointer into the list per line (`/2/when_text`), or `/` for the whole list when rows were
///   added or removed; the dump keeps the old value of each.
///
/// Text after a `#` is a note (which pull request, why). Only `fields/` reads its lines; the
/// other files may be empty. Each marker fails once the export has what it waits for, naming the
/// file to delete.
const MARKERS: &str = "cmux-tui/crates/cmux-action-catalog/tests/awaiting-repin";

/// The repo-relative path of `list`'s marker for `id`, as a failure names it.
fn marker(list: &str, id: &str) -> String {
    format!("{MARKERS}/{list}/{id}")
}

/// Each marker file in `list` (a directory under [`MARKERS`]) as its name and its lines without
/// notes or blanks, sorted by name. A missing directory is an empty list.
fn marker_files(list: &str) -> Vec<(String, Vec<String>)> {
    let dir = repo().join(MARKERS).join(list);
    let entries = match std::fs::read_dir(&dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Vec::new(),
        Err(e) => panic!("{}: {e}", dir.display()),
    };
    let mut files: Vec<_> = entries
        .map(|entry| entry.unwrap_or_else(|e| panic!("{}: {e}", dir.display())))
        .filter(|entry| !entry.file_name().to_string_lossy().starts_with('.'))
        .map(|entry| {
            let name = entry.file_name().into_string().expect("a UTF-8 marker name");
            let path = entry.path();
            assert!(path.is_file(), "{MARKERS}/{list}/{name}: a marker is a file named by its id");
            let text = std::fs::read_to_string(&path)
                .unwrap_or_else(|e| panic!("{}: {e}", path.display()));
            let lines = text
                .lines()
                .map(|line| line.split('#').next().unwrap_or("").trim())
                .filter(|line| !line.is_empty())
                .map(str::to_owned)
                .collect();
            (name, lines)
        })
        .collect();
    files.sort();
    files
}

thread_local! {
    /// What [`settled`] found in this test (each test runs on its own thread).
    static SETTLED: std::cell::RefCell<Vec<String>> = const { std::cell::RefCell::new(Vec::new()) };
}

/// Notes a marker line the exports no longer need. The test goes on, so its failure names every one: when it stopped at
/// the first, a base red showed two of nine stale files (2026-12-26).
fn settled(is_settled: bool, what: impl FnOnce() -> String) {
    if is_settled {
        SETTLED.with_borrow_mut(|all| all.push(what()));
    }
}

/// Fails with everything [`settled`] noted in this test.
fn assert_no_settled_marker() {
    let all = SETTLED.take();
    assert!(all.is_empty(), "{} settled re-pin marker line(s):\n{}", all.len(), all.join("\n"));
}

/// The ids `list` marks (the marker files' names).
fn marked(list: &str) -> Vec<String> {
    marker_files(list).into_iter().map(|(id, _)| id).collect()
}

fn listed(ids: &[String], id: &str) -> bool {
    ids.iter().any(|i| i == id)
}

/// Actions this crate has and the pinned app FFI does not yet: `awaiting-repin/actions/<id>`. The
/// exports are written from the pinned catalog, so they gain these rows with the re-pin, which
/// deletes the markers.
static AWAITING_REPIN: LazyLock<Vec<String>> = LazyLock::new(|| marked("actions"));

/// Each id on [`AWAITING_REPIN`] is a catalog action that `export` (one of the exports' action
/// lists) does not have yet, and every other catalog action is in `export`: a missing one names
/// the marker to create, a landed one the marker to delete.
fn check_awaiting_repin(export: &[Value], file: &str) {
    for id in AWAITING_REPIN.iter() {
        let path = marker("actions", id);
        assert!(
            cmux_action_catalog::find(id).is_some(),
            "{id} is awaiting the re-pin but not an action: delete {path}"
        );
        settled(export.iter().any(|row| row["id"] == *id), || {
            format!("{file} has {id}: the re-pin landed, so delete {path}")
        });
    }
    let missing: Vec<_> = cmux_action_catalog::actions()
        .filter(|a| !listed(&AWAITING_REPIN, a.id) && !export.iter().any(|row| row["id"] == a.id))
        .map(|a| marker("actions", a.id))
        .collect();
    assert!(
        missing.is_empty(),
        "{file} does not have these actions. A new action the pinned app FFI does not have yet \
         (step A, docs/ci/app-ffi-release.md) waits for the re-pin: create each file (empty, or a \
         `# why` note): {missing:?}"
    );
}

/// Actions this crate removed and the pinned app FFI still has: `awaiting-repin/removal/<id>`. The
/// exports are written from the pinned catalog, so they keep these rows until the re-pin, which
/// deletes the markers.
static REMOVAL_AWAITING_REPIN: LazyLock<Vec<String>> = LazyLock::new(|| marked("removal"));

/// `export` (one of the exports' action lists) without the rows on [`REMOVAL_AWAITING_REPIN`]:
/// each must be gone from this crate and still in `export`, else its marker is stale.
fn without_removed(export: &[Value], file: &str) -> Vec<Value> {
    for id in REMOVAL_AWAITING_REPIN.iter() {
        let path = marker("removal", id);
        assert!(
            cmux_action_catalog::find(id).is_none(),
            "{id} awaits its removal by the re-pin but is still an action: delete {path}"
        );
        settled(!export.iter().any(|row| row["id"] == *id), || {
            format!("{file} no longer has {id}: the re-pin landed, so delete {path}")
        });
    }
    export
        .iter()
        .filter(|row| !row["id"].as_str().is_some_and(|id| listed(&REMOVAL_AWAITING_REPIN, id)))
        .cloned()
        .collect()
}

/// Actions whose default shortcut this crate has and the pinned app FFI does not yet:
/// `awaiting-repin/shortcut/<id>`. The exports are written from the pinned catalog, so until the
/// re-pin they show no shortcut for these rows. An export may show either no shortcut or this
/// crate's; any other value still fails. Delete the marker once both exports carry its shortcut.
static SHORTCUT_AWAITING_REPIN: LazyLock<Vec<String>> = LazyLock::new(|| marked("shortcut"));

/// Whether `id`'s exported shortcut may be `null` while the crate has one (see
/// [`SHORTCUT_AWAITING_REPIN`]).
fn shortcut_awaits_repin(id: &str, exported: &Value) -> bool {
    if !listed(&SHORTCUT_AWAITING_REPIN, id) {
        return false;
    }
    let path = marker("shortcut", id);
    let action = cmux_action_catalog::find(id).unwrap_or_else(|| {
        panic!("{id} is awaiting a shortcut re-pin but not an action: delete {path}")
    });
    assert!(
        action.default_shortcut.is_some(),
        "{id} is awaiting a shortcut re-pin but has no default shortcut: delete {path}"
    );
    exported.is_null()
}

/// Actions whose default shortcut this crate dropped and the pinned app FFI still has:
/// `awaiting-repin/shortcut-removal/<id>`. Until the re-pin the exports still show the old
/// shortcut. Leo, 2026-11-15, on Toggle Terminal and Chat: "idk if the terminal gui should even
/// get a hotkey by default".
static SHORTCUT_REMOVAL_AWAITING_REPIN: LazyLock<Vec<String>> =
    LazyLock::new(|| marked("shortcut-removal"));

/// Whether `id`'s exported shortcut may still be the pinned app's while the crate has none.
fn shortcut_removal_awaits_repin(id: &str, crate_shortcut: &Value) -> bool {
    listed(&SHORTCUT_REMOVAL_AWAITING_REPIN, id) && crate_shortcut.is_null()
}

/// Fields of an existing action that this crate has changed and the pinned app FFI does not have
/// yet, as JSON pointers into the action's catalog row, one per line of
/// `awaiting-repin/fields/<id>`. Until the re-pin the dump keeps the old value of each; every
/// other field of the row is still compared. A listed field the dump already shows as this crate
/// has it fails: the re-pin landed, so delete the marker.
static FIELDS_AWAITING_REPIN: LazyLock<Vec<(String, Vec<String>)>> = LazyLock::new(|| {
    let files = marker_files("fields");
    for (id, fields) in &files {
        assert!(
            !fields.is_empty(),
            "{} lists no field: put one JSON pointer per line, or delete it",
            marker("fields", id)
        );
    }
    files
});

/// Gives `rust`'s rows the dump's value of each field on [`FIELDS_AWAITING_REPIN`], after
/// checking that the two still differ there.
fn awaiting_field_repin(rust: &mut Value, swift: &Value) {
    for (id, fields) in FIELDS_AWAITING_REPIN.iter() {
        let path = marker("fields", id);
        let dumped = swift["actions"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|a| a["id"] == *id)
            .unwrap_or_else(|| {
                panic!("{id} is awaiting a field re-pin but not in the dump ({path})")
            });
        let action = rust["actions"]
            .as_array_mut()
            .into_iter()
            .flatten()
            .find(|a| a["id"] == *id)
            .unwrap_or_else(|| {
                panic!("{id} is awaiting a field re-pin but not an action: delete {path}")
            });
        for field in fields {
            let old = dumped.pointer(field).cloned().unwrap_or(Value::Null);
            let new = action
                .pointer_mut(field)
                .unwrap_or_else(|| panic!("{id}{field}: no such field (line {field} of {path})"));
            settled(*new == old, || {
                format!(
                    "action-catalog.json has {id}{field} as the crate does: the re-pin landed, so take {field} out of {path} (delete the file when it is the last)"
                )
            });
            *new = old;
        }
    }
}

/// Binding fields of a `key_binding_defaults` list that this crate changed and the pinned app FFI
/// does not have yet, as JSON pointers into the list, one per line of
/// `awaiting-repin/bindings/<list>` (`/2/when_text`; `/` is the whole list). Until the re-pin the dump keeps the old value
/// of each; a listed field the dump already shows as this crate has it fails: the re-pin landed,
/// so delete the marker.
fn awaiting_bindings_repin(rust: &mut Value, swift: &Value) {
    for (list, fields) in marker_files("bindings") {
        let path = marker("bindings", &list);
        assert!(
            !fields.is_empty(),
            "{path} lists no field: put one JSON pointer per line, or delete it"
        );
        for field in fields {
            // `/` is the whole list: rows this crate added or removed.
            let pointer = match field.as_str() {
                "/" => format!("/key_binding_defaults/{list}"),
                field => format!("/key_binding_defaults/{list}{field}"),
            };
            let old = swift.pointer(&pointer).cloned().unwrap_or(Value::Null);
            let new = rust
                .pointer_mut(&pointer)
                .unwrap_or_else(|| panic!("{pointer}: no such field (line {field} of {path})"));
            settled(*new == old, || {
                format!(
                    "action-catalog.json has {pointer} as the crate does: the re-pin landed, so take {field} out of {path} (delete the file when it is the last)"
                )
            });
            *new = old;
        }
    }
}

/// Whether `id`'s exported arguments may still be the pinned app's (see
/// [`FIELDS_AWAITING_REPIN`]).
fn arguments_await_repin(id: &str) -> bool {
    field_awaits_repin(id, "/arguments")
}

/// Whether `id`'s FIELD is on [`FIELDS_AWAITING_REPIN`].
fn field_awaits_repin(id: &str, field: &str) -> bool {
    FIELDS_AWAITING_REPIN.iter().any(|(i, fields)| i == id && listed(fields, field))
}

fn read_json(path: &Path) -> Value {
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

/// The first difference between two values, as a path and both sides.
fn first_difference(path: &str, a: &Value, b: &Value) -> Option<String> {
    match (a, b) {
        (Value::Object(x), Value::Object(y)) => {
            for key in x.keys().chain(y.keys()) {
                let (l, r) =
                    (x.get(key).unwrap_or(&Value::Null), y.get(key).unwrap_or(&Value::Null));
                if x.contains_key(key) != y.contains_key(key) {
                    return Some(format!(
                        "{path}.{key}: present on one side only (rust {l}, swift {r})"
                    ));
                }
                if let Some(d) = first_difference(&format!("{path}.{key}"), l, r) {
                    return Some(d);
                }
            }
            None
        }
        (Value::Array(x), Value::Array(y)) => {
            if x.len() != y.len() {
                return Some(format!("{path}: {} items in rust, {} in swift", x.len(), y.len()));
            }
            x.iter().zip(y).enumerate().find_map(|(i, (l, r))| {
                let label = l
                    .get("id")
                    .and_then(Value::as_str)
                    .map_or_else(|| i.to_string(), str::to_owned);
                first_difference(&format!("{path}[{label}]"), l, r)
            })
        }
        _ => (a != b).then(|| format!("{path}: rust {a}, swift {b}")),
    }
}

/// The keys of one object, or none for anything else.
fn keys(value: &Value) -> std::collections::BTreeSet<&str> {
    value.as_object().map(|o| o.keys().map(String::as_str).collect()).unwrap_or_default()
}

/// The commit that first wrote `"key" :` (the Swift encoder's spacing) into the dump, the way to
/// find the pull request that put a key on every action; or the command that finds it when git
/// can't. A shallow clone (CI's, a fleet step's) can't: its oldest commit is not the one that added
/// the key, and `-S` also matches a commit that removed some.
fn commit_that_added(key: &str) -> String {
    let pattern = format!("\"{key}\" :");
    let command = format!(
        "git log -S'{pattern}' --reverse --format='%h %s' -- plans/cmux-next/action-catalog.json"
    );
    let shallow = std::process::Command::new("git")
        .current_dir(repo())
        .args(["rev-parse", "--is-shallow-repository"])
        .output()
        .ok()
        .is_none_or(|out| !out.status.success() || out.stdout.starts_with(b"true"));
    let found = if shallow {
        None
    } else {
        std::process::Command::new("git")
            .current_dir(repo())
            .args(["log", "-S", &pattern, "--reverse", "--format=%h %s", "--"])
            .arg("plans/cmux-next/action-catalog.json")
            .output()
            .ok()
            .filter(|out| out.status.success())
            .and_then(|out| String::from_utf8(out.stdout).ok())
            .and_then(|text| text.lines().next().map(str::to_owned))
    };
    found.map_or_else(|| format!("find it with `{command}`"), |line| format!("first in {line}"))
}

/// Every action and argument whose key set differs between the Rust catalog and the dump, all at
/// once and grouped by key, so a hand-added action that misses a key every other action has
/// (`hint` from #38223, `isAskedInPalette` from #39727: #39108 and #41055 fixed it twice) names
/// the key, every action that misses it and the commit that put it on the others.
fn key_shape_differences(rust: &Value, swift: &Value) -> Vec<String> {
    use std::collections::BTreeMap;
    let by_id = |catalog: &Value| -> BTreeMap<String, Value> {
        catalog["actions"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|a| Some((a.get("id")?.as_str()?.to_owned(), a.clone())))
            .collect()
    };
    let (rust_actions, swift_actions) = (by_id(rust), by_id(swift));
    let mut lines = Vec::new();
    let only = |from: &BTreeMap<String, Value>, other: &BTreeMap<String, Value>| -> Vec<String> {
        from.keys().filter(|id| !other.contains_key(*id)).cloned().collect()
    };
    for (side, ids) in [
        ("in the Rust catalog only", only(&rust_actions, &swift_actions)),
        ("in the dump only", only(&swift_actions, &rust_actions)),
    ] {
        if !ids.is_empty() {
            lines.push(format!("{} actions {side}: {}", ids.len(), ids.join(", ")));
        }
    }
    // (scope, key, side the key is on) -> the actions (or action.argument) without it on the other.
    let mut missing: BTreeMap<(&str, String, &str), Vec<String>> = BTreeMap::new();
    let mut compare = |scope: &'static str, label: String, r: &Value, s: &Value| {
        let (rk, sk) = (keys(r), keys(s));
        for key in rk.difference(&sk) {
            missing.entry((scope, (*key).to_owned(), "rust")).or_default().push(label.clone());
        }
        for key in sk.difference(&rk) {
            missing.entry((scope, (*key).to_owned(), "dump")).or_default().push(label.clone());
        }
    };
    for (id, r) in &rust_actions {
        let Some(s) = swift_actions.get(id) else { continue };
        compare("action", id.clone(), r, s);
        let arguments = |a: &Value| -> BTreeMap<String, Value> {
            a["arguments"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|g| Some((g.get("name")?.as_str()?.to_owned(), g.clone())))
                .collect()
        };
        let swift_arguments = arguments(s);
        for (name, ra) in arguments(r) {
            if let Some(sa) = swift_arguments.get(&name) {
                compare("argument", format!("{id}.{name}"), &ra, sa);
            }
        }
    }
    for ((scope, key, side), labels) in missing {
        let what = if side == "rust" {
            format!(
                "the Rust catalog writes `{key}` on every {scope}; the dump lacks it on {}: {}. \
                 Add it with the Rust value ({})",
                labels.len(),
                labels.join(", "),
                commit_that_added(&key),
            )
        } else {
            format!(
                "the dump has `{key}` on {} {scope}s the Rust catalog writes without it: {}",
                labels.len(),
                labels.join(", "),
            )
        };
        lines.push(what);
    }
    lines
}

#[test]
fn english_catalog_equals_the_swift_dump() {
    let mut swift = read_json(&repo().join("plans/cmux-next/action-catalog.json"));
    // `removal/<id>`: actions this crate removed that the pinned app FFI, and so the dump, still has.
    let kept = without_removed(
        swift["actions"].as_array().map_or(&[], Vec::as_slice),
        "action-catalog.json",
    );
    swift["actions"] = Value::Array(kept);
    // Their palette tier and alias rows stay in the dump with them until the re-pin.
    for tier in ["daily", "niche"] {
        if let Some(list) = swift["palette"][tier].as_array_mut() {
            list.retain(|id| !id.as_str().is_some_and(|id| listed(&REMOVAL_AWAITING_REPIN, id)));
        }
    }
    if let Some(aliases) = swift["palette"]["aliases"].as_object_mut() {
        aliases.retain(|id, _| !listed(&REMOVAL_AWAITING_REPIN, id));
    }
    if let Some(families) = swift["palette"]["families"].as_array_mut() {
        for family in families {
            if let Some(members) = family["members"].as_array_mut() {
                members.retain(|id| {
                    !id.as_str().is_some_and(|id| listed(&REMOVAL_AWAITING_REPIN, id))
                });
            }
        }
    }
    // The Swift dump reflects each binding's parsed `when` clause too; the catalog keeps its text.
    if let Some(defaults) = swift.get_mut("key_binding_defaults").and_then(Value::as_object_mut) {
        for list in defaults.values_mut() {
            for entry in list.as_array_mut().into_iter().flatten() {
                if let Some(entry) = entry.as_object_mut() {
                    entry.remove("when");
                }
            }
        }
    }
    // Swift's `ActionEnumCase` also has `subtitle` and `symbol`: run-time list data (a team
    // row's kind and plan, from the cloud team rows) that the app's decoder never reads from
    // the catalog. The dump reflects them as null; only a null is dropped, so a case that
    // carries one still differs. A case without them is not a Swift dump's (a hand-written
    // row): it fails here, not in the app's ActionCatalogDumpTests after the re-pin.
    let mut missing = Vec::new();
    let arguments = swift
        .get_mut("actions")
        .and_then(Value::as_array_mut)
        .into_iter()
        .flatten()
        .filter_map(|action| action.get_mut("arguments").and_then(Value::as_array_mut))
        .flatten()
        .filter_map(Value::as_object_mut);
    for argument in arguments {
        for (key, value) in argument.iter_mut() {
            let cases = match key.as_str() {
                "kind" => value.get_mut("enumeration"),
                "suggestions" => value.get_mut("pinned"),
                _ => None,
            };
            for case in cases.and_then(Value::as_array_mut).into_iter().flatten() {
                if let Some(case) = case.as_object_mut() {
                    for field in ["subtitle", "symbol"] {
                        match case.get(field) {
                            Some(Value::Null) => {
                                case.remove(field);
                            }
                            Some(_) => {}
                            None => missing
                                .push(format!("{key} case {:?} has no {field}", case.get("value"))),
                        }
                    }
                }
            }
        }
    }
    assert!(
        missing.is_empty(),
        "enum cases the Swift dump writes with null subtitle and symbol: {missing:?}"
    );
    // A set in Swift: compare it in one order.
    let sort = |v: &mut Value| {
        if let Some(keys) = v["key_binding_defaults"]["text_input_keys"].as_array_mut() {
            keys.sort_by_key(|k| {
                (k["key"].as_str().unwrap_or("").to_owned(), k["modifiers"].to_string())
            });
        }
    };
    sort(&mut swift);
    let mut rust = cmux_action_catalog::json::catalog_value(0);
    sort(&mut rust);
    let object = rust.as_object_mut().expect("an object");
    object.remove("locale");
    // The dump is a Debug build's, which has every Debug-only entry; the list of them is new.
    object.remove("debug_build_only");
    // `members/<name>`: a top-level catalog member this crate added that the pinned app FFI,
    // and so the dump, does not have yet.
    for member in marked("members") {
        settled(swift.get(&member).is_some(), || {
            format!(
                "action-catalog.json has {member}: the re-pin landed, so delete {}",
                marker("members", &member)
            )
        });
        object.remove(&member);
    }
    check_awaiting_repin(
        swift["actions"].as_array().map_or(&[], Vec::as_slice),
        "action-catalog.json",
    );
    if let Some(actions) = object.get_mut("actions").and_then(Value::as_array_mut) {
        actions
            .retain(|action| !action["id"].as_str().is_some_and(|id| listed(&AWAITING_REPIN, id)));
    }
    // An action the dump does not have yet has no palette aliases or tier entry there either:
    // they wait with its `actions/<id>` marker (#49740 and #49757 each added such rows).
    if let Some(aliases) = rust["palette"]["aliases"].as_object_mut() {
        aliases.retain(|id, _| !listed(&AWAITING_REPIN, id));
    }
    // `aliases/<id>`: palette aliases the crate changed on an action the pinned app has; the
    // dump's (or none) stand for them until the re-pin.
    for id in marked("aliases") {
        let old = swift["palette"]["aliases"].get(&id).cloned();
        let aliases = rust["palette"]["aliases"].as_object_mut().expect("palette aliases");
        settled(aliases.get(&id) == old.as_ref(), || {
            format!(
                "action-catalog.json has {id}'s palette aliases as the crate does: the re-pin landed, so delete {}",
                marker("aliases", &id)
            )
        });
        match old {
            Some(words) => aliases.insert(id, words),
            None => aliases.remove(&id),
        };
    }
    for tier in ["daily", "niche"] {
        if let Some(list) = rust["palette"][tier].as_array_mut() {
            list.retain(|id| !id.as_str().is_some_and(|id| listed(&AWAITING_REPIN, id)));
        }
    }
    awaiting_family_repin(&mut rust, &swift);
    awaiting_tier_repin(&mut rust, &swift);
    awaiting_field_repin(&mut rust, &swift);
    awaiting_bindings_repin(&mut rust, &swift);
    for action in rust["actions"].as_array_mut().into_iter().flatten() {
        let Some(id) = action["id"].as_str().map(str::to_owned) else {
            continue;
        };
        let dumped = swift["actions"].as_array().into_iter().flatten().find(|a| a["id"] == *id);
        if dumped.is_some_and(|d| shortcut_awaits_repin(&id, &d["defaultShortcut"])) {
            action["defaultShortcut"] = Value::Null;
        }
    }
    assert_no_settled_marker();
    // After every awaiting-repin adjustment, so a marked field is not named missing.
    let shape = key_shape_differences(&rust, &swift);
    assert!(
        shape.is_empty(),
        "the Rust catalog and the Swift dump disagree on which keys an action or argument has:\n- {}",
        shape.join("\n- ")
    );
    if let Some(difference) = first_difference("$", &rust, &swift) {
        panic!(
            "the Rust catalog differs from the Swift dump: {difference}. A change the pinned app \
             FFI does not have yet (step A, docs/ci/app-ffi-release.md) waits for the re-pin in a \
             marker under {MARKERS}/: an action's changed field is a JSON pointer line in \
             fields/<id>, changed palette aliases in aliases/<id>, a new shortcut is shortcut/<id>, a dropped one shortcut-removal/<id>, a \
             new palette family member family/<family>/<id>, a changed binding field in \
             bindings/<list>"
        );
    }
}

/// Palette family members the crate has and the pinned app's dump does not yet: the app reads
/// the crate through the pinned FFI, so its dump gains them only with the next re-pin. Each
/// leaves the Rust side here until then, and fails once the dump has it. One marker per member:
/// `awaiting-repin/family/<family>/<id>`.
static FAMILY_AWAITING_REPIN: LazyLock<Vec<(String, Vec<String>)>> = LazyLock::new(|| {
    let dir = repo().join(MARKERS).join("family");
    let families = match std::fs::read_dir(&dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Vec::new(),
        Err(e) => panic!("{}: {e}", dir.display()),
    };
    let mut families: Vec<_> = families
        .map(|entry| entry.unwrap_or_else(|e| panic!("{}: {e}", dir.display())))
        .filter(|entry| !entry.file_name().to_string_lossy().starts_with('.'))
        .map(|entry| {
            let family = entry.file_name().into_string().expect("a UTF-8 family name");
            assert!(
                entry.path().is_dir(),
                "{MARKERS}/family/{family}: a family is a directory of member markers"
            );
            let ids = marked(&format!("family/{family}"));
            (family, ids)
        })
        .collect();
    families.sort();
    families
});

fn awaiting_family_repin(rust: &mut Value, swift: &Value) {
    let members = |catalog: &Value, family: &str| {
        catalog["palette"]["families"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|f| f["id"] == family)
            .and_then(|f| f["members"].as_array())
            .cloned()
            .unwrap_or_default()
    };
    for (family, ids) in FAMILY_AWAITING_REPIN.iter() {
        for id in ids {
            settled(members(swift, family).iter().any(|m| m == id), || {
                format!(
                    "action-catalog.json's {family} family has {id}: the re-pin landed, so delete {}",
                    marker(&format!("family/{family}"), id)
                )
            });
        }
        let families = rust["palette"]["families"].as_array_mut().into_iter().flatten();
        for f in families.filter(|f| f["id"] == *family) {
            if let Some(list) = f["members"].as_array_mut() {
                list.retain(|m| !m.as_str().is_some_and(|m| listed(ids, m)));
            }
        }
        // A member's row derives its family and its tier (a family member is niche) from the
        // list: those two take the dump's values, every other field is still compared.
        let dump = |id: &str| {
            swift["actions"].as_array().into_iter().flatten().find(|a| a["id"] == id).cloned()
        };
        let actions = rust["actions"].as_array_mut().into_iter().flatten();
        for action in actions.filter(|a| a["id"].as_str().is_some_and(|id| listed(ids, id))) {
            let Some(dumped) = action["id"].as_str().and_then(dump) else {
                continue;
            };
            for field in ["palette_family", "palette_tier"] {
                action["computed"][field] = dumped["computed"][field].clone();
            }
        }
    }
}

/// Ids the crate added to a palette tier list (`palette.daily`, `palette.niche`) that the pinned
/// app's dump does not have yet. One marker per id: `awaiting-repin/tier/<list>/<id>`. Each
/// leaves the Rust list here until the re-pin, with the dump's `computed.palette_tier` on the
/// action's row (the list is what derives it), and fails once the dump's list has it.
static TIER_AWAITING_REPIN: LazyLock<Vec<(String, Vec<String>)>> = LazyLock::new(|| {
    ["daily", "niche"]
        .into_iter()
        .map(|list| (list.to_owned(), marked(&format!("tier/{list}"))))
        .filter(|(_, ids)| !ids.is_empty())
        .collect()
});

fn awaiting_tier_repin(rust: &mut Value, swift: &Value) {
    for (list, ids) in TIER_AWAITING_REPIN.iter() {
        for id in ids {
            settled(
                swift["palette"][list.as_str()].as_array().into_iter().flatten().any(|m| m == id),
                || {
                    format!(
                        "action-catalog.json's palette.{list} has {id}: the re-pin landed, so delete {}",
                        marker(&format!("tier/{list}"), id)
                    )
                },
            );
            assert!(
                rust["palette"][list.as_str()].as_array().into_iter().flatten().any(|m| m == id),
                "{id} is awaiting a palette.{list} re-pin but the crate's list does not have it: delete {}",
                marker(&format!("tier/{list}"), id)
            );
        }
        if let Some(members) = rust["palette"][list.as_str()].as_array_mut() {
            members.retain(|m| !m.as_str().is_some_and(|m| listed(ids, m)));
        }
        let dump = |id: &str| {
            swift["actions"].as_array().into_iter().flatten().find(|a| a["id"] == id).cloned()
        };
        let actions = rust["actions"].as_array_mut().into_iter().flatten();
        for action in actions.filter(|a| a["id"].as_str().is_some_and(|id| listed(ids, id))) {
            let Some(dumped) = action["id"].as_str().and_then(dump) else {
                continue;
            };
            action["computed"]["palette_tier"] = dumped["computed"]["palette_tier"].clone();
        }
    }
}

#[test]
fn action_list_export_matches() {
    let export = read_json(&repo().join("plans/cmux-next/action-surfaces.json"));
    let rows =
        without_removed(export["actions"].as_array().expect("actions"), "action-surfaces.json");
    let rows = rows.as_slice();
    check_awaiting_repin(rows, "action-surfaces.json");
    let rust: Vec<_> =
        cmux_action_catalog::actions().filter(|a| !listed(&AWAITING_REPIN, a.id)).collect();
    assert_eq!(rows.len(), rust.len(), "action count");
    for (row, action) in rows.iter().zip(&rust) {
        let id = action.id;
        assert_eq!(row["id"], id);
        // A CLI name awaiting the re-pin keeps the pinned app's name in this export too.
        if !field_awaits_repin(id, "/cliName") {
            assert_eq!(row["cli_name"], action.cli_name, "{id}");
        }
        if field_awaits_repin(id, "/surfacePlan/palette") {
            settled(row["palette"] == action.surface_plan.palette.wire(), || {
                format!(
                    "action-surfaces.json has {id}'s palette decision: the re-pin landed, so take /surfacePlan/palette out of {} (delete the file when it is the last)",
                    marker("fields", id)
                )
            });
        } else {
            assert_eq!(row["palette"], action.surface_plan.palette.wire(), "{id}");
        }
        // A CLI decision awaiting the re-pin keeps the pinned app's decision in this export too.
        let cli = action.surface_plan.cli.map_or("undeclared", |d| d.wire());
        if field_awaits_repin(id, "/surfacePlan/cli") {
            settled(row["cli"] == cli, || {
                format!(
                    "action-surfaces.json has {id}'s CLI decision: the re-pin landed, so take /surfacePlan/cli out of {} (delete the file when it is the last)",
                    marker("fields", id)
                )
            });
        } else {
            assert_eq!(row["cli"], cli, "{id}");
        }
        // A context-menu change awaiting the re-pin keeps the pinned app's decision in this
        // export too; the decision follows the exemption as well as the menus.
        if !field_awaits_repin(id, "/surfacePlan/contextMenus")
            && !field_awaits_repin(id, "/surfacePlan/contextMenuExemption")
        {
            assert_eq!(
                row["context_menu"],
                action.surface_plan.context_menu().map_or("undeclared", |d| d.wire()),
                "{id}"
            );
        }
        // MCP follows the CLI decision, so a CLI decision awaiting the re-pin holds it back too.
        if !field_awaits_repin(id, "/surfacePlan/cli") {
            assert_eq!(
                row["mcp"],
                action.surface_plan.mcp().map_or("undeclared", |d| d.wire()),
                "{id}"
            );
        }
        // A main menu placement awaiting the re-pin keeps the pinned app's menu here too; once
        // the export has the crate's menu, the marker's /mainMenu line is stale.
        if field_awaits_repin(id, "/mainMenu") {
            settled(row["main_menu"] == serde_json::json!(action.main_menu), || {
                format!(
                    "action-surfaces.json has {id}'s main menu: the re-pin landed, so take /mainMenu out of {} (delete the file when it is the last)",
                    marker("fields", id)
                )
            });
        } else {
            assert_eq!(row["main_menu"], serde_json::json!(action.main_menu), "{id}");
        }
        // A retitle awaiting the re-pin keeps the pinned app's title in this export.
        if field_awaits_repin(id, "/title") {
            settled(row["title"] == action.title.en, || {
                format!(
                    "action-surfaces.json has {id}'s new title: the re-pin landed, so take /title out of {}",
                    marker("fields", id)
                )
            });
        } else {
            assert_eq!(row["title"], action.title.en, "{id}");
        }
        // `title_key` is not compared: the export guesses it from the English
        // (`ActionTitleCatalog`), and two keys can share one (Recently Closed is
        // `action.history.closed`, not `action.recentlyClosed`). The catalog keeps the key the
        // app looks the title up by, read from a build that marked every lookup.
        let mut shortcut = action
            .default_shortcut
            .as_ref()
            .map_or(Value::Null, cmux_action_catalog::json::shortcut);
        if action.shortcut_family == Some("digits") && !shortcut.is_null() {
            shortcut["family"] = serde_json::json!("digits");
        }
        // A shortcut changed on an action the pinned app already has waits for the re-pin as a
        // /defaultShortcut line in fields/<id>; once the export has it, the line is stale.
        if field_awaits_repin(id, "/defaultShortcut") {
            settled(row["default_shortcut"] == shortcut, || {
                format!(
                    "action-surfaces.json has {id}'s shortcut: the re-pin landed, so take /defaultShortcut out of {}",
                    marker("fields", id)
                )
            });
        } else if !shortcut_awaits_repin(id, &row["default_shortcut"])
            && !shortcut_removal_awaits_repin(id, &shortcut)
        {
            assert_eq!(
                row["default_shortcut"],
                shortcut,
                "{id}: a shortcut the pinned app FFI does not have yet waits in {}, a dropped one in {}",
                marker("shortcut", id),
                marker("shortcut-removal", id)
            );
        }
        let chord = action.default_chord.map_or(Value::Null, |c| {
            serde_json::json!([
                cmux_action_catalog::json::shortcut(&c.first),
                cmux_action_catalog::json::shortcut(&c.second)
            ])
        });
        // A chord added to an action the pinned app already has waits for the re-pin like a
        // shortcut does; once the export has it, the marker's /defaultChord line is stale.
        if field_awaits_repin(id, "/defaultChord") {
            settled(row["default_chord"] == chord, || {
                format!(
                    "action-surfaces.json has {id}'s chord: the re-pin landed, so take /defaultChord out of {}",
                    marker("fields", id)
                )
            });
        } else {
            assert_eq!(row["default_chord"], chord, "{id}");
        }
        assert_eq!(
            row["palette_suggested"],
            serde_json::json!(action.palette_suggestion_rank()),
            "{id}"
        );
        let args = row["args"].as_array().expect("args");
        if arguments_await_repin(id) {
            let names: Vec<_> = args.iter().map(|a| a["name"].clone()).collect();
            let ours: Vec<_> = action.arguments.iter().map(|a| Value::from(a.name)).collect();
            settled(names == ours, || {
                format!(
                    "action-surfaces.json has {id}'s arguments: the re-pin landed, so take /arguments out of {} (delete the file when it is the last)",
                    marker("fields", id)
                )
            });
        } else {
            assert_eq!(args.len(), action.arguments.len(), "{id}");
            for (wire, argument) in args.iter().zip(action.arguments) {
                assert_eq!(wire["name"], argument.name, "{id}");
                assert_eq!(wire["required"], argument.required, "{id}.{}", argument.name);
            }
        }
        let section = &row["palette_section"];
        let category = cmux_action_catalog::category(action.category).expect("a category");
        // A moved category moves the palette section; until the re-pin the export has the old one.
        if field_awaits_repin(id, "/category") {
            settled(section["title_key"] == category.title.key, || {
                format!(
                    "action-surfaces.json has {id}'s palette section: the re-pin landed, so take /category out of {} (delete the file when it is the last)",
                    marker("fields", id)
                )
            });
        } else {
            assert_eq!(section["title_key"], category.title.key, "{id}");
            assert_eq!(section["order"], category.palette_section_order(), "{id}");
        }
    }
    assert_no_settled_marker();
}

/// Every translation the catalog carries is the app's, in every language.
#[test]
fn translations_equal_the_string_catalogs() {
    let dir = repo().join("Packages/macOS/CmuxNext/Sources/CmuxNextActions");
    let mut tables = std::collections::HashMap::new();
    let mut checked = 0;
    for (table, key, values) in cmux_action_catalog::strings::entries() {
        let catalog = tables
            .entry(table)
            .or_insert_with(|| read_json(&dir.join(format!("{table}.xcstrings"))));
        let entry = &catalog["strings"][key];
        assert!(!entry.is_null(), "{table}/{key} is not in {table}.xcstrings");
        for (index, locale) in cmux_action_catalog::LOCALES.iter().enumerate() {
            let swift =
                entry["localizations"][*locale]["stringUnit"]["value"].as_str().unwrap_or("");
            assert_eq!(values[index], swift, "{table}/{key} in {locale}");
            checked += 1;
        }
    }
    assert!(checked > 1000, "only {checked} translations checked");
}

#[test]
fn ids_and_cli_names_are_unique() {
    let mut ids = std::collections::HashSet::new();
    let mut cli = std::collections::HashSet::new();
    for action in cmux_action_catalog::actions() {
        assert!(ids.insert(action.id), "{} twice", action.id);
        assert!(cli.insert(action.cli_name), "CLI name {} twice", action.cli_name);
    }
}

/// ActionSurfaceParityTests.declarationsAreConsistent's MCP rule, checked here at step A: an MCP
/// exemption needs a CLI verb, since an action the CLI exempts already leaves MCP with the CLI's
/// reason. Without this, a row like `ownerVerb` plus `systemChange` passes this crate and turns the
/// Swift suite red only once the re-pin ships it (review F1 on #43637).
#[test]
fn mcp_exemptions_have_a_cli_verb() {
    use cmux_action_catalog::Decision;
    for action in cmux_action_catalog::actions() {
        let plan = action.surface_plan;
        let Some(mcp) = plan.mcp_exemption else {
            continue;
        };
        assert!(
            !matches!(plan.cli, Some(Decision::Exempt(_))),
            "{}: an MCP exemption without a CLI verb (the CLI exemption already covers MCP)",
            action.id
        );
        assert!(
            ["credentials", "endsApp", "systemChange"].contains(&mcp),
            "{}: MCP reason {mcp}",
            action.id
        );
    }
}

#[test]
fn japanese_titles_are_translated() {
    let ja = cmux_action_catalog::strings::locale_index("ja-JP");
    assert_eq!(cmux_action_catalog::LOCALES[ja], "ja");
    let action = cmux_action_catalog::find("newSurface").expect("newSurface");
    assert_ne!(cmux_action_catalog::strings::resolve(&action.title, ja), action.title.en);
    assert_eq!(cmux_action_catalog::find("app.quit").map(|a| a.id), Some("quit"));
}

#[test]
fn debug_build_only_entries_exist() {
    for id in cmux_action_catalog::tables::DEBUG_BUILD_ONLY_ACTIONS {
        let action =
            cmux_action_catalog::find(id).unwrap_or_else(|| panic!("{id} is not an action"));
        assert!(action.is_debug_only, "{id} is Debug-build only but not debug-only");
    }
    for (id, name, value) in cmux_action_catalog::tables::DEBUG_BUILD_ONLY_CASES {
        let action =
            cmux_action_catalog::find(id).unwrap_or_else(|| panic!("{id} is not an action"));
        let argument = action.arguments.iter().find(|a| a.name == *name).expect("the argument");
        let cmux_action_catalog::model::ArgKind::Enumeration(cases) = argument.kind else {
            panic!("{id}.{name} is not an enumeration");
        };
        assert!(cases.iter().any(|c| c.value == *value), "{id}.{name} has no {value}");
    }
}

/// Leo, 2026-11-15: "idk if the terminal gui should even get a hotkey by default". Toggle
/// Terminal and Chat ships unbound (its old Opt-Cmd-` was macOS's "Move focus to the window
/// drawer"); a person binds one in Settings > Keyboard Shortcuts.
#[test]
fn toggle_terminal_and_chat_has_no_default_key() {
    let action = cmux_action_catalog::find("palette.toggleTerminalChat").expect("an action");
    assert!(action.default_shortcut.is_none() && action.default_chord.is_none());
}

/// The categories the App's launch check covers (`HandlerCoverage.categories` in
/// `CmuxNextApp/Handlers/HandlerCoverage.swift`): every catalog action there needs an App handler.
const HANDLER_COVERAGE_CATEGORIES: &[&str] = &["tab", "pane", "screen", "terminal"];

/// Every `.swift` file under `dir`, recursively.
fn swift_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let entries = std::fs::read_dir(dir).unwrap_or_else(|e| panic!("{}: {e}", dir.display()));
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            swift_files(&path, out);
        } else if path.extension().is_some_and(|e| e == "swift") {
            out.push(path);
        }
    }
}

/// A row the app has never had (absent from the Swift dump, so step A of an app FFI change) in a
/// category `HandlerCoverage` checks reaches the app with the next FFI build: a same-tree build at
/// once, a pinned one after the re-pin. With no App handler, a Debug app traps at launch on
/// `HandlerCoverage.verify` (#43840's three terminal-to-chat rows). So its id must be named in a
/// Swift source that binds actions (`bind`, `bindEffect`, or `bindUnavailable` until the handler
/// lands) before the row merges. Rows the dump has are the App's `HandlerCoverageTests`' job.
/// A catalog request row (`Action::request`) needs no id of its own there: `AppActions.bind` binds
/// every unbound request row through `CatalogRequestHandlers` before `HandlerCoverage.verify`
/// runs (`catalog_requests_are_well_formed` keeps each one decodable).
#[test]
fn new_rows_in_handler_coverage_categories_have_an_app_binding() {
    let sources = repo().join("Packages/macOS/CmuxNext/Sources");
    let coverage = std::fs::read_to_string(sources.join("CmuxNextActions/HandlerCoverage.swift"))
        .expect("HandlerCoverage.swift");
    let line = coverage
        .lines()
        .find(|l| l.contains("static let categories"))
        .expect("HandlerCoverage.categories");
    let mut swift_categories: Vec<&str> = line
        .split_once('=')
        .map_or("", |(_, set)| set)
        .split(|c: char| !(c.is_alphanumeric() || c == '.'))
        .filter_map(|word| word.strip_prefix('.'))
        .collect();
    swift_categories.sort_unstable();
    let mut ours = HANDLER_COVERAGE_CATEGORIES.to_vec();
    ours.sort_unstable();
    assert_eq!(
        swift_categories, ours,
        "HandlerCoverage.categories changed: update HANDLER_COVERAGE_CATEGORIES"
    );

    let dump = read_json(&repo().join("plans/cmux-next/action-catalog.json"));
    let dumped: std::collections::HashSet<&str> = dump["actions"]
        .as_array()
        .expect("actions")
        .iter()
        .filter_map(|a| a["id"].as_str())
        .collect();
    let mut files = Vec::new();
    swift_files(&sources, &mut files);
    let binders: Vec<String> = files
        .iter()
        .filter_map(|path| std::fs::read_to_string(path).ok())
        .filter(|text| text.contains("bind"))
        .collect();
    let missing: Vec<&str> = cmux_action_catalog::actions()
        .filter(|a| HANDLER_COVERAGE_CATEGORIES.contains(&a.category) && !dumped.contains(a.id))
        .filter(|a| a.request.is_none())
        .map(|a| a.id)
        .filter(|id| {
            let literal = format!("\"{id}\"");
            !binders.iter().any(|text| text.contains(&literal))
        })
        .collect();
    assert!(
        missing.is_empty(),
        "new tab/pane/screen/terminal actions with no App binding (a Debug app traps at launch in \
         HandlerCoverage.verify): {missing:?}. Bind each in Packages/macOS/CmuxNext/Sources, \
         with bindUnavailable until its handler lands"
    );
}

/// The right-click menus whose top level the app assembles from more than this crate's
/// placements: the chat menu (`ChatMenuLengthTests`) and the menus `ContextMenuEssentials` lays
/// out (workspace row, tab, pane, with their Copy ▸ and More ▸). The app's
/// `ActionSurfaceParityTests.everyMenuKeepsAShortTopLevel` counts those.
const MENUS_COUNTED_IN_THE_APP: &[&str] = &["agentChat", "workspaceRow", "tab", "pane"];

/// Lawrence (2026-10-01): long menus use submenus. Each right-click menu keeps at most 12
/// top-level rows, 13 for the terminal selection menu's fork commands, the caps of the app's
/// `ActionSurfaceParityTests.everyMenuKeepsAShortTopLevel`. The top level is what the app's
/// `ContextMenuCatalog.topLevel` makes of the placements: one row per placement with no folder
/// and no submenu parent, and one per folder (a folder of one row shows that row inline).
/// The app checks the pinned catalog, so without this a catalog row that pushes a menu past its
/// cap fails only after the re-pin, on unrelated pull requests (#43840's three terminal rows took
/// the terminal selection menu to 16). Here it fails in the pull request that adds the row.
#[test]
fn menus_keep_a_short_top_level() {
    let mut menus: std::collections::BTreeMap<&str, (usize, std::collections::BTreeSet<&str>)> =
        std::collections::BTreeMap::new();
    for action in cmux_action_catalog::actions() {
        for placement in action.surface_plan.context_menus.iter().filter(|p| p.parent.is_none()) {
            let (rows, folders) = menus.entry(placement.context).or_default();
            match placement.folder {
                Some(folder) => {
                    folders.insert(folder);
                }
                None => *rows += 1,
            }
        }
    }
    let over: Vec<String> = menus
        .iter()
        .filter(|(context, _)| !MENUS_COUNTED_IN_THE_APP.contains(context))
        .filter_map(|(context, (rows, folders))| {
            let cap = if *context == "terminalSelection" { 13 } else { 12 };
            let count = rows + folders.len();
            (count > cap).then(|| format!("{context}: {count} top-level rows, cap {cap}"))
        })
        .collect();
    assert!(
        over.is_empty(),
        "menus past their top-level cap: {over:?}. Put the new rows in one of the menu's folders \
         (`Placement::folder`), as #44028 did with the terminal-to-chat rows"
    );
}
