use super::*;
use clap::Parser as _;

#[derive(clap::Parser)]
struct Cli {
    #[command(flatten)]
    args: RunOnArgs,
}

#[test]
fn the_command_after_the_dashes_is_one_shell_line_bounded_by_the_timeout() {
    let cli =
        Cli::parse_from(["run-on", "cmux16", "--timeout", "30", "--", "ls", "-la", "|", "wc"]);
    let (params, bound) = request(&cli.args);
    assert_eq!(params, json!({"command": "ls -la | wc", "timeout_ms": 30_000}));
    assert_eq!(bound, Duration::from_secs(40));
    let cli = Cli::parse_from(["run-on", "cmux16", "--cwd", "/tmp", "--", "hostname"]);
    let (params, _) = request(&cli.args);
    assert_eq!(params, json!({"command": "hostname", "timeout_ms": 120_000, "cwd": "/tmp"}));
    assert!(Cli::try_parse_from(["run-on", "cmux16"]).is_err());
}

#[test]
fn the_exit_code_is_the_commands_or_says_why_not() {
    let (out, err, code) = outcome(&json!({"exit": 3, "stdout": "a", "stderr": "b"}));
    assert_eq!((out.as_str(), err.as_str(), code), ("a", "b", 3));
    let (_, err, code) = outcome(&json!({"exit": null, "timed_out": true}));
    assert_eq!(code, TIMED_OUT);
    assert!(err.contains("timeout"));
    let (_, err, code) = outcome(&json!({"exit": null, "timed_out": false}));
    assert_eq!(code, CALL_FAILED);
    assert!(err.contains("signal"));
}
