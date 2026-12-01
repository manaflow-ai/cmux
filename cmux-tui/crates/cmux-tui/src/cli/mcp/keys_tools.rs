//! `keys_list`, `keys_write` and `keys_fill` (stubbed after key_broker removal).

use serde_json::{Map, Value, json};

use super::{Backend, Server, envelope, tool_error};

pub(super) const LIST: &str = "keys_list";
pub(super) const WRITE: &str = "keys_write";
pub(super) const FILL: &str = "keys_fill";

pub(super) fn owns(name: &str) -> bool {
    [LIST, WRITE, FILL].contains(&name)
}

pub(super) fn descriptors() -> Vec<Value> {
    Vec::new()
}

impl<B: Backend> Server<B> {
    pub(super) fn call_keys(&mut self, _name: &str, _arguments: &Map<String, Value>) -> Value {
        tool_error(envelope(
            json!({"code": "keys.unavailable", "message": "key broker was removed in this build"}),
            "not_run",
            None,
        ))
    }
}
