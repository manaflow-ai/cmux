//! `cmux machine replace` on a Cloud machine (sans I/O): the agent socket line
//! `{"machine_replace": {"for"}}`, the op it becomes (`cloud.vm.machine.replace` as this
//! machine's `vm` install, the machine filled in here, never by the caller) and the one reply
//! line.
//!
//! Leo, 2026-11-29: "i hope we keep hill climbing the speed and reliability and the agent being
//! able to know it can just not care about the size of the machine it uses by default, but that
//! it has a few break in case of glass type things if it needs". RFD 0214 sections 9 and 13.
//! The platform makes a fresh VM from this machine's disk at the same size, then stops this one
//! (kept, not deleted); the reply names the new machine. This session ends with the old VM.

use serde_json::{Map, Value, json};

use super::github::refusal;
use super::sender::{Answer, OpRequest};

/// The socket line's key.
pub const REQUEST_KEY: &str = "machine_replace";
/// The platform op.
pub const OP: &str = "cloud.vm.machine.replace";

/// One checked ask: the op's params without `machine`.
#[derive(Clone, Debug, PartialEq)]
pub struct ReplaceAsk(pub Map<String, Value>);

/// The `machine_replace` object of a socket line, checked as the op's schema does.
pub fn check_ask(value: &Value) -> Result<ReplaceAsk, String> {
    if !value.is_object() {
        return Err("machine_replace must be a JSON object".to_owned());
    }
    let why = match value.get("for") {
        Some(Value::String(s)) if !s.trim().is_empty() && s.trim().chars().count() <= 500 => {
            s.trim().to_owned()
        }
        None | Some(Value::Null) => {
            return Err("machine_replace needs for: what is wedged on this machine".to_owned());
        }
        Some(_) => return Err("machine_replace for must be text of 1 to 500 characters".to_owned()),
    };
    let mut out = Map::new();
    out.insert("for".into(), json!(why));
    Ok(ReplaceAsk(out))
}

/// The op for `machine`, the machine this install speaks for.
pub fn request(ask: &ReplaceAsk, machine: &str) -> OpRequest {
    let mut params = ask.0.clone();
    params.insert("machine".into(), json!(machine));
    OpRequest { op: OP, params: Value::Object(params), reason: "machine.replace".to_owned() }
}

/// The reply line for the platform's answer: `{ok: true, outcome, message, old_machine,
/// machine?, ...}`, or a refusal with the platform's code.
pub fn reply_for(answer: &Answer) -> Value {
    match answer {
        Answer::Http { status: 200, body } if body.get("ok") == Some(&json!(true)) => {
            match body.get("value") {
                Some(Value::Object(value))
                    if value.get("outcome").is_some_and(Value::is_string) =>
                {
                    let mut reply = value.clone();
                    reply.insert("ok".into(), json!(true));
                    Value::Object(reply)
                }
                _ => refusal("machine.bad_answer", "cmux did not answer the machine replace."),
            }
        }
        Answer::Http { body, .. }
            if body.get("ok") == Some(&json!(false))
                && body.pointer("/error/code").is_some_and(Value::is_string) =>
        {
            let code = body.pointer("/error/code").and_then(Value::as_str).unwrap_or_default();
            let message = body
                .pointer("/error/message")
                .and_then(Value::as_str)
                .unwrap_or("cmux refused the machine replace.");
            if code == "cloud.op.unknown" || code == "op.unknown" {
                return refusal(
                    "machine.unavailable",
                    "cmux Cloud here does not replace machines yet.",
                );
            }
            refusal(code, message)
        }
        Answer::Http { status: 401 | 403, .. } => {
            refusal("auth.refused", "cmux refused this machine's replace.")
        }
        Answer::Http { status: 429, .. } => {
            refusal("rate_limited", "cmux is rate limited. Wait a moment, then retry.")
        }
        Answer::Http { .. } => {
            refusal("machine.unavailable", "cmux did not answer the machine replace.")
        }
        Answer::Transport => refusal(
            "machine.unreachable",
            "Check this machine's connection and retry the machine replace.",
        ),
    }
}

#[cfg(test)]
#[path = "machine_replace_tests.rs"]
mod tests;
