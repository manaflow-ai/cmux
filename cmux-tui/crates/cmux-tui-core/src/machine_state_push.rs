//! Stubbed Cloud machine state push (Cloud VM crates removed).

use std::sync::{Arc, Weak};

use serde_json::Value;

use crate::mux::Mux;

pub const EVENT: &str = "apps-cloud-machine";

pub type Sink = Arc<dyn Fn(&Value) -> bool + Send + Sync>;

pub struct Watch {
    pub machines: Vec<Value>,
    pub platform: String,
    pub team: Option<String>,
}

pub struct MuxHost(pub Weak<Mux>);

#[derive(Default)]
pub struct MachineStatePush;

impl MachineStatePush {
    pub fn watch(
        &self,
        _client: u64,
        _sink: Sink,
        _host: Arc<MuxHost>,
        _watch: Watch,
    ) -> Result<(), String> {
        Err("cloud machine state push is not enabled".to_owned())
    }

    pub fn stop(&self, _client: u64) {}
}
