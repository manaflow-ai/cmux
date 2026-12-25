//! `cmux machine info` on a Cloud machine (sans I/O but the hostname): the agent socket line `{"machine_self": {}}`,
//! the op it becomes (`cloud.vm.self.get` as this machine's `vm` install, the machine filled in
//! here, never by the caller) and the one reply line.
//!
//! Leo, 2026-12-01: "one of the big advantages that we have is that we can allow the agent that's
//! inside our VMs to know where they are, what they can do, what capabilities there are". The
//! platform already answers a VM install its own machine record (cmux-platform `Vm.ts`, grant
//! `vm-self`, its own bound machine only); nothing here could read another machine's. The reply
//! keeps the fields an agent acts on (name, size, state, idle pause, keep-warm, its rate) and
//! leaves out who created it.

use serde_json::{Map, Value, json};

use super::github::refusal;
use super::sender::{Answer, OpRequest};

/// The socket line's key.
pub const REQUEST_KEY: &str = "machine_self";
/// The platform op.
pub const OP: &str = "cloud.vm.self.get";

/// The record fields the reply keeps (`CloudMachine`, cmux-cloud-wire `types_01.rs`).
const KEPT: [&str; 12] = [
    "id",
    "team",
    "name",
    "size",
    "status",
    "provider",
    "idle_policy",
    "keep",
    "hourly_rate_usd",
    "running_since",
    "pause_reason",
    "error",
];

/// The `machine_self` object of a socket line: an empty object (any field is ignored: the machine
/// is always this one).
pub fn check_ask(value: &Value) -> Result<(), String> {
    if value.is_object() { Ok(()) } else { Err("machine_self must be a JSON object".to_owned()) }
}

/// The op for `machine`, the machine this install speaks for.
pub fn request(machine: &str) -> OpRequest {
    OpRequest { op: OP, params: json!({"machine": machine}), reason: "machine.self".to_owned() }
}

/// The read as this machine's `vm` install: the op names the bound machine, never the caller's.
#[cfg(feature = "daemon")]
pub fn read<H: super::client::Http>(client: &mut super::client::CloudClient<H>, now: u64) -> Value {
    let answer = client.op(&request(&client.bound().machine), now);
    let mut reply = reply_for(&answer);
    // The machine's own hostname (`hostname.rs`): the platform record does not carry it.
    #[cfg(unix)]
    if let (Some(machine), Some(name)) =
        (reply.get_mut("machine").and_then(Value::as_object_mut), super::hostname::current())
    {
        machine.insert("hostname".to_owned(), Value::String(name));
    }
    reply
}

/// The reply line: `{ok: true, machine: {id, team, name, size, status, ...}}`, or a refusal with
/// the platform's code.
pub fn reply_for(answer: &Answer) -> Value {
    if let Answer::Http { status: 200, body } = answer
        && body.get("ok") == Some(&json!(true))
    {
        return match body.pointer("/value/machine") {
            Some(Value::Object(record)) => {
                let kept: Map<String, Value> = KEPT
                    .iter()
                    .filter_map(|k| record.get(*k).map(|v| ((*k).to_owned(), v.clone())))
                    .collect();
                json!({"ok": true, "machine": kept})
            }
            _ => refusal("machine.bad_answer", "cmux did not answer the machine record read."),
        };
    }
    super::machine_request::reply_named(answer, "machine record read")
}

#[cfg(test)]
#[path = "machine_self_tests.rs"]
mod tests;
