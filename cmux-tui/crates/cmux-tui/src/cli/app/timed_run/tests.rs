use std::time::Duration;

use serde_json::{Value, json};

use super::super::{AppCommand, WAITING_RUN_TIMEOUT, parse};
use super::waiting;

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

/// `cmux cloud exec --timeout-ms MS` (and `cmux vm exec NAME --timeout-ms MS -- CMD`, which runs
/// it) sends the app `timeoutMs` and waits past it. Before, the CLI refused the flag its own `vm
/// exec --help` lists: "--timeout-ms is not an argument of `cloud exec`", and a command over 25 s
/// could not run through the app at all.
#[test]
fn cloud_exec_sends_timeout_ms_and_waits_past_it() {
    let run = |extra: &[&str]| {
        let mut words = vec!["cloud", "exec", "--target", "machine:vm_1", "--command", "sleep 50"];
        words.extend_from_slice(extra);
        match parse(&args(&words)) {
            Ok(Some(AppCommand::Call { method, params, timeout, .. })) => (method, params, timeout),
            other => panic!("{words:?}: expected one action.run call, got {other:?}"),
        }
    };
    let (method, params, timeout) = run(&["--timeout-ms", "60000"]);
    assert_eq!(method, "action.run");
    assert_eq!(params["action"], "cloud exec");
    assert_eq!(params["args"]["timeoutMs"], "60000");
    assert_eq!(params["args"]["command"], "sleep 50");
    assert_eq!(timeout, Some(Duration::from_secs(75)), "60 s, the app's 10 s, 5 s for the answer");
    // At most the catalog's 5 minutes; without the flag, the usual wait.
    assert_eq!(run(&["--timeout-ms", "900000"]).2, Some(Duration::from_secs(315)));
    assert_eq!(run(&[]).2, Some(WAITING_RUN_TIMEOUT));
    assert_eq!(run(&["--timeout-ms", "1000"]).2, Some(WAITING_RUN_TIMEOUT));
}

/// `cmux mcp` sends what the agent typed: a number, a whole float, or another spelling the app
/// takes. An action the catalog gives no `timeoutMs` waits as usual.
#[test]
fn mcp_runs_wait_past_timeout_ms_in_any_spelling() {
    let mcp = |action: &str, args: Value| {
        waiting(action, &json!({ "action": action, "wait": true, "args": args }))
    };
    assert_eq!(mcp("cloud exec", json!({ "timeoutMs": 60000 })), Duration::from_secs(75));
    assert_eq!(mcp("cloudExec", json!({ "timeoutMs": 60000.0 })), Duration::from_secs(75));
    assert_eq!(mcp("cloud exec", json!({ "timeout_ms": "60000" })), Duration::from_secs(75));
    assert_eq!(mcp("cloud exec", json!({ "timeoutMs": 60000.5 })), WAITING_RUN_TIMEOUT);
    assert_eq!(mcp("cloud files-list", json!({ "timeoutMs": 60000 })), WAITING_RUN_TIMEOUT);
}
