//! `vault_*` tools (stubbed after Cloud vault removal).

use serde_json::{Map, Value, json};

use super::{Backend, Server, envelope, tool_error};

pub(super) const STATUS: &str = "vault_status";
pub(super) const LIST: &str = "vault_list";
pub(super) const IMPORT: &str = "vault_import";
pub(super) const REMOVE: &str = "vault_remove";
pub(super) const SYNC: &str = "vault_sync";

pub(super) fn owns(name: &str) -> bool {
    [STATUS, LIST, IMPORT, REMOVE, SYNC].contains(&name)
}

pub(super) fn descriptors() -> Vec<Value> {
    Vec::new()
}

impl<B: Backend> Server<B> {
    pub(super) fn call_vault(&mut self, _name: &str, _arguments: &Map<String, Value>) -> Value {
        tool_error(envelope(
            json!({"code": "vault.unavailable", "message": "Cloud vault was removed in this build"}),
            "not_run",
            None,
        ))
    }
}
