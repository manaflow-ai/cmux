//! The earlier ports of the MCP gateway (`mcp_gateway.rs`): the ports a harness configured
//! before a restart moved the gateway still dials, read from the chats' own configs, and served
//! again as soon as whatever held them lets them go.
//!
//! A take-over hands the new daemon only the kept port's listener (`daemon/listener_handover.rs`);
//! the daemon it replaces still holds every earlier port it recovered until it exits a moment
//! later. The new daemon tried each earlier port once at its start, found it taken and never tried
//! again, so every chat configured there got `ECONNREFUSED` for the rest of its life while the
//! `cmux` CLI (the unix socket) kept working: Leo's NIGHTLY, 2026-12-16, a chat's
//! `mcp__cmux__cmux_exec` refused at `127.0.0.1:50548` after the 09:22Z take-over, which bound
//! only 50537. [`rebind_later`] keeps trying instead.

use super::{BIND_RETRY_EVERY, Gateway, serve};
use std::path::Path;
use std::sync::{Arc, PoisonError};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;

/// How long [`rebind_later`] looks every [`BIND_RETRY_EVERY`].
const REBIND_FAST: Duration = Duration::from_secs(60);
/// How often [`rebind_later`] looks after [`REBIND_FAST`].
const REBIND_SLOW_EVERY: Duration = Duration::from_secs(5);

/// Serves an earlier port that was taken when the gateway started, as soon as it is free: every
/// [`BIND_RETRY_EVERY`] for the first [`REBIND_FAST`], then every [`REBIND_SLOW_EVERY`], for as
/// long as the gateway lives (a chat configured at it may be alive for days).
pub(super) async fn rebind_later(gateway: Arc<Gateway>, port: u16) {
    let fast_until = Instant::now() + REBIND_FAST;
    loop {
        match TcpListener::bind(("127.0.0.1", port)).await {
            Ok(listener) => {
                gateway.recovered.lock().unwrap_or_else(PoisonError::into_inner).push(port);
                tracing::info!("mcp gateway: now also on 127.0.0.1:{port}, let go by its holder");
                serve(gateway, listener).await;
                return;
            }
            Err(_) => {
                let wait =
                    if Instant::now() < fast_until { BIND_RETRY_EVERY } else { REBIND_SLOW_EVERY };
                tokio::time::sleep(wait).await;
            }
        }
    }
}

/// The ports this home's chats are configured at: every `http://127.0.0.1:PORT/mcp/` in the
/// `--mcp-config` files the daemon wrote (`run/mcp/<session>.json`), newest file first. A harness
/// only ever dials the url its config named at launch, so these are the ports where a chat gets
/// `ECONNREFUSED` once the gateway moves — ground truth, where `run/mcp-gateway.json` is one
/// daemon's memory of its own runs and may have been truncated, replaced or lost.
pub(super) fn ports_chats_are_configured_at(home: &Path) -> Vec<u16> {
    let Ok(entries) = std::fs::read_dir(home.join("run").join("mcp")) else {
        return Vec::new();
    };
    let mut found: Vec<(std::time::SystemTime, u16)> = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        // `<session>.gateway.json` is the kept launch, which names no url.
        if !name.ends_with(".json") || name.ends_with(".gateway.json") {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(entry.path()) else { continue };
        let when = entry
            .metadata()
            .and_then(|m| m.modified())
            .unwrap_or(std::time::SystemTime::UNIX_EPOCH);
        for port in configured_ports(&text) {
            found.push((when, port));
        }
    }
    // Newest config first: the ports most likely to belong to a chat that is still running.
    found.sort_by_key(|a| std::cmp::Reverse(a.0));
    let mut seen = std::collections::HashSet::new();
    found.into_iter().map(|(_, port)| port).filter(|p| seen.insert(*p)).collect()
}

/// Every loopback gateway port named in one config's text.
fn configured_ports(text: &str) -> Vec<u16> {
    const MARK: &str = "http://127.0.0.1:";
    text.split(MARK)
        .skip(1)
        .filter_map(|rest| {
            let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
            // Only this gateway's routes: another loopback server's url is not ours. `strip_prefix`
            // rather than a slice at `digits.len()`, which is an index into `rest` this code would
            // have to prove is a char boundary.
            if !rest.strip_prefix(digits.as_str())?.starts_with("/mcp/") {
                return None;
            }
            digits.parse().ok()
        })
        .collect()
}
