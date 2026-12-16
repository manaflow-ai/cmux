use super::*;

/// What `ls` answers for the daemon's whole list: the sessions `status` and `query` keep (closed
/// ones only when `status` asks for them), newest first, at most `limit`, each as its
/// [`LS_FIELDS`], and how many more there were.
pub(super) fn ls_result(all: &Value, args: &Value) -> Value {
    let status = arg(args, "status");
    let query = arg(args, "query").map(str::to_lowercase);
    let limit = args
        .get("limit")
        .and_then(Value::as_u64)
        .map_or(LS_DEFAULT_LIMIT, |n| (n as usize).clamp(1, LS_MAX_LIMIT));
    let field = |s: &Value, k: &str| s[k].as_str().unwrap_or_default().to_owned();
    let mut rows: Vec<&Value> = all["sessions"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|s| match status {
            Some(want) => s["status"].as_str() == Some(want),
            None => s["status"].as_str() != Some("closed"),
        })
        .filter(|s| {
            query.as_deref().is_none_or(|q| {
                ["name", "title", "peer"].iter().any(|k| field(s, k).to_lowercase().contains(q))
            })
        })
        .collect();
    if rows.is_empty() {
        return ok("No sessions.".to_owned(), json!({"sessions": [], "more": 0}));
    }
    rows.sort_by_key(|s| std::cmp::Reverse(s["updatedAt"].as_u64().unwrap_or(0)));
    let more = rows.len().saturating_sub(limit);
    rows.truncate(limit);
    let mut lines: Vec<String> = rows
        .iter()
        .map(|s| {
            let name = match (s["peer"].as_str(), field(s, "name")) {
                (Some(peer), name) if !peer.is_empty() && !name.contains('/') => {
                    format!("{peer}/{name}")
                }
                (_, name) => name,
            };
            let title = s["title"].as_str().filter(|t| !t.is_empty());
            match title {
                Some(title) => format!("{name}  [{}]  {title}", field(s, "status")),
                None => format!("{name}  [{}]", field(s, "status")),
            }
        })
        .collect();
    if more > 0 {
        lines.push(format!(
            "… {more} more: raise limit (up to {LS_MAX_LIMIT}), narrow with query, or pass status (closed lists the closed ones)."
        ));
    }
    let detail = args.get("detail").and_then(Value::as_bool).unwrap_or(false);
    let extra: &[&str] = if detail { LS_DETAIL_FIELDS } else { &[] };
    let slim: Vec<Value> = rows
        .iter()
        .map(|s| {
            let mut row: serde_json::Map<String, Value> = LS_FIELDS
                .iter()
                .chain(extra)
                .filter_map(|k| {
                    s.get(*k)
                        .filter(|v| !v.is_null() && v.as_str() != Some(""))
                        .map(|v| ((*k).to_owned(), v.clone()))
                })
                .collect();
            if !row.contains_key("agent_link")
                && let Some(link) = crate::workspace_roster::summary_agent_link(s)
            {
                row.insert("agent_link".into(), Value::String(link));
            }
            Value::Object(row)
        })
        .collect();
    ok(lines.join("\n"), json!({"sessions": slim, "more": more}))
}
