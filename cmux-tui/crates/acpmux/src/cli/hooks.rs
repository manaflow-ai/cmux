//! `acpmux hooks provider add|ls|rm|check`: the person's hook providers, which the daemon serves
//! to every chat it starts (`hook_providers.rs`; Leo, 2026-12-06: "why not put it into the
//! product? share the servers").

use std::collections::BTreeMap;
use std::time::Duration;

use clap::Subcommand;
use serde_json::json;

use crate::hook_providers::{self, OnError, Provider};

#[derive(Subcommand, Debug, Clone, PartialEq, Eq)]
pub enum HooksCmd {
    /// Endpoints of yours that answer Claude Code hook events for every chat this daemon starts,
    /// on the chat's own control stream, as a `"type": "http"` hook would (input POSTed, a 2xx
    /// JSON answer is the hook's output). A change reaches chats started after it.
    #[command(subcommand)]
    Provider(ProviderCmd),
}

#[derive(Subcommand, Debug, Clone, PartialEq, Eq)]
pub enum ProviderCmd {
    /// Registers (or replaces) provider NAME.
    Add {
        name: String,
        #[arg(long)]
        url: String,
        #[arg(long, value_delimiter = ',', required = true)]
        events: Vec<String>,
        /// Claude Code's tool-name regex for tool events; none matches every tool.
        #[arg(long)]
        matcher: Option<String>,
        #[arg(long, default_value_t = hook_providers::DEFAULT_TIMEOUT_S)]
        timeout: u64,
        /// deny blocks the call when the provider cannot answer; allow lets it go on.
        #[arg(long, value_enum, default_value_t = OnError::Allow)]
        on_error: OnError,
        /// NAME=VALUE; `${VAR}` in VALUE takes the chat's env value of a VAR named with --env.
        #[arg(long, value_parser = header)]
        header: Vec<(String, String)>,
        #[arg(long)]
        env: Vec<String>,
        /// Hook entries of your Claude user settings this provider replaces: a URL prefix
        /// (http://127.0.0.1:PORT/) for http entries, else a glob over a command (* any run of
        /// characters). Claude chats the daemon starts load the user settings without them.
        #[arg(long)]
        owns: Vec<String>,
    },
    /// Lists the registered providers.
    #[command(alias = "list")]
    Ls,
    /// Removes provider NAME; chats started after it no longer use it.
    #[command(alias = "remove")]
    Rm { name: String },
    /// POSTs a probe to each provider (or those named).
    Check { names: Vec<String> },
}

fn header(v: &str) -> Result<(String, String), String> {
    let (k, val) = v.split_once('=').ok_or_else(|| format!("{v:?}: NAME=VALUE"))?;
    Ok((k.trim().to_owned(), val.to_owned()))
}

/// Runs `acpmux hooks ...`; the process exit code.
pub async fn run(cmd: HooksCmd, json_out: bool) -> i32 {
    let home = crate::config::home();
    let HooksCmd::Provider(cmd) = cmd;
    match cmd {
        ProviderCmd::Add { name, url, events, matcher, timeout, on_error, header, env, owns } => {
            let headers = header.into_iter().collect();
            let provider = Provider {
                name,
                url,
                events,
                matcher,
                timeout_s: timeout,
                on_error,
                headers,
                env,
                owns,
            };
            match hook_providers::save(&home, &provider) {
                Ok(path) => {
                    println!("registered hook provider {} ({})", provider.name, path.display());
                    println!(
                        "chats started from now on use it; `acpmux hooks provider check {}` probes it",
                        provider.name
                    );
                    0
                }
                Err(why) => fail(&why),
            }
        }
        ProviderCmd::Ls if json_out => {
            let list = hook_providers::load(&home);
            println!("{}", serde_json::to_string_pretty(&list).unwrap_or_else(|_| "[]".into()));
            0
        }
        ProviderCmd::Ls => {
            for p in hook_providers::load(&home) {
                let on_error = if p.on_error == OnError::Deny { "deny" } else { "allow" };
                let events = p.events.join(",");
                let owns = if p.owns.is_empty() {
                    String::new()
                } else {
                    format!("\towns={}", p.owns.join(","))
                };
                println!(
                    "{}\t{}\t{events}\ton-error={on_error}\ttimeout={}s{owns}",
                    p.name, p.url, p.timeout_s
                );
            }
            0
        }
        ProviderCmd::Rm { name } => match hook_providers::remove(&home, &name) {
            Ok(true) => {
                println!(
                    "removed hook provider {name}; chats started from now on no longer use it"
                );
                0
            }
            Ok(false) => {
                fail(&format!("no hook provider named {name} (`acpmux hooks provider ls`)"))
            }
            Err(why) => fail(&why),
        },
        ProviderCmd::Check { names } => check(&home, &names).await,
    }
}

fn fail(why: &str) -> i32 {
    eprintln!("acpmux hooks: {why}");
    1
}

/// POSTs a probe to each provider (or those named): a `Notification` input no guard acts on.
async fn check(home: &std::path::Path, names: &[String]) -> i32 {
    let list: Vec<Provider> = hook_providers::load(home)
        .into_iter()
        .filter(|p| names.is_empty() || names.contains(&p.name))
        .collect();
    if list.is_empty() {
        return fail("no hook provider to check (`acpmux hooks provider ls`)");
    }
    let env: BTreeMap<String, String> = std::env::vars().collect();
    let probe = json!({
        "hook_event_name": "Notification",
        "session_id": "acpmux-hooks-check",
        "message": "acpmux hooks provider check",
    });
    let mut bad = 0;
    for p in &list {
        let started = std::time::Instant::now();
        let bound = Duration::from_secs(p.timeout_s.min(10));
        match hook_providers::post(p, &probe, &env, bound).await {
            hook_providers::Reply::Output(_) => {
                println!("{}: ok in {} ms", p.name, started.elapsed().as_millis())
            }
            hook_providers::Reply::Failed(why) => {
                bad += 1;
                let then = if p.on_error == OnError::Deny { "block" } else { "go on without" };
                println!("{}: {why} (chats {then} its calls)", p.name);
            }
        }
    }
    i32::from(bad > 0)
}
