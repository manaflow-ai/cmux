//! How long the CLI and `cmux mcp` wait for an `action.run` whose action takes a `timeoutMs`
//! (`cloud exec --timeout-ms 60000`). The app gives such a run that time plus 10 s
//! (`ActionRunLimit.timed`), so the CLI waits 5 s past that. Only an action whose catalog entry
//! takes `timeoutMs` gets it, bounded by that entry's own maximum, as the app reads it. Before,
//! the CLI gave up at 45 s whatever the command's own limit.

#[cfg(test)]
mod tests;

use std::time::Duration;

use serde_json::{Map, Value};

use super::{READ_TIMEOUT, waiting_run_timeout};

/// The app's slack past `timeoutMs` (10 s) and 5 s for the answer to come back.
const SLACK: Duration = Duration::from_secs(15);

/// A run's timeout: [`waiting`] when it waits for its work (`wait: true`), else the read timeout.
pub(super) fn run_timeout(action: &str, params: &Map<String, Value>) -> Duration {
    if params.get("wait").and_then(Value::as_bool) == Some(true) {
        lengthened(action, params.get("args"))
    } else {
        READ_TIMEOUT
    }
}

/// A waiting run's timeout from its `action.run` params (`cmux mcp`'s action tools).
pub(in crate::cli) fn waiting(action: &str, params: &Value) -> Duration {
    lengthened(action, params.get("args"))
}

/// [`waiting_run_timeout`], lengthened by the run's `timeoutMs` in any spelling the app takes.
fn lengthened(action: &str, args: Option<&Value>) -> Duration {
    let usual = waiting_run_timeout(action);
    let Some(max) = super::super::action_hint::timeout_ms_max(action) else { return usual };
    let asked = args
        .and_then(Value::as_object)
        .and_then(|args| super::super::action_hint::folded_arg(args, "timeoutMs"))
        .and_then(whole_ms)
        .filter(|&ms| ms >= 1);
    asked.map_or(usual, |ms| (Duration::from_millis(ms.min(max)) + SLACK).max(usual))
}

/// A whole number of milliseconds as the app reads one: a JSON integer or whole float, or its
/// text.
fn whole_ms(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| {
            value
                .as_f64()
                .filter(|ms| ms.fract() == 0.0 && *ms >= 0.0 && *ms < 1e15)
                .map(|ms| ms as u64)
        })
        .or_else(|| value.as_str().and_then(|text| text.trim().parse().ok()))
}
