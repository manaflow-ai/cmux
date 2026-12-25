//! `api-list` and `api-llms`: the `cmux.api/1` list and text ops (hq RFD
//! versioned-method-registry) for the surfaces this daemon serves on its
//! socket. `api-list` is `describe-api`'s answer with every section's methods
//! and events added; `api-llms` is the same list as Markdown an agent can call
//! from. Both are read from the specs this build was cut from (sdk-schema.json,
//! compiled in compressed, and the v2 operation catalog), so the served answer
//! is the spec itself, not a second copy. Each is built once per process on
//! its first call; later calls clone it.

use std::fmt::Write as _;
use std::sync::OnceLock;

use serde_json::{Value, json};

/// Advertised in `identify` when the daemon answers `api-list` and `api-llms`.
pub const API_LIST_CAPABILITY: &str = "api-list-v1";

/// The envelope both replies name (hq RFD versioned-method-registry).
pub const API_ENVELOPE: &str = "cmux.api/1";

/// The longest summary line `api-llms` prints for one method, in bytes.
const SUMMARY_MAX: usize = 240;

/// The `api-list` reply.
pub(in crate::server) fn api_list() -> anyhow::Result<Value> {
    static REPLY: OnceLock<Value> = OnceLock::new();
    Ok(REPLY.get_or_init(|| build_list(&sdk_schema(), &resource_catalog())).clone())
}

/// The `api-llms` reply: `{envelope, format, text}`.
pub(in crate::server) fn api_llms() -> anyhow::Result<Value> {
    static REPLY: OnceLock<Value> = OnceLock::new();
    Ok(REPLY
        .get_or_init(|| {
            let schema = sdk_schema();
            let list = build_list(&schema, &resource_catalog());
            json!({
                "envelope": API_ENVELOPE,
                "format": "text/markdown",
                "text": llms_text(&list, &schema),
            })
        })
        .clone())
}

pub(super) fn sdk_schema() -> Value {
    serde_json::from_str(&crate::packed_catalogs::SDK_SCHEMA.inflate()).unwrap_or(Value::Null)
}

pub(super) fn resource_catalog() -> Value {
    serde_json::from_str(crate::packed_catalogs::RESOURCE_OPERATIONS_V2).unwrap_or(Value::Null)
}

/// `value[key]` without the panicking index: null when absent.
fn field(value: &Value, key: &str) -> Value {
    value.get(key).cloned().unwrap_or(Value::Null)
}

/// `map`'s entries sorted by name (the specs are objects keyed by name).
fn sorted_entries(map: Option<&Value>) -> Vec<(&str, &Value)> {
    let mut entries: Vec<(&str, &Value)> = map
        .and_then(Value::as_object)
        .into_iter()
        .flat_map(|map| map.iter().map(|(name, entry)| (name.as_str(), entry)))
        .collect();
    entries.sort_unstable_by_key(|(name, _)| *name);
    entries
}

/// One row per sdk-schema command: name, since, capability, authority, and
/// the stream kind of a streaming command (null for a one-shot reply).
fn mux_methods(schema: &Value) -> Value {
    sorted_entries(schema.get("commands"))
        .into_iter()
        .map(|(name, command)| {
            json!({
                "name": name,
                "since": field(command, "since"),
                "capability": field(command, "capability"),
                "authority": field(command, "authority"),
                "stream": command.get("stream").map_or(Value::Null, |stream| field(stream, "kind")),
            })
        })
        .collect()
}

/// One row per sdk-schema event: name, since, capability and the streams
/// that carry it.
fn mux_events(schema: &Value) -> Value {
    sorted_entries(schema.get("events"))
        .into_iter()
        .map(|(name, event)| {
            json!({
                "name": name,
                "since": field(event, "since"),
                "capability": field(event, "capability"),
                "streams": field(event, "streams"),
            })
        })
        .collect()
}

/// One row per v2 catalog operation: name and class.
fn resource_methods(catalog: &Value) -> Value {
    sorted_entries(catalog.get("operations"))
        .into_iter()
        .map(|(name, op)| json!({"name": name, "class": field(op, "class")}))
        .collect()
}

fn build_list(schema: &Value, catalog: &Value) -> Value {
    let mut reply = super::describe_api::describe_api().unwrap_or(Value::Null);
    if let Some(surfaces) = reply.get_mut("surfaces").and_then(Value::as_array_mut) {
        for surface in surfaces {
            let id = surface.get("id").and_then(Value::as_str).unwrap_or_default().to_owned();
            let Some(section) = surface.as_object_mut() else { continue };
            match id.as_str() {
                "mux" => {
                    section.insert("methods".into(), mux_methods(schema));
                    section.insert("events".into(), mux_events(schema));
                }
                "resource-api-v2" => {
                    section.insert("methods".into(), resource_methods(catalog));
                }
                _ => {}
            }
        }
    }
    if let Some(object) = reply.as_object_mut() {
        object.insert("envelope".into(), json!(API_ENVELOPE));
    }
    reply
}

/// `text` cut to at most `max` bytes on a char boundary, with `...` when cut.
fn clipped(text: &str, max: usize) -> String {
    let line = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if line.len() <= max {
        return line;
    }
    let mut end = max;
    while !line.is_char_boundary(end) {
        end = end.saturating_sub(1);
    }
    format!("{}...", line.get(..end).unwrap_or_default())
}

/// `name`, `name?` (optional) for each request field of an sdk-schema command.
fn request_fields(command: &Value) -> String {
    sorted_entries(command.get("request").and_then(|request| request.get("fields")))
        .into_iter()
        .map(|(name, spec)| {
            let required = spec.get("presence").and_then(Value::as_str) == Some("required");
            if required { name.to_owned() } else { format!("{name}?") }
        })
        .collect::<Vec<_>>()
        .join(", ")
}

/// `" (since 12; capability x-v1)"` for a list row, empty parts left out.
fn gate(row: &Value) -> String {
    let mut parts = Vec::new();
    if let Some(since) = row.get("since").and_then(Value::as_u64) {
        parts.push(format!("since {since}"));
    }
    if let Some(capability) = row.get("capability").and_then(Value::as_str) {
        parts.push(format!("capability {capability}"));
    }
    if let Some(authority) = row.get("authority").and_then(Value::as_str) {
        parts.push(format!("authority {authority}"));
    }
    if let Some(stream) = row.get("stream").and_then(Value::as_str) {
        parts.push(format!("stream {stream}"));
    }
    if let Some(class) = row.get("class").and_then(Value::as_str) {
        parts.push(class.to_owned());
    }
    if parts.is_empty() { String::new() } else { format!(" ({})", parts.join("; ")) }
}

fn rows<'a>(section: &'a Value, key: &str) -> impl Iterator<Item = &'a Value> {
    section.get(key).and_then(Value::as_array).into_iter().flatten()
}

fn str_of<'a>(value: &'a Value, key: &str) -> &'a str {
    value.get(key).and_then(Value::as_str).unwrap_or_default()
}

fn llms_text(list: &Value, schema: &Value) -> String {
    let mut text = String::new();
    let _ = writeln!(
        text,
        "# cmux daemon API ({API_ENVELOPE})\n\n\
         This daemon's socket serves the sections below. `api-list` answers the same lists as \
         JSON, `describe-api` the versions and digests alone. Equal digests mean equal method \
         lists. Call a method only when `identify` lists its capability."
    );
    for section in rows(list, "surfaces") {
        let id = str_of(section, "id");
        let _ = writeln!(
            text,
            "\n## {id} ({protocol}, versions {min}..{max}, digest {digest})\n",
            protocol = section.get("protocol").map(Value::to_string).unwrap_or_default(),
            min = section.get("min_version").map(Value::to_string).unwrap_or_default(),
            max = section.get("version").map(Value::to_string).unwrap_or_default(),
            digest = str_of(section, "digest"),
        );
        match id {
            "mux" => {
                let _ = writeln!(
                    text,
                    "One JSON object per line: `{{\"id\":1,\"cmd\":\"NAME\",...fields}}`; the reply is \
                     `{{\"id\":1,\"ok\":true,\"data\":...}}` or `{{\"id\":1,\"ok\":false,\"error\":...}}`. \
                     Fields marked `?` are optional. Contract: cmux-tui/spec/commands.md.\n\n### Methods\n"
                );
                for row in rows(section, "methods") {
                    let name = str_of(row, "name");
                    let command = schema
                        .get("commands")
                        .and_then(|commands| commands.get(name))
                        .unwrap_or(&Value::Null);
                    let summary = command
                        .get("constraints")
                        .and_then(Value::as_array)
                        .and_then(|lines| lines.first())
                        .and_then(Value::as_str)
                        .map(|line| format!(": {}", clipped(line, SUMMARY_MAX)))
                        .unwrap_or_default();
                    let _ = writeln!(
                        text,
                        "- `{name}` {{{fields}}}{gate}{summary}",
                        fields = request_fields(command),
                        gate = gate(row),
                    );
                }
                let _ = writeln!(text, "\n### Events (pushed on the streams named)\n");
                for row in rows(section, "events") {
                    let streams: Vec<&str> =
                        rows(row, "streams").filter_map(Value::as_str).collect();
                    let _ = writeln!(
                        text,
                        "- `{}`{} on {}",
                        str_of(row, "name"),
                        gate(row),
                        streams.join(", ")
                    );
                }
            }
            "resource-api-v2" => {
                let _ = writeln!(
                    text,
                    "`cmux.protocol/2` request envelopes on the same socket; contract: \
                     cmux-tui/spec/resource-api-v2.md and resource-operations-v2.json.\n\n### Operations\n"
                );
                for row in rows(section, "methods") {
                    let _ = writeln!(text, "- `{}`{}", str_of(row, "name"), gate(row));
                }
            }
            _ => {}
        }
    }
    text
}

#[cfg(test)]
#[path = "api_list_tests.rs"]
mod tests;
