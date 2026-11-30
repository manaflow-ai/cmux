//! Sections, installed apps and updates.

use crate::item::{tier, update_version};
use crate::{boolean, get, put, rows, string, text};
use serde_json::{Map, Value};

fn section(json: &Value) -> Option<Value> {
    let id = string(json, "id")?;
    let kind = string(json, "kind")
        .filter(|k| matches!(*k, "featured" | "category" | "chart" | "recent"))?;
    let apps: Vec<Value> = get(json, "apps")
        .and_then(Value::as_array)
        .map(|apps| {
            apps.iter()
                .filter_map(|a| a.as_str().or_else(|| string(a, "app")))
                .map(Value::from)
                .collect()
        })
        .unwrap_or_default();
    let mut out = Map::new();
    out.insert("id".into(), id.into());
    out.insert("kind".into(), kind.into());
    out.insert("titleKey".into(), string(json, "title_key").unwrap_or("").into());
    out.insert("apps".into(), apps.into());
    put(&mut out, "nextCursor", string(json, "next_cursor"));
    // A category section's id: the owner's `category`, else what follows `category:` in its id, else the id.
    if kind == "category" {
        let category = match string(json, "category").filter(|c| !c.is_empty()) {
            Some(owner) => owner,
            None => id.strip_prefix("category:").unwrap_or(id),
        };
        out.insert("category".into(), category.into());
    }
    Some(Value::Object(out))
}

pub(crate) fn sections(json: &Value) -> Value {
    rows(json, "sections").iter().filter_map(section).collect::<Vec<_>>().into()
}

fn installed_row(json: &Value) -> Option<Value> {
    let id = string(json, "app").filter(|id| !id.is_empty())?;
    let tier = tier(json);
    let state = get(json, "state");
    let mut out = Map::new();
    out.insert("id".into(), id.into());
    out.insert("name".into(), string(json, "name").unwrap_or(id).into());
    out.insert("tier".into(), tier.into());
    out.insert(
        "hideOnly".into(),
        boolean(json, "hide_only").unwrap_or(tier == "first-party").into(),
    );
    out.insert("version".into(), state.and_then(|s| string(s, "version")).unwrap_or("").into());
    out.insert("enabled".into(), state.and_then(|s| boolean(s, "enabled")).unwrap_or(true).into());
    out.insert("hidden".into(), state.and_then(|s| boolean(s, "hidden")).unwrap_or(false).into());
    put(&mut out, "updateVersion", update_version(state.and_then(|s| get(s, "update"))));
    put(&mut out, "failure", state.and_then(|s| string(s, "failure")).and_then(text));
    Some(Value::Object(out))
}

pub(crate) fn installed(json: &Value) -> Value {
    rows(json, "apps").iter().filter_map(installed_row).collect::<Vec<_>>().into()
}

fn update(json: &Value) -> Option<Value> {
    let id = string(json, "app")?;
    let version = string(json, "version")?;
    let mut out = Map::new();
    out.insert("id".into(), id.into());
    out.insert("name".into(), string(json, "name").unwrap_or(id).into());
    put(&mut out, "currentVersion", string(json, "current_version"));
    out.insert("version".into(), version.into());
    put(&mut out, "failure", string(json, "failure").and_then(text));
    Some(Value::Object(out))
}

pub(crate) fn updates(json: &Value) -> Value {
    rows(json, "updates").iter().filter_map(update).collect::<Vec<_>>().into()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn sections_resolve_the_category() {
        let out = sections(&json!({"sections": [
            {"id": "category:dev", "kind": "category", "title_key": "k", "apps": ["a", {"app": "b"}, 3]},
            {"id": "c2", "kind": "category", "category": "ops"},
            {"id": "category", "kind": "category", "category": ""},
            {"id": "f", "kind": "featured", "next_cursor": "n"},
            {"id": "x", "kind": "mystery"},
            {"kind": "chart"}
        ]}));
        let rows = out.as_array().unwrap();
        assert_eq!(rows.len(), 4);
        assert_eq!(rows[0]["category"], "dev");
        assert_eq!(rows[0]["apps"], json!(["a", "b"]));
        assert_eq!(rows[0]["titleKey"], "k");
        assert_eq!(rows[1]["category"], "ops");
        assert_eq!(rows[2]["category"], "category");
        assert!(rows[3].get("category").is_none());
        assert_eq!(rows[3]["nextCursor"], "n");
    }

    #[test]
    fn installed_rows_default_to_enabled() {
        let out = installed(&json!({"apps": [
            {"app": "a", "tier": "verified", "state": {"version": "1", "hidden": true, "update": "2", "failure": " bad "}},
            {"app": "cmux", "tier": "first-party"},
            {"app": ""}, {"name": "n"}
        ]}));
        let rows = out.as_array().unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["hidden"], true);
        assert_eq!(rows[0]["enabled"], true);
        assert_eq!(rows[0]["updateVersion"], "2");
        assert_eq!(rows[0]["failure"], "bad");
        assert_eq!(rows[0]["hideOnly"], false);
        assert_eq!(rows[1]["hideOnly"], true);
        assert_eq!(rows[1]["version"], "");
    }

    #[test]
    fn updates_need_an_app_and_a_version() {
        let out = updates(&json!({"updates": [
            {"app": "a", "version": "2", "current_version": "1", "failure": ""},
            {"app": "b"}, {"version": "3"}
        ]}));
        assert_eq!(out, json!([{"id": "a", "name": "a", "currentVersion": "1", "version": "2"}]));
        assert_eq!(updates(&json!(null)), json!([]));
    }
}
