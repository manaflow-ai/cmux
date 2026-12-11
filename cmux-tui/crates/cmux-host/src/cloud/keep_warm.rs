//! `cmux machine keep-warm` on a Cloud machine (sans I/O): the agent socket line
//! `{"machine_keep_warm": {"hours", "for"}}`, the op it becomes (`cloud.vm.machine.keep_warm` as
//! this machine's `vm` install, the machine filled in here, never by the caller) and the one reply
//! line.
//!
//! Leo, 2026-11-29: "i hope we keep hill climbing the speed and reliability and the agent being
//! able to know it can just not care about the size of the machine it uses by default, but that it
//! has a few break in case of glass type things if it needs". The platform (cmux-platform
//! `KeepWarm.ts`, `CloudDO.vmMachineKeepWarm`) stores a hold that no idle or backstop pause passes
//! for `hours` (at most 24; 0 ends it), billed at the machine's size while it runs, and writes one
//! break-glass audit row (who, why, until, $/h). A person's pause still pauses it. A person's own
//! verb is `cmux vm keep-warm` (cmux-tui `cli/breakglass.rs`), with that person's token; on the
//! machine no person's token is held, so this one speaks as the machine.

use serde_json::{Map, Value, json};

use super::sender::{Answer, OpRequest};

/// The socket line's key.
pub const REQUEST_KEY: &str = "machine_keep_warm";
/// The platform op.
pub const OP: &str = "cloud.vm.machine.keep_warm";
/// The longest hold the platform takes; a longer ask is refused here so the agent learns it.
pub const MAX_HOURS: f64 = 24.0;

/// One checked ask: the op's params without `machine`.
#[derive(Clone, Debug, PartialEq)]
pub struct KeepWarmAsk(pub Map<String, Value>);

/// The `machine_keep_warm` object of a socket line, checked as the op's schema does.
pub fn check_ask(value: &Value) -> Result<KeepWarmAsk, String> {
    if !value.is_object() {
        return Err("machine_keep_warm must be a JSON object".to_owned());
    }
    let hours = match value.get("hours").and_then(Value::as_f64) {
        Some(h) if (0.0..=MAX_HOURS).contains(&h) => h,
        Some(_) => {
            return Err("machine_keep_warm hours must be from 0 to 24 (0 ends it)".to_owned());
        }
        None => return Err("machine_keep_warm needs hours (0 to 24; 0 ends it)".to_owned()),
    };
    let why = match value.get("for") {
        Some(Value::String(s)) if !s.trim().is_empty() && s.chars().count() <= 500 => s.trim(),
        _ => {
            return Err("machine_keep_warm needs for: what must keep running, 1 to 500 characters"
                .to_owned());
        }
    };
    let mut out = Map::new();
    out.insert("hours".into(), json!(hours));
    out.insert("for".into(), json!(why));
    Ok(KeepWarmAsk(out))
}

/// The op for `machine`, the machine this install speaks for.
pub fn request(ask: &KeepWarmAsk, machine: &str) -> OpRequest {
    let mut params = ask.0.clone();
    params.insert("machine".into(), json!(machine));
    OpRequest { op: OP, params: Value::Object(params), reason: "machine.keep_warm".to_owned() }
}

/// The reply line for the platform's answer: `{ok: true, outcome: kept|ended|refused, message,
/// machine, until?, usd_per_hour?}`, or a refusal with the platform's code.
pub fn reply_for(answer: &Answer) -> Value {
    super::machine_request::reply_named(answer, "keep-warm request")
}

#[cfg(test)]
#[path = "keep_warm_tests.rs"]
mod tests;
