use serde_json::{Value, json};

/// A history answer's rows as one `text` of lines (`{start, next, text}`): each unstyled
/// row is one run, so the row's text is its runs joined.
pub(super) fn history_text(mut value: Value) -> Value {
    let Some(rows) = value.get("rows").and_then(Value::as_array) else { return value };
    let text = rows
        .iter()
        .map(|row| {
            row.get("runs")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|run| run.get("text").and_then(Value::as_str))
                .collect::<String>()
        })
        .collect::<Vec<_>>()
        .join("\n");
    if let Some(object) = value.as_object_mut() {
        object.remove("rows");
        object.insert("text".into(), json!(text));
    }
    value
}
