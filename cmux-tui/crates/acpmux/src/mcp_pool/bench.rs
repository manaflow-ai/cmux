//! `acpmux mcp-pool-bench`: the pool and the gateway's `/pool/<key>` route alone, in a folder of
//! the bench's, so a load driver can measure the shim path (before) and the hub path (after)
//! against the same servers, with no daemon and no chats.
//!
//! ```text
//! acpmux mcp-pool-bench --home DIR --sessions N [--server NAME=SPEC_JSON ...]
//! ```
//!
//! Prints one JSON line once both listen: `{"socket", "port", "keys": {NAME: KEY}, "tokens":
//! {"b<i>": BEARER}}`, then serves until its stdin closes. `ACPMUX_MCP_PER_CALL` names the
//! servers that run a process per call, as in a chat.

use super::{Spec, hub, keep, start_at};
use crate::block_on::BlockOnErased as _;
use anyhow::{Context, Result, anyhow};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::time::Duration;

/// The subcommand.
pub const ARG: &str = "mcp-pool-bench";

struct Args {
    home: PathBuf,
    sessions: usize,
    servers: Vec<(String, Spec)>,
}

fn parse(args: &[std::ffi::OsString]) -> Result<Args> {
    let usage =
        || anyhow!("usage: acpmux {ARG} --home DIR --sessions N [--server NAME=SPEC_JSON ...]");
    let mut home = None;
    let mut sessions = None;
    let mut servers = Vec::new();
    let mut it = args.iter().map(|a| a.to_string_lossy().into_owned());
    while let Some(flag) = it.next() {
        let value = it.next().ok_or_else(usage)?;
        match flag.as_str() {
            "--home" => home = Some(PathBuf::from(value)),
            "--sessions" => sessions = Some(value.parse().context("--sessions")?),
            "--server" => {
                let (name, spec) = value.split_once('=').ok_or_else(usage)?;
                let spec: Spec =
                    serde_json::from_str(spec).with_context(|| format!("--server {name}"))?;
                servers.push((name.to_owned(), spec));
            }
            _ => return Err(usage()),
        }
    }
    Ok(Args { home: home.ok_or_else(usage)?, sessions: sessions.ok_or_else(usage)?, servers })
}

pub fn main(args: &[std::ffi::OsString]) -> Result<()> {
    let args = parse(args)?;
    tokio::runtime::Builder::new_multi_thread().enable_all().build()?.block_on_erased(serve(args))
}

async fn serve(args: Args) -> Result<()> {
    crate::home_fs::create_dirs(&args.home)?;
    let socket = args.home.join("acpmux.mcp.sock");
    start_at(&args.home, &socket).await;
    if !super::listening() {
        return Err(anyhow!("mcp pool: {} not bound", socket.display()));
    }
    let gateway = crate::mcp_gateway::bind_at(
        &args.home,
        args.home.join("acpmux.sock"),
        Duration::from_secs(600),
        Duration::from_secs(60),
        Duration::ZERO,
    )
    .await?;
    let none = BTreeMap::new();
    let per_call = crate::agent_tools::shared_servers::Share::named(
        &none,
        None,
        hub::PER_CALL_ENV,
        hub::PER_CALL_SETTING,
    );
    let mut keys = Map::new();
    let mut tokens = Map::new();
    for (name, spec) in &args.servers {
        let key = keep(&args.home, spec).ok_or_else(|| anyhow!("{name}: spec not kept"))?;
        let forked = per_call.as_ref().is_some_and(|s| s.takes(name));
        for i in 0..args.sessions {
            let session = format!("b{i}");
            let env: BTreeMap<String, String> = std::env::vars().collect();
            hub::seat(&session, &key, forked.then(|| (env, std::env::current_dir().ok())));
            let token = gateway.pool_endpoint(&session, &key).authorization;
            let token = token.strip_prefix("Bearer ").unwrap_or(&token).to_owned();
            tokens.insert(session, Value::String(token));
        }
        keys.insert(name.clone(), Value::String(key));
    }
    let port = gateway.endpoint("b0").url;
    let port: u16 = port
        .strip_prefix("http://127.0.0.1:")
        .and_then(|r| r.split('/').next())
        .and_then(|p| p.parse().ok())
        .ok_or_else(|| anyhow!("gateway url {port}"))?;
    println!("{}", json!({"socket": socket, "port": port, "keys": keys, "tokens": tokens}));
    // Serve until the bench closes stdin; the pooled servers' stdin closes with this process.
    tokio::task::spawn_blocking(|| {
        let mut sink = Vec::new();
        let _ = std::io::Read::read_to_end(&mut std::io::stdin(), &mut sink);
    })
    .await?;
    Ok(())
}
