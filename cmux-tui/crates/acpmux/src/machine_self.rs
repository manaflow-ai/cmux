//! This Cloud machine's own record, as `cmux machine info` and the `machine_info` tool show it:
//! name, size, state, idle pause and rate, read by the machine itself.
//!
//! Leo, 2026-12-01: "one of the big advantages that we have is that we can allow the agent that's
//! inside our VMs to know where they are, what they can do, what capabilities there are, and they
//! can manually resize themselves if they want".
//!
//! The ask goes over this machine's agent socket as `{"machine_self": {}}`; cmux-host
//! (`cloud/machine_self.rs`) sends `cloud.vm.self.get` as the machine's own `vm` install, which
//! the platform answers for its own bound machine only. Here: the line, and the one-line reading.

use serde_json::{Value, json};

/// The agent socket line.
pub fn ask_line() -> Value {
    json!({ (cmux_host::cloud::machine_self::REQUEST_KEY): {} })
}

/// The agent's reply as the `cloud` part of `machine_info`: the record, or why there is none.
pub fn part(reply: &Value) -> Value {
    if reply.get("ok") == Some(&json!(true))
        && let Some(machine) = reply.get("machine").filter(|m| m.is_object())
    {
        return machine.clone();
    }
    let code =
        reply.pointer("/error/code").and_then(Value::as_str).unwrap_or("machine.unavailable");
    let message = reply.pointer("/error/message").and_then(Value::as_str).unwrap_or("no record");
    json!({"unavailable": format!("{code}: {message}")})
}

fn gib(mb: i64) -> String {
    let gib = mb as f64 / 1024.0;
    if gib.fract() == 0.0 { format!("{gib:.0}") } else { format!("{gib:.1}") }
}

/// One line for a person or an agent: "This Cloud machine: dev (vm_1), hostname cmux-1, 8 vCPU, 16 GiB RAM,
/// 64 GiB disk, running; pauses after 15 min idle; $0.40/h while it runs."
pub fn line(part: &Value) -> String {
    if let Some(why) = part.get("unavailable").and_then(Value::as_str) {
        return format!("This Cloud machine's record could not be read ({why}).");
    }
    let id = part.get("id").and_then(Value::as_str).unwrap_or("?");
    let named = match part.get("name").and_then(Value::as_str) {
        Some(name) if !name.is_empty() => format!("{name} ({id})"),
        _ => id.to_owned(),
    };
    let mut parts = vec![named];
    // Each machine's own hostname (cmux-host `cloud/hostname.rs`), so machines tell apart.
    if let Some(host) = part.get("hostname").and_then(Value::as_str).filter(|h| !h.is_empty()) {
        parts.push(format!("hostname {host}"));
    }
    let size = |k: &str| part.pointer(&format!("/size/{k}")).and_then(Value::as_i64);
    if let Some(cpu) = size("cpu") {
        parts.push(format!("{cpu} vCPU"));
    }
    if let Some(mb) = size("memory_mb") {
        parts.push(format!("{} GiB RAM", gib(mb)));
    }
    if let Some(mb) = size("disk_mb") {
        parts.push(format!("{} GiB disk", gib(mb)));
    }
    if let Some(status) = part.get("status").and_then(Value::as_str) {
        parts.push(status.to_owned());
    }
    let mut text = format!("This Cloud machine: {}", parts.join(", "));
    if part.get("keep") == Some(&json!(true)) {
        text.push_str("; kept awake");
    } else if let Some(idle) = part.pointer("/idle_policy/idle_seconds").and_then(Value::as_i64)
        && idle > 0
    {
        text.push_str(&format!("; pauses after {} min idle", (idle + 59) / 60));
    }
    if let Some(rate) = part.get("hourly_rate_usd").and_then(Value::as_f64) {
        text.push_str(&format!("; ${rate:.2}/h while it runs"));
    }
    text.push('.');
    text
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "machine_self_tests.rs"]
mod tests;
