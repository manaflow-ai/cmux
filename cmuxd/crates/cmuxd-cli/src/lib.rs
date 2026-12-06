//! `cmuxd-cli`: Cross-platform lightweight schema-driven CLI client for `cmuxd` v2.

pub mod args;

use args::{CliAction, ParsedInvocation, help_text};
use cmuxd_net::connect_local_raw;
use cmuxd_rpc::RpcClient;
use serde_json::{Value, json};
use std::time::Instant;

/// Execute a parsed CLI invocation and return the formatted stdout string.
pub async fn run_invocation(inv: ParsedInvocation) -> Result<String, String> {
    match inv.action {
        CliAction::Help => Ok(help_text().to_string()),
        CliAction::Version => Ok(format!(
            "cmuxd-cli {} (protocol v2, {}/{})\n",
            env!("CARGO_PKG_VERSION"),
            std::env::consts::OS,
            std::env::consts::ARCH
        )),
        CliAction::Rpc { method, params } => {
            let stream = connect_local_raw(&inv.socket_path)
                .await
                .map_err(|e| format!("failed to connect to {}: {e}", inv.socket_path.display()))?;
            let mut client = RpcClient::json_lines(stream);
            let resp = client
                .call_raw(&method, params)
                .await
                .map_err(|e| format!("RPC transport error: {e}"))?;
            if !resp.ok {
                let err = resp.error.map(|e| format!("{}: {}", e.code, e.message));
                return Err(err.unwrap_or_else(|| "daemon returned error".into()));
            }
            let val = resp.result.unwrap_or(Value::Null);
            format_value(&val, inv.json_output)
        }
        CliAction::Bench { iters } => run_bench(&inv, iters).await,
    }
}

async fn run_bench(inv: &ParsedInvocation, iters: usize) -> Result<String, String> {
    let stream = connect_local_raw(&inv.socket_path)
        .await
        .map_err(|e| format!("failed to connect to {}: {e}", inv.socket_path.display()))?;
    let mut client = RpcClient::json_lines(stream);

    let mut samples_us = Vec::with_capacity(iters);
    let total_start = Instant::now();
    for _ in 0..iters {
        let t0 = Instant::now();
        let resp = client
            .call_raw("ping", json!({}))
            .await
            .map_err(|e| format!("bench ping failed: {e}"))?;
        if !resp.ok {
            return Err("bench ping returned non-ok response".into());
        }
        samples_us.push(t0.elapsed().as_micros() as u64);
    }
    let total_ms = total_start.elapsed().as_secs_f64() * 1000.0;
    samples_us.sort_unstable();

    let p50 = samples_us[samples_us.len() / 2];
    let p95 = samples_us[(samples_us.len() * 95 / 100).min(samples_us.len() - 1)];
    let p99 = samples_us[(samples_us.len() * 99 / 100).min(samples_us.len() - 1)];

    let report = json!({
        "iters": iters,
        "total_ms": (total_ms * 100.0).round() / 100.0,
        "p50_us": p50,
        "p95_us": p95,
        "p99_us": p99
    });
    format_value(&report, inv.json_output)
}

fn format_value(val: &Value, compact: bool) -> Result<String, String> {
    let mut s = if compact {
        serde_json::to_string(val)
    } else {
        serde_json::to_string_pretty(val)
    }
    .map_err(|e| e.to_string())?;
    s.push('\n');
    Ok(s)
}
