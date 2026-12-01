//! Stubbed `cmux device` module (acpmux/cloud peering removed; reach and removed registries kept).

#![allow(dead_code)]

pub(crate) mod reach;
pub(crate) mod removed;

use serde_json::{Value, json};

use crate::remote_host::audit;

pub(crate) const CREDENTIAL_ENV: &[&str] = &[
    "CMUX_JOIN",
    "CMUX_CLOUD_ACCESS_TOKEN",
    "CMUX_ACCESS_TOKEN",
    "CMUX_API_TOKEN",
    "CMUX_TOKEN",
    "CMUX_VM_API_KEY",
    "CMUX_MACHINE_PROVIDER_TOKEN",
    "CMUX_AUTH_CREDENTIALS_FILE",
    "CMUX_RELAY_TICKET_KEY",
    "CMUX_WORKFLOW_RUNNER_TOKEN",
    "CMUX_PROVIDER_WORKSPACE_AUTHORITY",
    "CMUX_RELAY_HMAC_SECRET",
    "CMUX_PANE_APP_CREDENTIAL",
    "WEFT_ADMIN_TOKEN",
    "WEFT_TICKET_SEED",
    "CLOUDSDK_AUTH_ACCESS_TOKEN",
    "GOOGLE_OAUTH_ACCESS_TOKEN",
    "FREESTYLE_API_KEY",
    "CMUX_MACHINE_CREDENTIAL",
];

pub(crate) fn device_args(_raw_args: &[String]) -> Option<Vec<String>> {
    None
}

pub(crate) fn run(_args: &[String]) -> i32 {
    eprintln!("cmux: device commands are not available in this build");
    1
}

pub(crate) fn record(event: &str, fields: Value) {
    let mut entry = json!({"event": event, "via": "cli"});
    if let (Some(map), Some(extra)) = (entry.as_object_mut(), fields.as_object()) {
        map.extend(extra.clone());
    }
    audit::append(&entry);
}

pub(crate) mod setup {
    use serde_json::Value;

    pub(crate) fn daemon_run(
        _request: &cmux_tui_core::device_setup::DeviceSetupRequest,
        _step: &mut dyn FnMut(Value),
    ) -> Result<Value, String> {
        Err("device setup is not available in this build".to_owned())
    }

    pub(crate) fn run_json_lines(_args: &[&str]) -> anyhow::Result<(bool, Vec<Value>, String)> {
        anyhow::bail!("device setup is not available in this build")
    }
}
