//! Per-call prompt cache rebuild accounting shared between `acpmux-claude-stdio` and `acpmux`.

use serde_json::{Value, json};
use std::collections::BTreeMap;

/// A previous context below this is cheap to write again; not worth flagging.
pub const MIN_CONTEXT: u64 = 20_000;
/// A context this share of the previous one or less was compacted.
pub const COMPACTED: f64 = 0.6;
/// Seconds past which an hour-long cache is mostly gone (measured: 69% of requests 35-60 min after
/// the last miss; the 2026-11-22 finding's idle-gap curve).
pub const IDLE_1H_S: u64 = 35 * 60;
/// Seconds past which a 5-minute cache is gone.
pub const IDLE_5M_S: u64 = 5 * 60;

/// The tokens a call or turn wrote again that it could have read: the context before it was
/// `previous`, it ended (or sent) `context`, and it wrote `written`. None when it was warm, or the
/// context is too small to flag.
pub fn rebuilt(previous: u64, context: u64, written: u64) -> Option<u64> {
    let r = written.saturating_sub(context.saturating_sub(previous)).min(previous);
    (previous >= MIN_CONTEXT && r >= previous / 2).then_some(r)
}

/// One turn's main-loop calls that wrote again a context they could have read.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct CallRebuilds {
    pub tokens: u64,
    /// The hour-long share of `tokens`, by each call's own tier split.
    pub tokens_1h: u64,
    pub by_cause: BTreeMap<&'static str, u64>,
    /// The longest gap before a call that rebuilt for `idle`.
    pub idle_ms: u64,
}

impl CallRebuilds {
    /// A main-loop call found `previous` tokens left by the call before, `gap_ms` after it
    /// started, and sent a prompt of `prompt` tokens, of which it wrote `written` (`written_1h`
    /// of them hour-long), with `compacted` a compaction since.
    pub fn call(
        &mut self,
        previous: u64,
        prompt: u64,
        (written, written_1h): (u64, u64),
        gap_ms: u64,
        compacted: bool,
    ) {
        let Some(r) = rebuilt(previous, prompt, written) else { return };
        let hour = written_1h.min(written).saturating_mul(2) > written;
        let idle_after_ms = 1000 * if hour { IDLE_1H_S } else { IDLE_5M_S };
        let cause = if compacted {
            "compaction"
        } else if gap_ms >= idle_after_ms {
            self.idle_ms = self.idle_ms.max(gap_ms);
            "idle"
        } else {
            "prefix"
        };
        let r_1h = (r as u128 * written_1h.min(written) as u128)
            .checked_div(written as u128)
            .unwrap_or(0) as u64;
        self.tokens = self.tokens.saturating_add(r);
        self.tokens_1h = self.tokens_1h.saturating_add(r_1h);
        *self.by_cause.entry(cause).or_default() += r;
    }

    /// The turn's `_meta.claude.cacheRebuild`: its tokens, their hour-long share, the cause with
    /// the most tokens, and the longest idle gap in seconds.
    pub fn to_json(&self) -> Value {
        let cause = self.by_cause.iter().max_by_key(|(_, n)| **n).map(|(c, _)| *c);
        json!({"tokens": self.tokens, "tokens1h": self.tokens_1h, "cause": cause,
               "idleSeconds": self.idle_ms / 1000})
    }
}
