//! `acpmux gh-write -- ARGS`: one GitHub write, `gh ARGS`, that this machine's daemon runs
//! (`_acpmux/github/write`, `server/github_write.rs`) so every write from every agent here is
//! metered against GitHub's secondary write limits in one place, merges ahead of the rest
//! (`github_pool::admit_write`).
//!
//! It sends this shell's own `GH_TOKEN` (or `GITHUB_TOKEN`, the enterprise ones) and `GH_HOST`
//! with the call and the directory it runs in; the daemon runs `gh` with those, never its own
//! login. Without a token here it refuses. Prints gh's stdout and stderr and exits with gh's code;
//! `--json` prints `{exitCode, stdout, stderr, class}`. A budget refusal exits non-zero naming
//! when to ask again. `gh` gets no stdin: pass a body with `--body` or `--body-file PATH`.
//!
//! Public text (`github_write_leaks.rs`): the call carries this shell's agent session ids
//! ([`SESSION_VARS`]) and the private words listed one per line in the file
//! `ACPMUX_GH_WRITE_LEAK_WORDS` names (say, the caller's own machine names); a title or body naming one, or a
//! readable agent link, is refused unless `--private` says the repo is private.

use crate::cli::output::print_json;
use crate::daemon::connect;
use crate::rpc::method;
use anyhow::{Result, bail};
use serde_json::{Map, Value, json};
use std::io::Write;

#[derive(clap::Args, Debug)]
pub struct GhWriteArgs {
    /// The repo the write goes to is private: its text is not checked for private names.
    #[arg(long)]
    pub private: bool,
    /// gh's words, after `--` (`acpmux gh-write -- pr merge 12 --squash`).
    #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
    pub args: Vec<String>,
}

/// This shell's GitHub env the call carries (`github_write::ENV_NAMES`).
fn caller_env() -> Map<String, Value> {
    ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN", "GH_HOST"]
        .into_iter()
        .filter_map(|name| {
            let value = std::env::var(name).ok().filter(|v| !v.is_empty())?;
            Some((name.to_owned(), Value::String(value)))
        })
        .collect()
}

/// The env an agent session's id is in, sent so a body naming it is refused.
pub const SESSION_VARS: [&str; 8] = [
    "CLAUDE_CODE_SESSION_ID",
    "CLAUDE_SESSION_ID",
    "ACPMUX_SESSION_ID",
    "CMUX_AGENT_SESSION",
    "CMUX_AGENT_SESSION_ID",
    "CODEX_THREAD_ID",
    "CODEX_SESSION_ID",
    "OPENCODE_SESSION_ID",
];

fn session_ids() -> Vec<String> {
    SESSION_VARS
        .into_iter()
        .filter_map(|v| std::env::var(v).ok())
        .map(|v| v.trim().to_owned())
        .filter(|v| !v.is_empty())
        .collect()
}

/// The private words in the file `ACPMUX_GH_WRITE_LEAK_WORDS` names, one per line.
fn leak_words() -> Vec<String> {
    let Some(path) = std::env::var_os("ACPMUX_GH_WRITE_LEAK_WORDS") else { return Vec::new() };
    std::fs::read_to_string(path)
        .unwrap_or_default()
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .map(str::to_owned)
        .collect()
}

/// gh's own exit code, which `entry.rs` exits with (the one exit for commands that relay a code).
pub async fn run(args: GhWriteArgs, json_out: bool) -> Result<i32> {
    let env = caller_env();
    if !env.keys().any(|k| k != "GH_HOST") {
        bail!(
            "gh-write runs gh with this shell's own login: set GH_TOKEN (the daemon never lends its own)"
        );
    }
    let mut params = json!({
        "args": args.args,
        "env": env,
        "private": args.private,
        "sessionIds": session_ids(),
        "leakWords": leak_words(),
    });
    if let (Ok(cwd), Some(p)) = (std::env::current_dir(), params.as_object_mut()) {
        p.insert("cwd".to_owned(), json!(cwd.to_string_lossy()));
    }
    let reply = client_request(params).await?;
    let code = reply.get("exitCode").and_then(Value::as_i64).unwrap_or(1);
    if json_out {
        print_json(&reply);
    } else {
        let text = |k| reply.get(k).and_then(Value::as_str).unwrap_or("");
        let _ = std::io::stdout().write_all(text("stdout").as_bytes());
        let _ = std::io::stderr().write_all(text("stderr").as_bytes());
    }
    let _ = std::io::stdout().flush();
    Ok(if code == 0 { 0 } else { i32::try_from(code).unwrap_or(1).clamp(1, 255) })
}

async fn client_request(params: Value) -> Result<Value> {
    let client = connect(true).await?;
    client.request(method::MUX_GITHUB_WRITE, params).await
}
