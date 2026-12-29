//! Dotted settings keys and their key paths (Swift `CmuxConfigFile.keyPath`).

#[cfg(feature = "schema")]
use serde_json::Value;

/// Keys under `shortcuts` that are not action ids
/// (Swift `CmuxConfigSnapshot.reservedShortcutKeys`).
pub const RESERVED_SHORTCUT_KEYS: [&str; 4] =
    ["bindings", "tiers", "when", "showModifierHoldHints"];

/// Visits each component of `key_path(dotted)` in order without allocating.
fn for_each_key_part<'a, F: FnMut(&'a str)>(dotted: &'a str, mut f: F) {
    let trimmed = crate::text::trim_whitespaces(dotted);
    if trimmed.is_empty() {
        return;
    }
    for prefix in ["shortcuts.bindings.", "shortcuts.when."] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            for part in prefix.split('.').filter(|part| !part.is_empty()) {
                f(part);
            }
            if !rest.is_empty() {
                f(rest);
            }
            return;
        }
    }
    if let Some(rest) = trimmed.strip_prefix("shortcuts.") {
        let head = rest.split('.').find(|part| !part.is_empty()).unwrap_or(rest);
        f("shortcuts");
        if RESERVED_SHORTCUT_KEYS.contains(&head) {
            for part in rest.split('.').filter(|part| !part.is_empty()) {
                f(part);
            }
        } else {
            f(rest);
        }
        return;
    }
    for part in trimmed.split('.') {
        f(part);
    }
}

/// Splits a dotted settings path. Action ids contain dots
/// (`tabGroup.create`), so everything after `shortcuts.bindings.`,
/// `shortcuts.when.`, or a direct `shortcuts.` action key is one key.
pub fn key_path(dotted: &str) -> Vec<String> {
    let mut path = Vec::with_capacity(4);
    for_each_key_part(dotted, |part| path.push(part.to_owned()));
    path
}

/// Zero-allocation lookup for `value_at(root, &key_path(dotted))`.
#[cfg(feature = "schema")]
pub(crate) fn value_at_dotted<'a>(root: &'a Value, dotted: &str) -> Option<&'a Value> {
    let mut current = Some(root);
    for_each_key_part(dotted, |part| {
        current = current.and_then(|v| v.as_object()?.get(part));
    });
    current
}

/// In-place equivalent of `set_value_in_place(root, value, &key_path(dotted))`
/// without heap-allocating path strings.
#[cfg(feature = "schema")]
pub(crate) fn set_value_dotted(root: &mut Value, value: Value, dotted: &str) {
    let mut stack = [""; 8];
    let mut len = 0usize;
    let mut overflow: Vec<&str> = Vec::new();
    for_each_key_part(dotted, |part| {
        if overflow.is_empty() {
            if let Some(slot) = stack.get_mut(len) {
                *slot = part;
                len = len.saturating_add(1);
                return;
            }
            overflow.extend_from_slice(&stack);
        }
        overflow.push(part);
    });
    if overflow.is_empty() {
        if let Some(slice) = stack.get(..len) {
            crate::value::set_value_in_place(root, value, slice);
        }
    } else {
        crate::value::set_value_in_place(root, value, &overflow);
    }
}

/// Whether `path` is a strict descendant of `prefix` in dotted notation.
#[cfg(feature = "schema")]
#[inline]
pub(crate) fn has_dotted_prefix(path: &str, prefix: &str) -> bool {
    path.strip_prefix(prefix).is_some_and(|rest| rest.starts_with('.'))
}

/// Whether two dotted keys are equal or one is an ancestor of the other.
#[cfg(feature = "schema")]
#[inline]
pub(crate) fn overlaps_dotted(a: &str, b: &str) -> bool {
    a == b || has_dotted_prefix(a, b) || has_dotted_prefix(b, a)
}

/// The dotted key of a path, as diagnostics, events and the CLI print it.
pub fn dotted<S: AsRef<str>>(path: &[S]) -> String {
    if path.is_empty() {
        return String::new();
    }
    let len = path
        .iter()
        .map(|s| s.as_ref().len())
        .sum::<usize>()
        .saturating_add(path.len().saturating_sub(1));
    let mut out = String::with_capacity(len);
    for (index, part) in path.iter().enumerate() {
        if index > 0 {
            out.push('.');
        }
        out.push_str(part.as_ref());
    }
    out
}

#[cfg(all(test, feature = "schema"))]
mod perf_parity_tests {
    use serde_json::json;

    use super::*;
    use crate::jsonc;
    use crate::value::{canonical, set_value_in_place, value_at, with_value};

    #[test]
    fn dotted_lookup_and_in_place_set_match_key_path_and_with_value() {
        let keys = [
            "appearance.theme",
            "shortcuts.tabGroup.create",
            "shortcuts.bindings.tabGroup.create",
            "shortcuts.when.pane.close",
            "shortcuts.tiers.a.b",
            "a.b.c.d.e.f.g.h.i.j",
        ];
        let mut via_with = json!({ "appearance": "not-an-object" });
        let mut via_in_place = via_with.clone();
        for (i, key) in keys.iter().enumerate() {
            let val = json!(i);
            let path = key_path(key);
            via_with = with_value(&via_with, val.clone(), &path);
            set_value_dotted(&mut via_in_place, val, key);
            assert_eq!(value_at(&via_with, &path), value_at_dotted(&via_in_place, key));
            assert_eq!(dotted(&path), path.join("."));
        }
        assert_eq!(via_with, via_in_place);
        // Updating existing leaf reuses key without corrupting siblings.
        set_value_in_place(&mut via_in_place, json!("updated"), &["appearance", "theme"]);
        assert_eq!(value_at_dotted(&via_in_place, "appearance.theme"), Some(&json!("updated")));
        assert!(overlaps_dotted("a.b", "a.b"));
        assert!(overlaps_dotted("a.b", "a.b.c"));
        assert!(overlaps_dotted("a.b.c", "a.b"));
        assert!(!overlaps_dotted("a.b", "a.bc"));
    }

    #[test]
    fn jsonc_strip_and_canonical_handle_clean_commented_bom_and_escaped_keys() {
        let clean = r#"{"a": 1.0, "b": [2.0, {"c": 3.5}]}"#;
        assert_eq!(jsonc::strip(clean).unwrap(), clean);
        let parsed = jsonc::parse(clean).unwrap();
        assert_eq!(parsed, canonical(json!({"a": 1, "b": [2, {"c": 3.5}]})));

        let with_bom_and_comments =
            "\u{feff}{\n  // line\n  \"a\\\"b\": 1.0, /* block\n  line2 */\n}\n";
        let stripped = jsonc::strip(with_bom_and_comments).unwrap();
        assert_eq!(stripped.matches('\n').count(), with_bom_and_comments.matches('\n').count());
        let parsed2 = jsonc::parse(with_bom_and_comments).unwrap();
        assert_eq!(parsed2["a\"b"], json!(1));
        assert!(jsonc::member_start(with_bom_and_comments, &["a\"b".to_owned()]).is_some());
    }
}
