//! The native App Store's reads of the owner's `cmux.apps/1` replies (cmux-tui-core
//! `apps/store.rs`), moved out of Swift. Every read is tolerant: a field an older owner does not
//! send is absent or defaulted, never an error. Each op takes one raw reply and returns the
//! rows the Swift views decode (camelCase keys, dates in milliseconds since 1970).
//!
//! | op | request | reply |
//! | --- | --- | --- |
//! | `app_store_catalog_page` | a `catalog.list` reply | `{items, next?}` |
//! | `app_store_detail` | a `catalog.get` reply | the detail or null |
//! | `app_store_sections` | a `catalog.sections` reply | `[section]` |
//! | `app_store_installed` | an `installed.list` reply | `[row]` |
//! | `app_store_updates` | an `updates.list` reply | `[update]` |
//! | `app_store_community_page` | a community `catalog.list` reply | `{page, next?}` |
//! | `app_store_community_detail` | a community `catalog.get` reply | the detail or null |

mod community;
mod date;
mod item;
mod rows;

use serde_json::{Map, Value};

/// Whether `operation` is one of this crate's ops.
#[must_use]
pub fn serves(operation: &str) -> bool {
    operation.starts_with("app_store_")
}

/// Runs one op; `Err` for an op that is not this crate's.
///
/// # Errors
/// An unknown operation.
pub fn call(operation: &str, request: &Value) -> Result<Value, String> {
    Ok(match operation {
        "app_store_catalog_page" => item::catalog_page(request),
        "app_store_detail" => item::detail(request),
        "app_store_sections" => rows::sections(request),
        "app_store_installed" => rows::installed(request),
        "app_store_updates" => rows::updates(request),
        "app_store_community_page" => community::page(request),
        "app_store_community_detail" => community::detail(request),
        other => return Err(format!("unknown op {other}")),
    })
}

/// `json[key]` when `json` is an object.
pub(crate) fn get<'a>(json: &'a Value, key: &str) -> Option<&'a Value> {
    json.as_object()?.get(key)
}

pub(crate) fn string<'a>(json: &'a Value, key: &str) -> Option<&'a str> {
    get(json, key)?.as_str()
}

pub(crate) fn boolean(json: &Value, key: &str) -> Option<bool> {
    get(json, key)?.as_bool()
}

/// A non-blank string, trimmed; none otherwise.
pub(crate) fn text(value: &str) -> Option<&str> {
    let trimmed = value.trim();
    (!trimmed.is_empty()).then_some(trimmed)
}

/// The strings of an array, skipping every other element.
pub(crate) fn strings(json: &Value, key: &str) -> Vec<Value> {
    get(json, key)
        .and_then(Value::as_array)
        .map(|rows| rows.iter().filter(|v| v.is_string()).cloned().collect())
        .unwrap_or_default()
}

pub(crate) fn rows<'a>(json: &'a Value, key: &str) -> &'a [Value] {
    get(json, key).and_then(Value::as_array).map_or(&[], Vec::as_slice)
}

/// A URL string Swift's `URL(string:)` takes: not empty, no whitespace or control characters.
pub(crate) fn url(value: Option<&str>) -> Option<&str> {
    let value = value?;
    (!value.is_empty() && !value.chars().any(|c| c.is_whitespace() || c.is_control()))
        .then_some(value)
}

pub(crate) fn put(map: &mut Map<String, Value>, key: &str, value: Option<impl Into<Value>>) {
    if let Some(value) = value {
        map.insert(key.to_owned(), value.into());
    }
}

/// `Int(exactly:)` of a JSON number.
pub(crate) fn exact_int(json: &Value, key: &str) -> Option<i64> {
    let number = get(json, key)?.as_f64()?;
    #[allow(clippy::cast_possible_truncation, clippy::cast_precision_loss)]
    (number.fract() == 0.0 && number.abs() < 9.0e15).then_some(number as i64)
}

/// `Int($0)` of a JSON number as the store counts: zero when absent, saturating.
pub(crate) fn count(json: &Value, key: &str) -> i64 {
    #[allow(clippy::cast_possible_truncation)]
    get(json, key).and_then(Value::as_f64).map_or(0, |n| n as i64)
}

#[cfg(test)]
mod tests {
    use super::{call, serves};
    use serde_json::json;

    #[test]
    fn dispatch_names_every_op() {
        for op in [
            "app_store_catalog_page",
            "app_store_detail",
            "app_store_sections",
            "app_store_installed",
            "app_store_updates",
            "app_store_community_page",
            "app_store_community_detail",
        ] {
            assert!(serves(op));
            assert!(call(op, &json!({})).is_ok(), "{op}");
        }
        assert!(call("app_store_nope", &json!({})).is_err());
        assert!(!serves("closed_tabs_entries"));
    }
}
