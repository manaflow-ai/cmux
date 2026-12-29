//! Cache rebuild state and cost attribution (`acpmux_store::cache_rebuild::CacheRebuildState`).

pub use acpmux_store::cache_rebuild::{CacheRebuildState, LastTurnCache};

use serde_json::{Map, Value, json};

pub use acpmux_claude_stdio::cache_rebuild::CallRebuilds;
pub use acpmux_claude_stdio::cache_rebuild::{COMPACTED, IDLE_1H_S, IDLE_5M_S, rebuilt};



/// The `turn_result` field a Claude turn's per-call count rides in to `rebuild_fields` (not kept).
pub const CALLS_FIELD: &str = "callCacheRebuild";

fn usd(x: f64) -> f64 {
    (x * 1e6).round() / 1e6
}

/// The rebuild fields for a turn whose `turn_result` fields are `fields`, ended at `now_ms`, with
/// the session's state before it `state`. Returns them and the state after it.
pub fn rebuild_fields(
    fields: &Map<String, Value>,
    now_ms: u64,
    state: CacheRebuildState,
) -> (Map<String, Value>, CacheRebuildState) {
    let n = |key: &str| fields.get(key).and_then(Value::as_u64);
    let mut out = Map::new();
    let mut next = state;
    let Some(context) = n("contextTokens") else {
        return (out, next);
    };
    next.last = Some(LastTurnCache { context_tokens: context, ended_ms: now_ms });
    let written = n("cacheWriteTokens").unwrap_or(0);
    let written_1h = n("cacheWrite1hTokens").unwrap_or(0).min(written);
    // The turn rule: (tokens, hour-long share, cause, idle seconds).
    let by_turn = state.last.and_then(|prev| {
        let p = prev.context_tokens;
        let rebuilt = rebuilt(p, context, written)?;
        let share_1h = if written == 0 { 0.0 } else { written_1h as f64 / written as f64 };
        let gap_s = now_ms.saturating_sub(prev.ended_ms) / 1000;
        let idle_after = if share_1h > 0.5 { IDLE_1H_S } else { IDLE_5M_S };
        let cause = if (context as f64) < COMPACTED * p as f64 {
            "compaction"
        } else if gap_s >= idle_after {
            "idle"
        } else {
            "prefix"
        };
        Some((rebuilt, share_1h, cause.to_owned(), gap_s))
    });
    // The per-call count, when the harness named each call's usage.
    let by_call = fields.get(CALLS_FIELD).and_then(|c| {
        let tokens = c.get("tokens").and_then(Value::as_u64).filter(|t| *t > 0)?;
        let t_1h = c.get("tokens1h").and_then(Value::as_u64).unwrap_or(0).min(tokens);
        let cause = c.get("cause").and_then(Value::as_str).unwrap_or("prefix").to_owned();
        let idle_s = c.get("idleSeconds").and_then(Value::as_u64).unwrap_or(0);
        Some((tokens, t_1h as f64 / tokens as f64, cause, idle_s))
    });
    let best = match (by_turn, by_call) {
        (Some(t), Some(c)) => Some(if c.0 >= t.0 { c } else { t }),
        (t, c) => t.or(c),
    };
    let Some((rebuilt, share_1h, cause, gap_s)) = best else {
        return (out, next);
    };
    out.insert("cacheRebuildTokens".into(), json!(rebuilt));
    out.insert("cacheRebuildCause".into(), json!(cause));
    out.insert("cacheIdleSeconds".into(), json!(gap_s));
    let price = fields
        .get("model")
        .and_then(Value::as_str)
        .and_then(|m| crate::pricing::table().lookup(m))
        .map(|(_, p)| p);
    if let Some(p) = price {
        let write_rate =
            share_1h * p.cache_write_1h_rate() + (1.0 - share_1h) * p.cache_write.unwrap_or(0.0);
        let read_rate = p.cache_read.unwrap_or(p.input);
        let waste = (rebuilt as f64 * (write_rate - read_rate) / 1e6).max(0.0);
        let total = state.total_usd.unwrap_or(0.0) + waste;
        out.insert("cacheRebuildUsd".into(), json!(usd(waste)));
        out.insert("sessionCacheRebuildUsd".into(), json!(usd(total)));
        next.total_usd = Some(total);
    }
    (out, next)
}
