use super::*;

/// Page whole objects, never silently truncate relationship arrays inside an
/// object. MCP's shared size limiter can shrink `items` and advance the cursor.
pub(in crate::cli) fn snapshot_page(mut snapshot: Value, offset: usize, limit: usize) -> Value {
    let Some(object) = snapshot.as_object_mut() else {
        return snapshot;
    };
    let mut items = Vec::new();
    let mut total = 0;
    for (collection, kind) in [
        ("windows", "window"),
        ("workspaces", "workspace"),
        ("screens", "screen"),
        ("panes", "pane"),
        ("tabs", "tab"),
        ("terminals", "terminal"),
        ("browsers", "browser"),
    ] {
        if let Some(Value::Array(values)) = object.remove(collection) {
            for value in values {
                if total >= offset && items.len() < limit {
                    items.push(json!({"kind": kind, "value": value}));
                }
                total += 1;
            }
        }
    }
    let returned = items.len();
    let next = offset.saturating_add(returned);
    snapshot.set("items", Value::Array(items));
    snapshot.set("offset", json!(offset));
    snapshot.set("limit", json!(limit));
    snapshot.set("total", json!(total));
    snapshot.set("returned", json!(returned));
    snapshot.set("next_offset", if next < total { json!(next) } else { Value::Null });
    snapshot.set("truncated", json!(offset > 0 || next < total));
    snapshot
}

pub(in crate::cli) fn snapshot_error(snapshot: &Value) -> Option<Value> {
    (snapshot["sources"]["daemon"]["available"] == false
        && snapshot["sources"]["app"]["available"] == false)
        .then(|| {
            json!({
                "code": "agents.unavailable",
                "message": "neither the cmux app nor its session daemon answered",
                "details": snapshot["sources"],
                "retryable": true,
            })
        })
}
