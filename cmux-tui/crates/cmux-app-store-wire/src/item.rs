//! Store rows (`catalog.list` `listings[]`) and the detail (`catalog.get`).

use crate::{boolean, date, exact_int, get, put, rows, string, strings, text, url};
use serde_json::{Map, Value, json};

/// `install.update` is a string on the owner today and `{version}` in the page's draft: both read.
pub(crate) fn update_version(json: Option<&Value>) -> Option<&str> {
    let json = json?;
    json.as_str().or_else(|| string(json, "version")).and_then(text)
}

pub(crate) fn tier(json: &Value) -> &'static str {
    match string(json, "tier") {
        Some("first-party") => "first-party",
        Some("verified") => "verified",
        _ => "unverified",
    }
}

/// The icon: a package image path or one of cmux's own glyphs.
fn icon(json: Option<&Value>) -> Option<Value> {
    let json = json?;
    if let Some(path) = string(json, "asset").filter(|p| !p.is_empty()) {
        Some(json!({"asset": path}))
    } else {
        string(json, "symbol").filter(|n| !n.is_empty()).map(|name| json!({"symbol": name}))
    }
}

/// One store row; none without an id.
pub(crate) fn item(json: &Value) -> Option<Value> {
    let id = string(json, "app").or_else(|| string(json, "id")).filter(|id| !id.is_empty())?;
    let tier = tier(json);
    let install = get(json, "install");
    let installed = install.and_then(|i| boolean(i, "installed")).unwrap_or(false);
    let mut row = Map::new();
    row.insert("id".into(), id.into());
    row.insert("name".into(), string(json, "name").unwrap_or(id).into());
    let summary = string(json, "summary").or_else(|| string(json, "description")).unwrap_or("");
    row.insert("summary".into(), summary.into());
    put(&mut row, "tagline", string(json, "tagline").and_then(text));
    row.insert("publisher".into(), string(json, "publisher").unwrap_or("").into());
    row.insert("tier".into(), tier.into());
    row.insert("version".into(), string(json, "version").unwrap_or("").into());
    put(&mut row, "icon", icon(get(json, "icon")));
    row.insert("categories".into(), strings(json, "categories").into());
    row.insert(
        "hideOnly".into(),
        boolean(json, "hide_only").unwrap_or(tier == "first-party").into(),
    );
    row.insert("shelf".into(), string(json, "shelf").unwrap_or("store").into());
    row.insert("installed".into(), installed.into());
    row.insert(
        "enabled".into(),
        install.and_then(|i| boolean(i, "enabled")).unwrap_or(installed).into(),
    );
    row.insert("hidden".into(), install.and_then(|i| boolean(i, "hidden")).unwrap_or(false).into());
    put(&mut row, "updateVersion", update_version(install.and_then(|i| get(i, "update"))));
    let failed = install.and_then(|i| string(i, "failure")).and_then(text).is_some();
    row.insert("failed".into(), failed.into());
    put(&mut row, "repository", url(string(json, "repository")));
    Some(Value::Object(row))
}

pub(crate) fn catalog_page(json: &Value) -> Value {
    let items: Vec<Value> = rows(json, "listings").iter().filter_map(item).collect();
    let mut reply = Map::new();
    reply.insert("items".into(), items.into());
    put(&mut reply, "next", string(json, "next_cursor"));
    Value::Object(reply)
}

fn scope(row: &Value) -> Option<Value> {
    let scope = string(row, "scope")?;
    Some(json!({
        "scope": scope,
        "reason": string(row, "reason").unwrap_or(""),
        "risk": string(row, "risk").unwrap_or("standard"),
        "optional": boolean(row, "optional").unwrap_or(false),
    }))
}

fn contribution(row: &Value) -> Option<Value> {
    let kind = string(row, "kind")?;
    let title = string(row, "title").and_then(text)?;
    Some(json!({"kind": kind, "title": title}))
}

fn version_row(row: &Value) -> Option<Value> {
    let version = string(row, "version").filter(|v| !v.is_empty())?;
    let millis = get(row, "date_ms")
        .and_then(Value::as_f64)
        .or_else(|| get(row, "published_at_ms").and_then(Value::as_f64))
        .or_else(|| string(row, "date").and_then(date::iso_ms));
    Some(version_value(
        row,
        version,
        millis,
        string(row, "engines"),
        boolean(row, "yanked").unwrap_or(false),
    ))
}

/// A version row's wire form; the community lane reads fewer fields.
pub(crate) fn version_value(
    row: &Value,
    version: &str,
    millis: Option<f64>,
    engines: Option<&str>,
    yanked: bool,
) -> Value {
    let mut out = Map::new();
    out.insert("version".into(), version.into());
    put(&mut out, "tag", string(row, "tag"));
    put(&mut out, "commit", string(row, "commit"));
    put(&mut out, "date", millis);
    put(&mut out, "engines", engines);
    out.insert("yanked".into(), yanked.into());
    Value::Object(out)
}

fn whats_new(json: &Value, fallback: &str) -> Option<Value> {
    let news = get(json, "whats_new")?;
    let lines = get(news, "items")?.as_array()?;
    let items: Vec<Value> = lines
        .iter()
        .filter_map(|line| {
            let title = string(line, "title").and_then(text)?;
            let mut out = Map::new();
            out.insert("title".into(), title.into());
            put(&mut out, "pr", exact_int(line, "pr"));
            Some(Value::Object(out))
        })
        .collect();
    (!items.is_empty())
        .then(|| json!({"version": string(news, "version").unwrap_or(fallback), "items": items}))
}

pub(crate) fn detail(json: &Value) -> Value {
    let Some(item) = item(json) else { return Value::Null };
    let fallback = item.get("version").and_then(Value::as_str).unwrap_or("").to_owned();
    let mut out = Map::new();
    out.insert("item".into(), item);
    out.insert(
        "scopes".into(),
        rows(json, "scopes").iter().filter_map(scope).collect::<Vec<_>>().into(),
    );
    let shots: Vec<Value> =
        strings(json, "screenshots").into_iter().filter(|s| s.as_str() != Some("")).collect();
    out.insert("screenshots".into(), shots.into());
    out.insert(
        "contributes".into(),
        rows(json, "contributes").iter().filter_map(contribution).collect::<Vec<_>>().into(),
    );
    out.insert(
        "versions".into(),
        rows(json, "versions").iter().filter_map(version_row).collect::<Vec<_>>().into(),
    );
    put(&mut out, "whatsNew", whats_new(json, &fallback));
    let targets = get(json, "deploy").map(|d| strings(d, "targets")).unwrap_or_default();
    out.insert("deployTargets".into(), targets.into());
    Value::Object(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_bare_row_takes_the_defaults() {
        let row = item(&json!({"id": "a"})).unwrap();
        assert_eq!(row["name"], "a");
        assert_eq!(row["tier"], "unverified");
        assert_eq!(row["shelf"], "store");
        assert_eq!(row["hideOnly"], false);
        assert_eq!(row["installed"], false);
        assert_eq!(row["failed"], false);
        assert!(row.get("tagline").is_none());
    }

    #[test]
    fn app_beats_id_and_an_empty_id_is_no_row() {
        assert_eq!(item(&json!({"app": "x", "id": "y"})).unwrap()["id"], "x");
        assert!(item(&json!({"app": "", "id": "y"})).is_none());
        assert!(item(&json!({"name": "n"})).is_none());
        assert!(item(&json!([1])).is_none());
    }

    #[test]
    fn install_state_and_first_party_defaults() {
        let row = item(&json!({
            "app": "a", "tier": "first-party", "description": "d", "tagline": "  ",
            "install": {"installed": true, "update": {"version": " 2.0 "}, "failure": "  "},
            "icon": {"symbol": "star"}, "repository": "https://x.example/r", "categories": ["a", 1, "b"]
        }))
        .unwrap();
        assert_eq!(row["hideOnly"], true);
        assert_eq!(row["summary"], "d");
        assert_eq!(row["enabled"], true);
        assert_eq!(row["updateVersion"], "2.0");
        assert_eq!(row["failed"], false);
        assert_eq!(row["icon"], json!({"symbol": "star"}));
        assert_eq!(row["categories"], json!(["a", "b"]));
        assert_eq!(row["repository"], "https://x.example/r");
        let failing = item(
            &json!({"id": "a", "install": {"failure": "boom", "enabled": false, "update": "3"}}),
        )
        .unwrap();
        assert_eq!(failing["failed"], true);
        assert_eq!(failing["enabled"], false);
        assert_eq!(failing["updateVersion"], "3");
    }

    #[test]
    fn icon_prefers_asset_and_drops_empties() {
        assert_eq!(
            icon(Some(&json!({"asset": "a.png", "symbol": "s"}))),
            Some(json!({"asset": "a.png"}))
        );
        assert_eq!(icon(Some(&json!({"asset": "", "symbol": "s"}))), Some(json!({"symbol": "s"})));
        assert_eq!(icon(Some(&json!({"asset": "", "symbol": ""}))), None);
        assert_eq!(icon(None), None);
    }

    #[test]
    fn a_page_keeps_valid_rows_and_the_cursor() {
        let page = catalog_page(
            &json!({"listings": [{"id": "a"}, {}, {"app": "b"}], "next_cursor": "c2"}),
        );
        assert_eq!(page["items"].as_array().unwrap().len(), 2);
        assert_eq!(page["next"], "c2");
        assert_eq!(catalog_page(&json!({})), json!({"items": []}));
    }

    #[test]
    fn detail_reads_scopes_versions_and_news() {
        let d = detail(&json!({
            "id": "a", "version": "1.0",
            "scopes": [{"scope": "fs.read", "optional": true}, {"reason": "no scope"}],
            "screenshots": ["a.png", "", 5],
            "contributes": [{"kind": "pane", "title": " Pane "}, {"kind": "pane", "title": " "}],
            "versions": [
                {"version": "1.0", "date_ms": 5000, "yanked": true, "tag": "v1.0"},
                {"version": "0.9", "date": "1970-01-01T00:00:10Z"},
                {"version": ""}
            ],
            "whats_new": {"items": [{"title": "Fix", "pr": 12}, {"title": "Odd", "pr": 1.5}, {"title": ""}]},
            "deploy": {"targets": ["linux", 3]}
        }));
        assert_eq!(
            d["scopes"],
            json!([{"scope": "fs.read", "reason": "", "risk": "standard", "optional": true}])
        );
        assert_eq!(d["screenshots"], json!(["a.png"]));
        assert_eq!(d["contributes"], json!([{"kind": "pane", "title": "Pane"}]));
        assert_eq!(d["versions"][0]["date"], 5000.0);
        assert_eq!(d["versions"][0]["yanked"], true);
        assert_eq!(d["versions"][1]["date"], 10000.0);
        assert_eq!(d["versions"].as_array().unwrap().len(), 2);
        assert_eq!(
            d["whatsNew"],
            json!({"version": "1.0", "items": [{"title": "Fix", "pr": 12}, {"title": "Odd"}]})
        );
        assert_eq!(d["deployTargets"], json!(["linux"]));
    }

    #[test]
    fn detail_without_a_row_or_news() {
        assert!(detail(&json!({})).is_null());
        let d = detail(&json!({"id": "a", "whats_new": {"items": []}}));
        assert!(d.get("whatsNew").is_none());
        let d = detail(&json!({"id": "a", "whats_new": {"version": "9"}}));
        assert!(d.get("whatsNew").is_none());
    }
}
