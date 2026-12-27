//! `cmux --contract`: what this client serves of the app's spawn list.
//!
//! The cmux-next app runs this binary as a child (`cmux carrier
//! supervise-hub`, `cmux cloud api`, …). A NIGHTLY that bundled an older
//! client than its app shipped an app whose child exited 64 on a subcommand
//! the client did not have yet, and no Cloud machine connected. The daemon
//! capability list could not see it: it names wire features, not CLI words.
//!
//! `cmux-tui/spec/app-client-contract.json` lists every subcommand the app
//! spawns (scripts/ci/app_client_contract.py keeps it equal to the app's
//! spawn sites). It is compiled in here, so a client answers with the list
//! as of its own source commit: a build that bundles a client of another
//! commit asks `--contract` and refuses one that lacks a command its app
//! spawns, or that speaks an older `contract_version`.

use serde_json::{Value, json};

/// The app's spawn list at this client's source commit, compressed and inflated on read.
static SPEC: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../../spec/app-client-contract.json"));

fn words(spec: &Value, key: &str) -> Vec<String> {
    spec.get(key)
        .and_then(Value::as_array)
        .map(|list| list.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default()
}

/// `(contract_version, commands)`: the commands sorted, each once.
pub(super) fn contract() -> (u64, Vec<String>) {
    let spec: Value = serde_json::from_str(&SPEC.inflate()).unwrap_or(Value::Null);
    let version = spec.get("contract_version").and_then(Value::as_u64).unwrap_or(0);
    let mut commands = words(&spec, "commands");
    commands.extend(words(&spec, "commands_built"));
    commands.sort();
    commands.dedup();
    (version, commands)
}

/// The one line `cmux --contract` prints.
pub(super) fn report() -> String {
    let (version, commands) = contract();
    json!({ "contract_version": version, "commands": commands }).to_string()
}

#[cfg(test)]
#[path = "client_contract_tests.rs"]
mod tests;
