//! The Community shelf's replies (`catalog.list|get {source: "community"}`).

use crate::item::version_value;
use crate::{boolean, count, date, get, put, rows, string, strings, text, url};
use serde_json::{Map, Value};

/// A community date, in milliseconds.
fn when(text: Option<&str>) -> Option<f64> {
    text.and_then(date::iso_ms)
}

fn row(json: &Value) -> Option<Value> {
    let reference = string(json, "ref").filter(|r| !r.is_empty())?;
    let mut out = Map::new();
    out.insert("ref".into(), reference.into());
    put(&mut out, "app", string(json, "app"));
    out.insert("kind".into(), string(json, "kind").unwrap_or("extension").into());
    out.insert("name".into(), string(json, "name").unwrap_or(reference).into());
    put(&mut out, "tagline", string(json, "tagline").and_then(text));
    out.insert("description".into(), string(json, "description").unwrap_or("").into());
    out.insert("author".into(), string(json, "author").unwrap_or("").into());
    put(&mut out, "authorURL", url(string(json, "author_url")));
    put(&mut out, "repository", url(string(json, "repository")));
    put(&mut out, "pageURL", url(string(json, "page_url")));
    out.insert("categories".into(), strings(json, "categories").into());
    out.insert("downloads".into(), count(json, "downloads").into());
    out.insert("stars".into(), count(json, "stars").into());
    put(&mut out, "updatedAt", when(string(json, "updated_at")));
    put(
        &mut out,
        "version",
        string(json, "version").or_else(|| string(json, "latest_release")).and_then(text),
    );
    put(&mut out, "minCmux", string(json, "min_cmux").and_then(text));
    put(&mut out, "commit", string(json, "commit"));
    put(
        &mut out,
        "installApp",
        string(json, "install_app").or_else(|| string(json, "app")).and_then(text),
    );
    out.insert("installed".into(), boolean(json, "installed").unwrap_or(false).into());
    put(
        &mut out,
        "device",
        string(json, "device").or_else(|| string(json, "device_name")).and_then(text),
    );
    Some(Value::Object(out))
}

pub(crate) fn page(json: &Value) -> Value {
    let listed =
        |key: &str| -> Value { rows(json, key).iter().filter_map(row).collect::<Vec<_>>().into() };
    let updating =
        boolean(json, "stale") == Some(true) || boolean(json, "refreshing") == Some(true);
    let error = string(json, "error")
        .and_then(text)
        .or_else(|| get(json, "error").and_then(|e| string(e, "message")));
    let mut page = Map::new();
    page.insert("rows".into(), listed("listings"));
    page.insert("elsewhere".into(), listed("on_other_devices"));
    page.insert("updating".into(), updating.into());
    put(&mut page, "error", error);
    let mut out = Map::new();
    out.insert("page".into(), Value::Object(page));
    put(&mut out, "next", string(json, "next_cursor"));
    Value::Object(out)
}

pub(crate) fn detail(json: &Value) -> Value {
    let Some(head) = row(json) else { return Value::Null };
    let versions: Vec<Value> = rows(json, "versions")
        .iter()
        .filter_map(|v| {
            let name = string(v, "version").filter(|n| !n.is_empty())?;
            Some(version_value(v, name, when(string(v, "date")), None, false))
        })
        .collect();
    let mut out = Map::new();
    out.insert("row".into(), head);
    out.insert("readme".into(), string(json, "readme").unwrap_or("").into());
    put(&mut out, "changelog", string(json, "changelog").and_then(text));
    put(&mut out, "license", string(json, "license").and_then(text));
    out.insert("versions".into(), versions.into());
    Value::Object(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_row_needs_a_ref_and_defaults_the_rest() {
        assert!(row(&json!({"name": "n"})).is_none());
        assert!(row(&json!({"ref": ""})).is_none());
        let r = row(&json!({"ref": "github.com/o/r"})).unwrap();
        assert_eq!(r["kind"], "extension");
        assert_eq!(r["name"], "github.com/o/r");
        assert_eq!(r["downloads"], 0);
        assert_eq!(r["installed"], false);
    }

    #[test]
    fn a_row_reads_its_fallback_names() {
        let r = row(&json!({
            "ref": "r", "app": "a.b", "latest_release": " 1.2 ", "device_name": "Mac", "downloads": 41.9,
            "updated_at": "1970-01-01T00:00:01.500Z", "author_url": "has space", "page_url": "https://p.example"
        }))
        .unwrap();
        assert_eq!(r["version"], "1.2");
        assert_eq!(r["installApp"], "a.b");
        assert_eq!(r["device"], "Mac");
        assert_eq!(r["downloads"], 41);
        assert_eq!(r["updatedAt"], 1500.0);
        assert!(r.get("authorURL").is_none());
        assert_eq!(r["pageURL"], "https://p.example");
    }

    #[test]
    fn a_page_joins_state_and_error() {
        let p = page(&json!({
            "listings": [{"ref": "a"}, {}], "on_other_devices": [{"ref": "b"}],
            "stale": true, "error": {"message": "offline"}, "next_cursor": "n"
        }));
        assert_eq!(p["page"]["rows"].as_array().unwrap().len(), 1);
        assert_eq!(p["page"]["elsewhere"][0]["ref"], "b");
        assert_eq!(p["page"]["updating"], true);
        assert_eq!(p["page"]["error"], "offline");
        assert_eq!(p["next"], "n");
        let quiet = page(&json!({"refreshing": false, "error": " e "}));
        assert_eq!(quiet["page"]["updating"], false);
        assert_eq!(quiet["page"]["error"], "e");
        assert!(quiet.get("next").is_none());
        let blank = page(&json!({"error": "  "}));
        assert!(blank["page"].get("error").is_none());
    }

    #[test]
    fn a_detail_reads_text_and_versions() {
        let d = detail(&json!({
            "ref": "r", "readme": "# hi", "changelog": " ", "license": "MIT",
            "versions": [{"version": "1", "date": "1970-01-01T00:00:02Z", "tag": "v1"}, {"version": ""}]
        }));
        assert_eq!(d["readme"], "# hi");
        assert!(d.get("changelog").is_none());
        assert_eq!(d["license"], "MIT");
        assert_eq!(
            d["versions"],
            json!([{"version": "1", "tag": "v1", "date": 2000.0, "yanked": false}])
        );
        assert!(detail(&json!({})).is_null());
    }
}
