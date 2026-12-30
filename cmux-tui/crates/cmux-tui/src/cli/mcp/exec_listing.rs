//! The last code-mode `tools/list` answer (`cmux_exec`'s descriptor, `code_mode::descriptors`),
//! kept on disk so a new `cmux mcp serve` answers its first `tools/list` at once. Claude Code
//! waits for that answer before a chat's first turn (`cmux_exec` is `anthropic/alwaysLoad`), and
//! working it out asks the app for its whole action catalog (`action.list`, 1.2 MB of JSON) and
//! the daemon for the extensions' ops: 180 to 370 ms on every new chat and every wake from
//! hibernation, the cold-start gap between an acpmux chat and the same harness run directly
//! (cmux#65869). The answer given from here is worked out again right after it is sent, stored,
//! and, when it differs, the client is told to list the tools again
//! (`notifications/tools/list_changed`), so a stale entry lasts one answer.
//!
//! An entry is keyed by what decides the answer besides the app's catalog: this cmux build (its
//! executable's size and modification time, as every Nightly and DEV build has one version), the
//! chat's other servers (names, prefixes and what decides each one's tools, `upstream_listing`'s
//! key: not their env's values, tokens and session ids),
//! whether its client keeps its own Computer Use first, and Computer Use only. It sits in the
//! folder of `upstream_listing.rs` (a DEV build's own), with that folder's checks: the person's
//! own (`0700`, files `0600`), written whole, and a torn or foreign entry reads as none.

use std::path::Path;

use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use super::upstream_listing::{private, write_entry};

/// Whether the client of `initialize` `params` lists the tools again on
/// `notifications/tools/list_changed`: Claude Code does (cmux_exec is always loaded there, and it
/// re-reads it). Codex and other clients keep their first list, so they never get a stored one.
pub(super) fn relists_on_change(params: &Value) -> bool {
    let name = params.pointer("/clientInfo/name").and_then(Value::as_str).unwrap_or_default();
    matches!(name.trim().to_ascii_lowercase().as_str(), "claude-code" | "claude code")
}

/// The entry name for a chat whose other servers are `upstreams` (name, prefix, what decides its
/// tools).
pub(super) fn key(
    upstreams: &[(String, String, Option<String>)],
    defer: bool,
    computer_use_only: bool,
) -> String {
    let what = json!({
        "cmux": env!("CARGO_PKG_VERSION"),
        "build": build(),
        "upstreams": upstreams,
        "defer": defer,
        "computer_use_only": computer_use_only,
    });
    let digest = Sha256::digest(what.to_string().as_bytes());
    let mut out = String::with_capacity("exec-".len() + digest.len() * 2);
    out.push_str("exec-");
    crate::text_encode::push_hex_lower(&mut out, &digest);
    out
}

/// This build: its executable's real path, size and modification time, so any rebuild or update
/// is a new key; the commit it was built from when it says.
fn build() -> Value {
    let exe = std::env::current_exe().ok().and_then(|exe| exe.canonicalize().ok());
    let stamp = exe.as_ref().and_then(|exe| std::fs::metadata(exe).ok()).map(|meta| {
        let modified = meta
            .modified()
            .ok()
            .and_then(|at| at.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|at| at.as_nanos().to_string());
        json!([meta.len(), modified])
    });
    json!({"exe": exe, "stamp": stamp, "commit": crate::build_identity::stamps().tui_commit})
}

/// The stored answer under `key`, if there is a whole one.
pub(super) fn load(dir: &Path, key: &str) -> Option<Vec<Value>> {
    let file = dir.join(key);
    if !private(dir, true) || !private(&file, false) {
        return None;
    }
    let value: Value = serde_json::from_slice(&std::fs::read(file).ok()?).ok()?;
    let tools = value.get("tools")?.as_array()?.clone();
    if tools.is_empty()
        || tools.iter().any(|tool| tool.get("name").and_then(Value::as_str).is_none())
    {
        return None;
    }
    Some(tools)
}

/// Stores `tools` under `key`. Best effort: a failure only means the next `cmux mcp serve` works
/// its first answer out before it sends it, as before.
pub(super) fn store(dir: &Path, key: &str, tools: &[Value]) {
    write_entry(dir, key, &json!({ "tools": tools }).to_string());
}

#[cfg(test)]
#[path = "exec_listing_tests.rs"]
mod tests;
