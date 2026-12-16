use super::*;

/// `machine echo`'s one line: `NAME: N round trips, p50 X ms, p95 Y ms, p99 Z ms (open W ms, PATHS)`.
pub(super) fn echo_line(v: &Value) -> String {
    let f = |k: &str| v[k].as_f64().map_or("?".to_owned(), |n| format!("{n:.1}"));
    let paths: Vec<&str> =
        v["paths"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
    format!(
        "{}: {} round trips, p50 {} ms, p95 {} ms, p99 {} ms (open {} ms, {})",
        v["machine"].as_str().unwrap_or("?"),
        v["count"],
        f("p50Ms"),
        f("p95Ms"),
        f("p99Ms"),
        f("openMs"),
        if paths.is_empty() { "no kept circuit".to_owned() } else { paths.join(", ") }
    )
}
