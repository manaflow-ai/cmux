//! `cmuxd-cli`: Cross-platform lightweight schema-driven CLI client for `cmuxd` v2.

pub mod args;

use args::{CliAction, ParsedInvocation, RemoteTarget, help_text};
use cmuxd_net::{
    FrameTransport, NoiseTransport, PeerAuthStore, ResumeCursor, StaticKeypair, connect_local_raw,
    send_resume_subscribe,
};
use cmuxd_proto::{EventSeq, Request, StreamFrame};
use cmuxd_rpc::RpcClient;
use serde_json::{Value, json};
use std::time::{Duration, Instant};
use tokio::net::TcpStream;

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
        CliAction::Keygen { out } => run_keygen(out.as_deref(), inv.json_output),
        CliAction::Resume { after_seq } => run_resume(&inv, after_seq).await,
        CliAction::Rpc { method, params } => {
            if let Some(ref remote) = inv.remote {
                run_remote_rpc(remote, &method, params, inv.json_output).await
            } else {
                let stream = connect_local_raw(&inv.socket_path).await.map_err(|e| {
                    format!("failed to connect to {}: {e}", inv.socket_path.display())
                })?;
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
        }
        CliAction::Bench { iters } => run_bench(&inv, iters).await,
    }
}

fn run_keygen(out: Option<&std::path::Path>, compact: bool) -> Result<String, String> {
    let (kp, path_str) = match out {
        Some(p) => {
            let kp = StaticKeypair::load_or_create(p)
                .map_err(|e| format!("failed to write key {}: {e}", p.display()))?;
            (kp, Some(p.display().to_string()))
        }
        None => {
            let kp = StaticKeypair::generate().map_err(|e| format!("keygen failed: {e}"))?;
            (kp, None)
        }
    };
    let report = json!({
        "public_key": kp.public_b64(),
        "fingerprint": kp.fingerprint(),
        "key_path": path_str,
    });
    format_value(&report, compact)
}

async fn connect_noise(remote: &RemoteTarget) -> Result<NoiseTransport<TcpStream>, String> {
    let kp = StaticKeypair::load_or_create(&remote.noise_key).map_err(|e| {
        format!(
            "failed to load noise key {}: {e}",
            remote.noise_key.display()
        )
    })?;
    let server_pk = StaticKeypair::decode_public_b64(&remote.server_pub)
        .map_err(|e| format!("invalid --server-pub: {e}"))?;
    let mut auth = PeerAuthStore::new();
    auth.allow_peer(server_pk, "remote-cmuxd");
    let tcp = TcpStream::connect(&remote.addr)
        .await
        .map_err(|e| format!("failed to connect to {}: {e}", remote.addr))?;
    NoiseTransport::connect_initiator(tcp, &kp, &auth)
        .await
        .map_err(|e| format!("Noise XX handshake failed with {}: {e}", remote.addr))
}

async fn run_remote_rpc(
    remote: &RemoteTarget,
    method: &str,
    params: Value,
    compact: bool,
) -> Result<String, String> {
    let mut noise = connect_noise(remote).await?;
    noise
        .send_frame(&StreamFrame::Request(Request::new("cli-1", method, params)))
        .await
        .map_err(|e| format!("Noise send failed: {e}"))?;
    match noise
        .recv_frame()
        .await
        .map_err(|e| format!("Noise recv failed: {e}"))?
    {
        Some(StreamFrame::Response(resp)) => {
            if !resp.ok {
                let err = resp.error.map(|e| format!("{}: {}", e.code, e.message));
                return Err(err.unwrap_or_else(|| "remote daemon returned error".into()));
            }
            format_value(&resp.result.unwrap_or(Value::Null), compact)
        }
        other => Err(format!("unexpected remote Noise frame: {other:?}")),
    }
}

async fn run_resume(inv: &ParsedInvocation, after_seq: u64) -> Result<String, String> {
    let Some(ref remote) = inv.remote else {
        return Err("resume requires --remote <addr> --noise-key <path> --server-pub <b64>".into());
    };
    let mut noise = connect_noise(remote).await?;
    let mut cursor = ResumeCursor::new(EventSeq(after_seq));
    let head_seq = send_resume_subscribe(&mut noise, &cursor)
        .await
        .map_err(|e| format!("resume subscribe failed: {e}"))?;
    let mut events = Vec::new();
    while cursor.last_seen() < head_seq {
        match tokio::time::timeout(Duration::from_secs(5), noise.recv_frame()).await {
            Ok(Ok(Some(StreamFrame::Event(rec)))) => {
                if let Some(accepted) = cursor.accept(rec) {
                    events.push(serde_json::to_value(accepted).map_err(|e| e.to_string())?);
                }
            }
            Ok(Ok(None)) => break,
            Ok(Ok(_)) => {}
            Ok(Err(e)) => return Err(format!("Noise event recv failed: {e}")),
            Err(_) => break,
        }
    }
    let report = json!({
        "from_seq": after_seq,
        "head_seq": head_seq.as_u64(),
        "last_seen": cursor.last_seen().as_u64(),
        "count": events.len(),
        "events": events,
    });
    format_value(&report, inv.json_output)
}

async fn run_bench(inv: &ParsedInvocation, iters: usize) -> Result<String, String> {
    let mut samples_us = Vec::with_capacity(iters);
    let total_start = Instant::now();
    if let Some(ref remote) = inv.remote {
        let mut noise = connect_noise(remote).await?;
        for idx in 0..iters {
            let t0 = Instant::now();
            noise
                .send_frame(&StreamFrame::Request(Request::new(
                    format!("b-{idx}"),
                    "ping",
                    json!({}),
                )))
                .await
                .map_err(|e| format!("remote bench send failed: {e}"))?;
            match noise
                .recv_frame()
                .await
                .map_err(|e| format!("remote bench recv failed: {e}"))?
            {
                Some(StreamFrame::Response(r)) if r.ok => {}
                _ => return Err("remote bench ping failed".into()),
            }
            samples_us.push(t0.elapsed().as_micros() as u64);
        }
    } else {
        let stream = connect_local_raw(&inv.socket_path)
            .await
            .map_err(|e| format!("failed to connect to {}: {e}", inv.socket_path.display()))?;
        let mut client = RpcClient::json_lines(stream);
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
