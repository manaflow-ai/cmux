//! The CLI's lines for the host's CPU and RAM budget (`host_pressure.rs`): the
//! `daemon status` host line and the warning a send prints. Warns only.

use serde_json::Value;

/// `daemon status`'s host line from its `host_pressure` (`host_pressure.rs`): the
/// warning when over budget, else the load against its limit. `None` from a daemon
/// that predates it.
pub(crate) fn host_pressure_line(p: &Value) -> Option<String> {
    if let Some(warning) = p.get("warning").and_then(Value::as_str) {
        return Some(warning.to_owned());
    }
    let limit = p.get("cpu_limit_pct").and_then(Value::as_f64)?;
    let busy =
        p.get("cpu_busy_pct").and_then(Value::as_f64).map_or("?".into(), |b| format!("{b:.0}"));
    Some(format!(
        "within budget: CPU {busy}% busy < {limit}% ({} {} cores), memory pressure {}",
        p.get("cores").and_then(Value::as_u64).unwrap_or(0),
        p.get("cores_kind").and_then(Value::as_str).unwrap_or(""),
        p.get("pressure").and_then(Value::as_str).unwrap_or("unknown"),
    ))
}

/// Prints an acceptance's host warning (`host_pressure.warning`) to stderr: the
/// sender learns the target host is over its CPU/RAM budget. Nothing is held. One caller (the
/// session its shell runs in, else the person) hears it once per host per
/// [`WARNING_EVERY_MS`] (W5-S, bench round 4 friction 9, 2026-11-08: the line came on every
/// send, in agents' tool output too, where it costs context). `--json` prints none.
///
/// `done` says what already happened (`Done::Started` for `new`, `Done::Queued` for a send): the
/// line was read as a refusal, and a coordinator who retried a "refused" `acpmux new` got a
/// second, duplicate lane (fs-agent-lane-2, gcp-agent-lane-6, 2026-11-25). The line now says
/// the start or send went through and must not be retried.
pub(crate) fn warn_host_pressure(accepted: &Value, done: Done) {
    let Some(line) = accepted.pointer("/host_pressure/warning").and_then(Value::as_str) else {
        return;
    };
    let caller = std::env::var("ACPMUX_SESSION_ID").ok().filter(|id| !id.trim().is_empty());
    let dir = crate::config::home().join("host-warnings");
    if warning_due(&dir, caller.as_deref().unwrap_or("person"), line, crate::store::now_ms()) {
        eprintln!("{}", warning_text(line, done));
    }
}

/// What went through before an over-budget line is printed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Done {
    /// `new`: the session exists and its first prompt is queued.
    Started,
    /// A send: the prompt is queued.
    Queued,
}

/// `line` with what already happened after it: a warning, never a refusal.
pub(crate) fn warning_text(line: &str, done: Done) -> String {
    let what = match done {
        Done::Started => "the session started anyway (do not start it again)",
        Done::Queued => "the prompt was queued anyway",
    };
    format!("{line} (warning only, nothing refused: {what})")
}

/// How long one caller hears no second over-budget line for the same host.
pub(crate) const WARNING_EVERY_MS: u64 = 10 * 60 * 1000;

/// Whether `caller` is due `warning` (a `host-budget: HOST over ...` line) at `now_ms`: not when
/// it heard one for the same host less than [`WARNING_EVERY_MS`] ago. The time it is due is kept
/// in `dir`, one small file per caller and host; a file that cannot be read or written makes
/// the line due (a warning lost is worse than one repeated). Only `dir` itself is made, owner
/// only, never a missing parent (the acpmux home: review of #39057).
pub(crate) fn warning_due(dir: &std::path::Path, caller: &str, warning: &str, now_ms: u64) -> bool {
    let host = warning
        .strip_prefix("host-budget: ")
        .and_then(|rest| rest.split_whitespace().next())
        .unwrap_or(warning);
    let file = dir.join(format!("{:016x}", fnv1a([caller, host])));
    let last = std::fs::read_to_string(&file).ok().and_then(|t| t.trim().parse::<u64>().ok());
    if last.is_some_and(|at| now_ms.saturating_sub(at) <= WARNING_EVERY_MS) {
        return false;
    }
    let made = match crate::home_fs::create_dir(dir, 0o700) {
        Err(e) if e.kind() != std::io::ErrorKind::AlreadyExists => Err(e),
        _ => Ok(()),
    };
    let _ = made.and_then(|()| crate::home_fs::write(&file, now_ms.to_string()));
    true
}

/// FNV-1a (64-bit) of `parts`, each ended by a zero byte: a file name that stays the same across
/// Rust versions and processes, unlike `DefaultHasher`, whose algorithm std may change.
fn fnv1a<const N: usize>(parts: [&str; N]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in parts.iter().flat_map(|p| p.bytes().chain([0])) {
        hash = (hash ^ u64::from(byte)).wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

/// The most stdin `machine verdict` reads: a fleet's readings fit many times over.
const MAX_VERDICT_INPUT: u64 = 4 << 20;

/// `acpmux machine verdict`: the shadow admission verdict for each set of host
/// readings on stdin (`cmux_host_budget::shadow_verdict`), printed as JSON. One
/// object in gives one verdict; an array gives an array, in order. A reading
/// without `now_ms` is judged at this machine's clock.
pub(crate) fn verdict_stdin() -> anyhow::Result<()> {
    use std::io::Read as _;
    let mut text = String::new();
    std::io::stdin().take(MAX_VERDICT_INPUT + 1).read_to_string(&mut text)?;
    if text.len() as u64 > MAX_VERDICT_INPUT {
        anyhow::bail!("machine verdict: stdin is over {} MiB", MAX_VERDICT_INPUT >> 20);
    }
    let out = verdicts_for(&text, crate::store::now_ms())?;
    crate::output::print_json(&out);
    Ok(())
}

/// The verdicts for `text` (one inputs object or an array), with `now_ms`
/// filled in from `now` where it is left out.
pub(crate) fn verdicts_for(text: &str, now: u64) -> anyhow::Result<Value> {
    use crate::host_pressure::{ShadowInputs, shadow_verdict};
    let judge = |v: Value| -> anyhow::Result<Value> {
        let mut inputs: ShadowInputs = serde_json::from_value(v)
            .map_err(|e| anyhow::anyhow!("machine verdict: not a host's readings: {e}"))?;
        inputs.now_ms = inputs.now_ms.or(Some(now));
        Ok(serde_json::to_value(shadow_verdict(&inputs))?)
    };
    let input: Value = serde_json::from_str(text)
        .map_err(|e| anyhow::anyhow!("machine verdict: stdin is not JSON: {e}"))?;
    match input {
        Value::Array(items) => {
            Ok(Value::Array(items.into_iter().map(judge).collect::<anyhow::Result<_>>()?))
        }
        one => judge(one),
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "host_budget_tests.rs"]
mod tests;
