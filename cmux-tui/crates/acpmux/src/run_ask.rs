//! `acpmux run-ask`: thin CLI entry wrapper over `acpmux_placement::run_ask`.

use anyhow::{Context, Result};
use std::io::Read;

pub use acpmux_placement::run_ask::*;

/// `acpmux run-ask FILE|-`: read the ask, run it, print the result JSON. A refused ask is an
/// error with its reason; a command that ran exits 0 here whatever its own exit, which the result
/// carries.
pub async fn run_cli(file: String) -> Result<()> {
    use crate::errors::{AppError, Code};
    let text = if file == "-" {
        let mut text = String::new();
        std::io::stdin().read_to_string(&mut text)?;
        text
    } else {
        std::fs::read_to_string(&file).with_context(|| format!("could not read {file}"))?
    };
    let refused =
        |r: Refusal| AppError::new(Code::Refused, "run_ask_refused", format!("not run: {r}"));
    let ask = parse(&text).map_err(refused)?;
    let cpus = std::thread::available_parallelism().map_or(1, usize::from);
    let plan = plan(&ask, cpus).map_err(refused)?;
    let remote = github_url(&ask.repo);
    let scheduler = scheduler_bin();
    let result =
        tokio::task::spawn_blocking(move || execute(&ask, &plan, &remote, &scheduler)).await??;
    crate::output::print_json(&result.to_json());
    Ok(())
}
