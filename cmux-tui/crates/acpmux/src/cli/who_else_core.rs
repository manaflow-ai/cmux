//! Pure `who-else` duration parser and text formatter shared between `acpmux_mcp_who_else` and
//! `acpmux-cli`'s `who_else`.

use anyhow::Result;
use serde_json::Value;

/// `30m`, `6h`, `2d`, `90s` or bare seconds, as ms.
pub fn duration_ms(text: &str) -> Result<u64> {
    let text = text.trim();
    let (n, unit) = text.split_at(text.find(|c: char| !c.is_ascii_digit()).unwrap_or(text.len()));
    let n: u64 =
        n.parse().map_err(|_| anyhow::anyhow!("--since: {text:?} is not like 30m, 6h or 2d"))?;
    let per_unit: u64 = match unit {
        "" | "s" => 1,
        "m" => 60,
        "h" => 3600,
        "d" => 86_400,
        _ => anyhow::bail!("--since: {text:?} is not like 30m, 6h or 2d"),
    };
    n.checked_mul(per_unit)
        .and_then(|secs| secs.checked_mul(1000))
        .ok_or_else(|| anyhow::anyhow!("--since: {text:?} is too long"))
}

/// What `who-else` prints for an answer.
pub fn text(answer: &Value) -> String {
    let list = |k: &str| answer.get(k).and_then(Value::as_array).into_iter().flatten();
    let rows: Vec<&Value> = list("sessions").collect();
    let mut out = String::new();
    if rows.is_empty() {
        out.push_str("No other session works on these.\n");
    } else {
        for line in list("lines").filter_map(Value::as_str) {
            out.push_str(line);
            out.push('\n');
        }
        if let Some(more) = answer.get("more").and_then(Value::as_u64).filter(|n| *n > 0) {
            out.push_str(&format!("+{more} more (--json lists the first 50 in full)\n"));
        }
    }
    for u in list("unreached") {
        let field = |k: &str| u.get(k).and_then(Value::as_str);
        let host = field("host").unwrap_or("?");
        out.push_str(&format!("(not asked: {host}: {})\n", field("error").unwrap_or("")));
    }
    out
}
