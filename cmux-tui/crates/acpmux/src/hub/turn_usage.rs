//! What a turn cost (hq#1920): the model it ran on and the tokens and cost
//! its harness reported go on its `turn_result`, and into the session's
//! running `totals`, so spend can be added up per session, branch and pull
//! request.
//!
//! Claude Code reports spend as `_meta.claude` on the prompt result
//! (`claude_stdio/inbound.rs`). Its `usage` covers that turn's main loop
//! (not its subagents). Its `cost_usd` is Claude Code's running total for
//! the conversation, subagents included, which it restores on `--resume`
//! and a fork; so a turn's cost is the rise since the last turn
//! (`SessionMeta::harness_cost_usd`). When that rise cannot be told from
//! history (a total that went down, a session with earlier turns and no
//! baseline), the turn records no cost and the next one is measured from it.
//! A failed turn records none either; its spend lands on the next answered
//! turn.
//!
//! ACP harnesses such as Codex, Gemini and Muse report a standard root
//! `usage` object instead; its per-turn counters are copied into the same
//! durable turn fields. Codex's and Gemini's input counts the cached part
//! (their total is input plus output), so the fresh input is what is left of
//! it after the cache's reads and writes, as Claude's `input_tokens` is; the
//! Claude ACP adapter's is already that (`generic_usage`). Missing counters stay
//! absent, so a harness that reports no usage carries only its model.
//!
//! Every token count is the turn's model calls added up, and each call reads
//! the whole context again: a turn of 58 calls whose context ended at 125K
//! read 4.7M, nearly all of it from the prompt cache. That sum is what was
//! billed, not what the context holds, so a turn also records
//! `contextTokens`, the context after its last call (what that call read
//! and wrote: Claude's `_meta.claude.contextTokens`, else the `used` of the
//! last `usage_update`), and Claude's `modelCalls`, how many calls made the
//! sum. Neither goes into the totals.

use super::{Hub, Session, current_model};
use crate::store::TurnUsage;
use serde_json::{Map, Value, json};

/// The `turn_result` field that says its `inputTokens` leaves out the cache's
/// reads and writes (what every turn this acpmux records does).
pub(super) const INPUT_EXCLUDES_CACHE: &str = "inputExcludesCache";

/// A Claude result's token counts (`_meta.claude.usage`), with no cost. The hour-long part of
/// the writes (`cache_creation.ephemeral_1h_input_tokens`, as each call's usage names it) is
/// what prices them at their own tier in the ledger (`crate::pricing`). It is part of
/// `cache_creation_input_tokens`, so it never exceeds it; a payload with the tier but no
/// aggregate counts the aggregate as 0 and records an hour-long count of 0, which is also what
/// `PriceTable::cost` bills for it (#39324 review F2).
fn claude_tokens(claude: &Value) -> TurnUsage {
    let tokens = |key: &str| claude.get("usage")?.get(key)?.as_u64();
    let write = tokens("cache_creation_input_tokens");
    let write_1h = claude
        .pointer("/usage/cache_creation/ephemeral_1h_input_tokens")
        .and_then(Value::as_u64)
        .map(|n| n.min(write.unwrap_or(0)));
    TurnUsage {
        cost_usd: None,
        input_tokens: tokens("input_tokens"),
        output_tokens: tokens("output_tokens"),
        cache_read_tokens: tokens("cache_read_input_tokens"),
        cache_write_tokens: write,
        cache_write_1h_tokens: write_1h,
    }
}

/// The bytes hooks added to the turn's context, as a ledger line (RFD 0179 build 10):
/// `hookBytes`, and by hook event `hookBytesByEvent` (`claude_stdio/hook_bytes.rs`). Apart from
/// the token fields, so a turn that reported no tokens still records them.
pub(super) fn hook_bytes_fields(result: &Value, fields: &mut Map<String, Value>) {
    let Some(hooks) = result.pointer("/_meta/claude/hookBytes") else { return };
    let Some(total) = hooks.get("total").and_then(Value::as_u64).filter(|n| *n > 0) else {
        return;
    };
    fields.insert("hookBytes".into(), json!(total));
    if let Some(by) = hooks.get("byEvent").filter(|b| b.is_object()) {
        fields.insert("hookBytesByEvent".into(), by.clone());
    }
}

/// The turn's `turn_result` fields for a prompt `result` (`model`, then any
/// of `costUsd`, `inputTokens`, `outputTokens`, `cacheReadTokens` and
/// `cacheWriteTokens`, added to the session's totals as the harness reported
/// them (`as_reported`), and `contextTokens`, `modelCalls` and
/// `inputExcludesCache`, which are not), and what the turn spent toward a
/// goal's token budget: its reported input plus its output.
pub(super) fn turn_usage(session: &Session, result: &Value) -> (Map<String, Value>, Option<u64>) {
    let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
    let mut fields = Map::new();
    if let Some(model) = current_model(&meta) {
        fields.insert("model".into(), json!(model));
    }
    let calls;
    let context;
    let mut call_rebuilds = None;
    hook_bytes_fields(result, &mut fields);
    let turn = if let Some(claude) = result.pointer("/_meta/claude") {
        context = claude.get("contextTokens").and_then(Value::as_u64);
        call_rebuilds = claude.get("cacheRebuild").cloned();
        calls = claude.get("modelCalls").and_then(Value::as_u64);
        let mut turn = claude_tokens(claude);
        let running = claude.get("cost_usd").and_then(Value::as_f64);
        if let Some(running) = running.filter(|c| c.is_finite() && *c >= 0.0) {
            match meta.harness_cost_usd {
                // A zeroed total (a crashed process's last result) says nothing: keep the baseline.
                Some(before) if running == 0.0 && before > 0.0 => {}
                Some(before) if running >= before => turn.cost_usd = Some(running - before),
                // A session's first turn: all of the total is its own.
                None if meta.turn_count <= 1 => turn.cost_usd = Some(running),
                // Below the baseline (a process that started over or restored less), or no
                // baseline after earlier turns (an older session, a fork through an earlier
                // turn): this turn's share cannot be told from history, so it records none.
                _ => {}
            }
            if running > 0.0 || meta.harness_cost_usd.is_none() {
                meta.harness_cost_usd = Some(running);
            }
        }
        turn
    } else if let Some(ag) = antigravity_turn_usage(result) {
        context = antigravity_context_tokens(
            ag,
            meta.usage.as_ref().map(crate::store::CompactJson::to_value).as_ref(),
        );
        calls = number_of(ag, &["modelCalls", "model_calls", "calls", "numCalls"]);
        let parsed = generic_usage(Some(ag), meta.input_excludes_cache());
        if parsed.is_empty() {
            generic_usage(result.get("usage"), meta.input_excludes_cache())
        } else {
            parsed
        }
    } else {
        // The context Codex's last call held, read and written (its `usage_update`'s `used`).
        context = meta.usage.as_ref().and_then(|u| u.get_u64("used"));
        calls = None;
        generic_usage(result.get("usage"), meta.input_excludes_cache())
    };
    let reported = as_reported(result, &turn);
    let budget = [reported.input_tokens, reported.output_tokens]
        .into_iter()
        .flatten()
        .reduce(u64::saturating_add);
    if turn.is_empty() {
        return (fields, budget);
    }
    meta.totals.get_or_insert_with(TurnUsage::default).add(&reported);
    // Opt-in usage patterns: the turn's token counts as its harness reported them.
    if let Some(recorder) = cmux_usage_patterns::global().filter(|r| r.enabled()) {
        for (kind, n) in [
            ("input", reported.input_tokens),
            ("output", reported.output_tokens),
            ("cache-read", reported.cache_read_tokens),
            ("cache-write", reported.cache_write_tokens),
        ] {
            if let Some(n) = n {
                recorder.count_n("tokens", kind, n);
            }
        }
    }
    if let Ok(Value::Object(spent)) = serde_json::to_value(&turn) {
        fields.extend(spent);
    }
    // Its `inputTokens` is the fresh input alone, for every harness. An older acpmux stored an
    // ACP harness's (Codex's, Gemini's) input whole, its cached reads in it, and wrote no mark:
    // clients read an unmarked record by its harness (webviews tokenSplit.ts).
    if turn.input_tokens.is_some() {
        fields.insert(INPUT_EXCLUDES_CACHE.into(), Value::Bool(true));
    }
    if let Some(context) = context.filter(|c| *c > 0) {
        fields.insert("contextTokens".into(), json!(context));
    }
    if let Some(calls) = calls.filter(|c| *c > 0) {
        fields.insert("modelCalls".into(), json!(calls));
    }
    // Each call's cache rebuilds, for `cache_rebuild.rs`, which takes the field off again.
    if let Some(rebuilds) = call_rebuilds {
        fields.insert(super::cache_rebuild::CALLS_FIELD.into(), rebuilds);
    }
    (fields, budget)
}

/// The turn's spend with its input as its harness reported it: what the
/// session's `totals` and a goal's token budget (`generic_goal::next_step`,
/// input plus output) have always added up, so neither changes meaning with
/// the record's. An ACP harness's input has the cache's reads in it where it
/// counts them there (Codex, Gemini), while the record's `inputTokens` is the
/// fresh part alone (`generic_usage`, `inputExcludesCache`). Claude Code's
/// (`_meta.claude`) was always its fresh input.
fn as_reported(result: &Value, turn: &TurnUsage) -> TurnUsage {
    let mut reported = turn.clone();
    if result.pointer("/_meta/claude").is_none() {
        reported.input_tokens = antigravity_turn_usage(result)
            .and_then(reported_input)
            .or_else(|| result.get("usage").and_then(reported_input));
    }
    reported
}

/// An ACP usage's input as its harness reported it (`generic_usage` takes it
/// from the same keys).
fn reported_input(usage: &Value) -> Option<u64> {
    ["inputTokens", "promptTokens", "input_tokens"]
        .iter()
        .find_map(|key| usage.get(*key).and_then(Value::as_u64))
}

/// Map ACP's provider-neutral prompt result usage to the durable cmux names.
/// Muse uses `promptTokens`/`outputTokens`; Gemini uses `inputTokens`/
/// `outputTokens`; accepting both keeps the adapter boundary provider-neutral.
///
/// The record's input is the fresh part alone. Codex's and Gemini's ACP input
/// counts the cache's reads (their `totalTokens` is input plus output), the
/// Claude ACP adapter's leaves them out (its `totalTokens` adds them on): a
/// `totalTokens` that holds the cache past input, output and thought says the
/// input left it out, one that does not says it is in. A usage with no total
/// is read by its harness (`fresh_harness`, `SessionMeta::input_excludes_cache`).
fn generic_usage(usage: Option<&Value>, fresh_harness: bool) -> TurnUsage {
    let Some(usage) = usage else { return TurnUsage::default() };
    let number =
        |keys: &[&str]| keys.iter().find_map(|key| usage.get(*key).and_then(Value::as_u64));
    let input = reported_input(usage);
    let output = number(&["outputTokens", "output_tokens"]).or_else(|| {
        number(&["totalTokens", "total_tokens"])
            .zip(input)
            .map(|(total, input)| total.saturating_sub(input))
    });
    let cost = usage
        .get("costUsd")
        .and_then(Value::as_f64)
        .or_else(|| usage.get("cost").and_then(|v| v.get("amount")).and_then(Value::as_f64))
        .filter(|v| v.is_finite() && *v >= 0.0);
    let cache_read =
        number(&["cacheReadTokens", "cachedReadTokens", "cachedTokens", "cache_read_input_tokens"]);
    let cache_write =
        number(&["cacheWriteTokens", "cachedWriteTokens", "cache_creation_input_tokens"]);
    let cached = cache_read.unwrap_or(0).saturating_add(cache_write.unwrap_or(0));
    let total = number(&["totalTokens", "total_tokens"]);
    let thought = number(&["thoughtTokens", "thoughtsTokens", "reasoningTokens"]).unwrap_or(0);
    let fresh = match (total, input) {
        (Some(total), Some(input)) if cached > 0 => {
            let apart = input
                .saturating_add(output.unwrap_or(0))
                .saturating_add(thought)
                .saturating_add(cached);
            total >= apart
        }
        _ => fresh_harness,
    };
    TurnUsage {
        cost_usd: cost,
        input_tokens: if fresh { input } else { input.map(|input| input.saturating_sub(cached)) },
        output_tokens: output,
        cache_read_tokens: cache_read,
        cache_write_tokens: cache_write,
        cache_write_1h_tokens: None,
    }
}

/// Antigravity's per-turn usage object from a `session/prompt` result (`_meta.antigravity.turnUsage`,
/// falling back to `_meta.antigravity.usage`).
pub(super) fn antigravity_turn_usage(result: &Value) -> Option<&Value> {
    result
        .pointer("/_meta/antigravity/turnUsage")
        .filter(|v| v.is_object())
        .or_else(|| result.pointer("/_meta/antigravity/usage").filter(|v| v.is_object()))
}

fn number_of(obj: &Value, keys: &[&str]) -> Option<u64> {
    keys.iter().find_map(|key| obj.get(*key).and_then(Value::as_u64))
}

fn antigravity_context_tokens(ag: &Value, existing_usage: Option<&Value>) -> Option<u64> {
    number_of(ag, &["contextTokens", "context_tokens", "used", "contextUsed"])
        .or_else(|| existing_usage.and_then(|u| u.get("used")).and_then(Value::as_u64))
        .or_else(|| reported_input(ag))
}

fn antigravity_context_window(ag: &Value, existing_usage: Option<&Value>) -> Option<u64> {
    number_of(ag, &["contextWindow", "context_window", "size", "maxContextTokens", "windowSize"])
        .or_else(|| existing_usage.and_then(|u| u.get("size")).and_then(Value::as_u64))
}

/// Synthetic `usage_update` and `compaction` updates derived from Antigravity's
/// `_meta.antigravity.turnUsage` / `_meta.antigravity.compaction` on a prompt result.
pub(super) struct AntigravityTurnSignals {
    pub usage_update: Option<Value>,
    pub compaction: Option<Value>,
}

pub(super) fn antigravity_turn_signals(
    result: &Value,
    existing_usage: Option<&Value>,
) -> AntigravityTurnSignals {
    let ag = antigravity_turn_usage(result);
    let ag_meta = result.pointer("/_meta/antigravity").filter(|v| v.is_object());

    let usage_update = ag.and_then(|u| {
        let used = antigravity_context_tokens(u, None)?;
        let mut update = json!({
            "sessionUpdate": "usage_update",
            "used": used,
        });
        if let Some(size) = antigravity_context_window(u, existing_usage)
            && let Some(obj) = update.as_object_mut()
        {
            obj.insert("size".into(), json!(size));
        }
        Some(update)
    });

    let compaction_obj = ag
        .and_then(|u| u.get("compaction"))
        .filter(|v| v.is_object())
        .or_else(|| ag_meta.and_then(|m| m.get("compaction")).filter(|v| v.is_object()));
    let compacted_flag = ag
        .and_then(|u| u.get("compacted").and_then(Value::as_bool))
        .or_else(|| ag_meta.and_then(|m| m.get("compacted").and_then(Value::as_bool)))
        .or_else(|| {
            ag.and_then(|u| number_of(u, &["compactionCount", "compactions"])).map(|n| n > 0)
        })
        .unwrap_or(false);

    let compaction = if compacted_flag || compaction_obj.is_some() {
        let mut update = json!({
            "sessionUpdate": "compaction",
            "state": "completed",
            "trigger": "auto",
        });
        if let Some(obj) = update.as_object_mut() {
            if let Some(c) = compaction_obj {
                if let Some(trigger) = c.get("trigger").and_then(Value::as_str) {
                    obj.insert("trigger".into(), json!(trigger));
                }
                if let Some(pre) = number_of(c, &["preTokens", "pre_tokens"]) {
                    obj.insert("preTokens".into(), json!(pre));
                }
                if let Some(post) = number_of(c, &["postTokens", "post_tokens"]) {
                    obj.insert("postTokens".into(), json!(post));
                }
            }
            if !obj.contains_key("preTokens")
                && let Some(pre) = ag.and_then(|u| number_of(u, &["preTokens", "pre_tokens"]))
            {
                obj.insert("preTokens".into(), json!(pre));
            }
            if !obj.contains_key("postTokens")
                && let Some(post) = ag
                    .and_then(|u| number_of(u, &["postTokens", "post_tokens"]))
                    .or_else(|| ag.and_then(|u| antigravity_context_tokens(u, None)))
            {
                obj.insert("postTokens".into(), json!(post));
            }
        }
        Some(update)
    } else {
        None
    };

    AntigravityTurnSignals { usage_update, compaction }
}

impl Hub {
    /// Emits context-window `usage_update` and `compaction` records when an Antigravity prompt
    /// result reports `_meta.antigravity.turnUsage` / compaction metadata.
    pub(super) fn emit_antigravity_turn_signals(&self, session: &Session, result: &Value) {
        let existing_usage = session.read_meta(|m| m.usage.clone()).map(|u| u.to_value());
        let signals = antigravity_turn_signals(result, existing_usage.as_ref());
        if let Some(usage_update) = signals.usage_update.as_ref() {
            {
                let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
                meta.usage = Some(crate::store::CompactJson::from_value(usage_update));
            }
            self.save_meta(session);
        }
        if let Some(compaction) = signals.compaction {
            let msg = json!({
                "jsonrpc": "2.0",
                "method": crate::rpc::method::SESSION_UPDATE,
                "params": {"sessionId": session.id, "update": compaction},
            });
            self.append(session, "in", "compaction", msg);
        }
        if let Some(usage_update) = signals.usage_update {
            let msg = json!({
                "jsonrpc": "2.0",
                "method": crate::rpc::method::SESSION_UPDATE,
                "params": {"sessionId": session.id, "update": usage_update},
            });
            self.append(session, "in", "usage_update", msg);
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "turn_usage_tests.rs"]
mod tests;
