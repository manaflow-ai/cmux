//! `acpmux run-on MACHINE [--cwd DIR] [--timeout SECS] -- COMMAND...`: run one shell line on
//! another of the person's machines and print its output here, exiting with its exit code.
//!
//! A thin client of the remote hands `hands.bash` call (`hands/link.rs`): this process sends one
//! request to this machine's daemon over its unix socket; the daemon carries it over its kept hub
//! carrier circuit to that machine's daemon, which runs it under its own grant and policy
//! (`hands/target.rs`). No ssh, no Python, no helper per call. An output stream past 30000 bytes
//! stays there whole in a file: its head and tail print here, with the file's path.
//!
//! Exit codes: the command's own; 124 when it ran past `--timeout`; 125 when the call failed
//! (refused there, the machine unreachable, no answer), with the reason on stderr.

use std::io::Write as _;
use std::time::Duration;

use anyhow::Result;
use serde_json::{Value, json};

/// The exit code of a command cut at its timeout (as `timeout(1)`).
pub const TIMED_OUT: i32 = 124;
/// The exit code of a call that did not run the command.
pub const CALL_FAILED: i32 = 125;

#[derive(clap::Args, Debug, Clone)]
pub struct RunOnArgs {
    /// The machine, by its name in `cmux machines` (or its id).
    pub machine: String,
    /// The folder there to run in (default: the home folder there).
    #[arg(long)]
    pub cwd: Option<String>,
    /// Seconds the command may run there (at most 600).
    #[arg(long, default_value_t = 120)]
    pub timeout: u64,
    /// The command: one shell line there, its words joined with spaces as ssh does.
    #[arg(last = true, required = true, num_args = 1..)]
    pub command: Vec<String>,
}

/// The `hands.bash` params and the call's bound for `args`.
pub fn request(args: &RunOnArgs) -> (Value, Duration) {
    let secs = args.timeout.clamp(1, 600);
    let mut params = json!({"command": args.command.join(" "), "timeout_ms": secs * 1000});
    if let Some(cwd) = &args.cwd {
        params["cwd"] = json!(cwd);
    }
    (params, Duration::from_secs(secs + 10))
}

/// What to print and the exit code, from a `hands.bash` answer.
pub fn outcome(reply: &Value) -> (String, String, i32) {
    let text = |k: &str| reply.get(k).and_then(Value::as_str).unwrap_or_default().to_owned();
    let mut err = text("stderr");
    let code = if reply.get("timed_out") == Some(&Value::Bool(true)) {
        err.push_str("[cmux] the command ran past its timeout there and was stopped\n");
        TIMED_OUT
    } else {
        reply.get("exit").and_then(Value::as_i64).map(|c| c as i32).unwrap_or(CALL_FAILED)
    };
    if reply.get("exit").is_some_and(Value::is_null) && code != TIMED_OUT {
        err.push_str("[cmux] the command was ended by a signal there\n");
    }
    (text("stdout"), err, code)
}

pub async fn run(args: RunOnArgs) -> i32 {
    let (params, bound) = request(&args);
    match crate::hands::link::call(&args.machine, "hands.bash", params, bound).await {
        Ok(reply) => {
            let (out, err, code) = outcome(&reply);
            let _ = std::io::stdout().write_all(out.as_bytes());
            let _ = std::io::stdout().flush();
            let _ = std::io::stderr().write_all(err.as_bytes());
            code
        }
        Err(e) => {
            eprintln!("acpmux run-on {}: {e:#}", args.machine);
            CALL_FAILED
        }
    }
}

/// The command's entry: exits with the far command's own code.
pub async fn main(args: RunOnArgs) -> Result<()> {
    let code = run(args).await;
    if code != 0 {
        crate::cli::errors::exit_code(code);
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "run_on_tests.rs"]
mod tests;
