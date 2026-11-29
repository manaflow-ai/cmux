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

use crate::cli::output::print_json;
use crate::daemon::connect;
use crate::rpc::method;
use anyhow::{Result, bail};
use serde_json::{Map, Value, json};
use std::io::Write;

#[derive(clap::Args, Debug)]
pub struct GhWriteArgs {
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

pub async fn run(args: GhWriteArgs, json_out: bool) -> Result<()> {
    let env = caller_env();
    if !env.keys().any(|k| k != "GH_HOST") {
        bail!(
            "gh-write runs gh with this shell's own login: set GH_TOKEN (the daemon never lends its own)"
        );
    }
    let mut params = json!({"args": args.args, "env": env});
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
    if code != 0 {
        std::process::exit(i32::try_from(code).unwrap_or(1).clamp(1, 255));
    }
    Ok(())
}

async fn client_request(params: Value) -> Result<Value> {
    let client = connect(true).await?;
    Ok(client.request(method::MUX_GITHUB_WRITE, params).await?)
}
