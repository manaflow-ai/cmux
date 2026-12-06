//! Small pure CLI parsing and formatting helpers shared with `acpmux` core (`resolve`,
//! `acpmux_mcp`, `ls_far`, `watch_core`, `race_core`) and `acpmux-cli`.

use crate::cli::errors::{AppError, Code};
use anyhow::Result;

/// Expand `@` / `current` / `--current` to `ACPMUX_SESSION_ID`.
pub fn expand_session_key(key: &str) -> Result<String> {
    if key == "@" || key == "current" || key == "--current" {
        return std::env::var("ACPMUX_SESSION_ID").map_err(|_| {
            AppError::new(
                Code::NoSession,
                "no_current_session",
                "no current session: ACPMUX_SESSION_ID is not set (are you running inside an acpmux session?)",
            )
            .into()
        });
    }
    Ok(key.to_owned())
}

/// `HARNESS[/MODEL]` with bundled-catalog model canonicalization (printing rewrites to stderr).
pub fn split_target(spec: &str) -> (String, Option<String>) {
    let (harness, model) = split_target_raw(spec);
    let model = model.map(|m| match canonical_cli_model(&harness, &m) {
        Some(canonical) => {
            eprintln!("{}", canonical.line());
            canonical.model
        }
        None => m,
    });
    (harness, model)
}

/// `HARNESS[/MODEL]` as written.
pub fn split_target_raw(spec: &str) -> (String, Option<String>) {
    match spec.split_once('/') {
        Some((h, m)) if !m.is_empty() => (h.to_owned(), Some(m.to_owned())),
        Some((h, _)) => (h.to_owned(), None),
        None => (spec.to_owned(), None),
    }
}

/// `model` for `harness` as the bundled catalog names it, when that is a rewrite.
pub fn canonical_cli_model(harness: &str, model: &str) -> Option<crate::model_catalog::Canonical> {
    let entry = crate::model_catalog::bundled_harness(harness)?;
    crate::model_catalog::canonical_model(&entry, model).ok().filter(|c| c.changed())
}

/// Parse a compound duration such as `30m`, `1h30m`, `24h`, `2d`, `1w` into milliseconds.
pub fn parse_duration_ms(text: &str) -> Result<u64> {
    let mut rest = text.trim();
    let mut total = 0u64;
    if rest.is_empty() {
        return Err(AppError::usage("--since requires a duration such as 30m or 24h").into());
    }
    while !rest.is_empty() {
        let digits = rest.len() - rest.trim_start_matches(|c: char| c.is_ascii_digit()).len();
        if digits == 0 {
            return Err(AppError::usage(format!(
                "invalid --since duration {text:?}; use values such as 30m or 24h"
            ))
            .into());
        }
        let (number_text, after_number) = rest.split_at_checked(digits).unwrap_or((rest, ""));
        let number: u64 = number_text.parse().map_err(|_| {
            AppError::usage(format!(
                "invalid --since duration {text:?}; use values such as 30m or 24h"
            ))
        })?;
        rest = after_number;
        let unit_len = rest.chars().next().map_or(0, char::len_utf8);
        let unit = rest.get(..unit_len).unwrap_or("");
        let multiplier = match unit {
            "s" => 1_000,
            "m" => 60_000,
            "h" => 3_600_000,
            "d" => 86_400_000,
            "w" => 604_800_000,
            _ => {
                return Err(AppError::usage(format!(
                    "invalid --since duration {text:?}; use values such as 30m or 24h"
                ))
                .into());
            }
        };
        total = total
            .checked_add(number.checked_mul(multiplier).ok_or_else(|| {
                AppError::usage(format!("--since duration {text:?} is too large"))
            })?)
            .ok_or_else(|| AppError::usage(format!("--since duration {text:?} is too large")))?;
        rest = rest.get(unit_len..).unwrap_or("");
    }
    if total == 0 {
        return Err(AppError::usage("--since duration must be greater than zero").into());
    }
    Ok(total)
}

/// Compact elapsed time between `at` and `now` (in ms): `12s`, `5m`, `3h`, `2d`.
pub fn ago(now: u64, at: u64) -> String {
    let s = now.saturating_sub(at) / 1000;
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m", s / 60),
        3600..86_400 => format!("{}h", s / 3600),
        _ => format!("{}d", s / 86_400),
    }
}

/// Replaces read/search/fetch tool outputs with a placeholder in streamed CLI events.
#[derive(Default)]
pub struct ReadSuppressor {
    read_ids: std::collections::HashSet<String>,
}

impl ReadSuppressor {
    pub fn apply(&mut self, mut e: serde_json::Value) -> serde_json::Value {
        use serde_json::{Value, json};
        let kind = e.get("kind").and_then(Value::as_str).unwrap_or("").to_owned();
        let placeholder = "[read output suppressed]";
        if kind == "tool_call" || kind == "tool_call_update" {
            let id = e
                .pointer("/msg/params/update/toolCallId")
                .and_then(Value::as_str)
                .map(str::to_owned);
            let is_read_kind = e
                .pointer("/msg/params/update/kind")
                .and_then(Value::as_str)
                .map(|k| matches!(k, "read" | "search" | "fetch"))
                .unwrap_or(false);
            if is_read_kind && let Some(id) = &id {
                self.read_ids.insert(id.clone());
            }
            let is_read =
                is_read_kind || id.as_ref().map(|i| self.read_ids.contains(i)).unwrap_or(false);
            if is_read && let Some(u) = e.pointer_mut("/msg/params/update") {
                if u.get("content").is_some() {
                    u["content"] = json!([{"type": "content", "content": {"type": "text", "text": placeholder}}]);
                }
                if u.get("rawOutput").is_some() {
                    u["rawOutput"] = json!(placeholder);
                }
            }
        } else if kind == "claude.user" && e.pointer("/msg/tool_use_result/file").is_some() {
            if let Some(f) = e.pointer_mut("/msg/tool_use_result/file")
                && f.get("content").is_some()
            {
                f["content"] = json!(placeholder);
            }
            if let Some(arr) = e.pointer_mut("/msg/message/content").and_then(Value::as_array_mut) {
                for c in arr {
                    if c.get("content").is_some() {
                        c["content"] = json!(placeholder);
                    }
                }
            }
        }
        e
    }

    /// The same for the params of a live `session/update` notification,
    /// which carry the update without the event envelope.
    pub fn apply_update(&mut self, params: serde_json::Value) -> serde_json::Value {
        use serde_json::{Value, json};
        let kind = params.pointer("/update/sessionUpdate").cloned().unwrap_or(Value::Null);
        let mut e = self.apply(json!({"kind": kind, "msg": {"params": params}}));
        e.pointer_mut("/msg/params").map(Value::take).unwrap_or(Value::Null)
    }
}
