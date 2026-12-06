//! `acpmux gh-merged --out FILE -- ARGS`: after a merge `gh ARGS` ran and exited 0 (its stdout in
//! FILE), the merge line on stderr, `merged OWNER/REPO#N at <merge oid> (head <oid>)`, or nothing
//! (`github_merged::plan`). A `gh pr merge N` reads the pull request once through the daemon's one
//! poller per machine; a REST merge's own answer carries the oid and reads nothing.
//!
//! Exit 0 whatever happens: the merge already happened, so this line is a convenience and never a
//! new error. For a `gh` wrapper on PATH; any other exit (a usage error is 2) means "use your own
//! fallback".

use acpmux::daemon::connect;
use acpmux::github_merged::{Plan, line_from_pull, plan, repo_of_origin};
use acpmux::rpc::method;
use anyhow::Result;
use serde_json::{Value, json};

#[derive(clap::Args, Debug)]
pub struct GhMergedArgs {
    /// gh's stdout from the merge, which exited 0.
    #[arg(long, value_name = "FILE")]
    pub out: std::path::PathBuf,
    /// gh's words, after `--` (`acpmux gh-merged --out o.txt -- pr merge 12 --squash`).
    #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
    pub args: Vec<String>,
}

fn cwd_repo() -> Option<String> {
    let out =
        std::process::Command::new("git").args(["remote", "get-url", "origin"]).output().ok()?;
    repo_of_origin(&String::from_utf8_lossy(&out.stdout))
}

pub async fn run(args: GhMergedArgs) -> Result<()> {
    let args_words: Vec<String> = match args.args.split_first() {
        Some((first, rest)) if first == "--" => rest.to_vec(),
        _ => args.args.clone(),
    };
    let out = std::fs::read(&args.out)
        .map(|b| String::from_utf8_lossy(&b).into_owned())
        .unwrap_or_default();
    let line = match plan(&args_words, &out, cwd_repo) {
        Plan::Nothing => None,
        Plan::Line(line) => Some(line),
        Plan::Read { repo, number } => read_line(&repo, number).await,
    };
    if let Some(line) = line {
        eprintln!("{line}");
    }
    Ok(())
}

/// One fresh read of the pull request; any failure only leaves the line out.
async fn read_line(repo: &str, number: u64) -> Option<String> {
    let client = connect(true).await.ok()?;
    let params = json!({"path": format!("repos/{repo}/pulls/{number}"), "freshSecs": 0});
    let reply = client.request(method::MUX_GITHUB_READ, params).await.ok()?;
    line_from_pull(repo, number, reply.get("data").unwrap_or(&Value::Null))
}
