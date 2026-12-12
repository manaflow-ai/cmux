//! A sleep loop in an agent's background task keeps the shell and any remote probes alive.
//! Recognize simple loop bodies and return a bounded event wait for the same condition.

use std::borrow::Cow;

use crate::rpc::RpcError;
use crate::run_elsewhere::shell_quote;
use crate::shell_words::{Command, lex};
use serde_json::{Value, json};

pub(crate) fn prepare(
    script: &str,
    stable: bool,
    timeout: Option<u64>,
) -> Result<(Cow<'_, str>, Option<u64>), RpcError> {
    // Stable workflow tasks must keep their recorded identity across daemon versions.
    if stable {
        return Ok((Cow::Borrowed(script), timeout));
    }
    if let Some(reason) = polling_refusal(script) {
        return Err(RpcError::invalid_params(reason));
    }
    let (command, default_timeout) = prepare_wait(script);
    Ok((command, timeout.or(default_timeout)))
}

pub(crate) fn bash_refusal(input: &Value) -> Option<Value> {
    let reason = polling_refusal(input.pointer("/tool_input/command")?.as_str()?)?;
    Some(json!({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "deny",
        "permissionDecisionReason": reason,
    }}))
}

/// A standalone wait, optionally followed by one output truncation stage.
fn prepare_wait(script: &str) -> (Cow<'_, str>, Option<u64>) {
    let mut words = script.split_whitespace();
    if !matches!(
        (words.next(), words.next()),
        (Some("cmux-gh" | "glaeda-gh"), Some("wait"))
            | (Some("wait_for"), Some("file" | "time" | "pid"))
    ) {
        return (Cow::Borrowed(script), None);
    }
    let Some(parsed) = lex(script) else {
        return (Cow::Borrowed(script), None);
    };
    let wait = match parsed.commands.as_slice() {
        [wait] => wait,
        [wait, stage] if wait.pipeline == stage.pipeline => wait,
        _ => return (Cow::Borrowed(script), None),
    };
    let timeout =
        (!wait.words.iter().any(|word| word == "--timeout" || word.starts_with("--timeout=")))
            .then_some(crate::bg_run::MAX_TIMEOUT_SECONDS);
    let command = crate::acpmux_mcp::bg::without_trailing_truncation(script)
        .map_or(Cow::Borrowed(script), |(command, _)| Cow::Owned(command));
    (command, timeout)
}

fn polling_refusal(script: &str) -> Option<String> {
    // The normal launcher path does no shell parsing.
    if !script.contains("sleep") {
        return None;
    }
    let lexed = lex(script)?;
    let mut commands = lexed.commands.as_slice();
    while let Some((head, rest)) = commands.split_first() {
        commands = rest;
        let argv = words(head);
        let [kind @ ("until" | "while"), condition @ ..] = argv.as_slice() else {
            continue;
        };
        if !sleep_body(rest) {
            continue;
        }
        let replacement = if *kind == "until" {
            until_wait(condition)
        } else {
            match condition {
                ["!", condition @ ..] => until_wait(condition),
                ["kill", "-0", pid] if pid.parse::<u32>().is_ok_and(|pid| pid > 0) => {
                    Some(wait_line(&format!("pid {pid}"), ""))
                }
                _ => None,
            }
        };
        return Some(match replacement {
            Some(command) => format!("This background command polls with sleep. Start this bounded event wait instead: {command}"),
            None => "This background command polls with sleep. Use a bounded wait for the condition: `cmux-gh wait file PATH --timeout 600 --max 600`, `cmux-gh wait pid PID --timeout 600 --max 600`, or `cmux-gh wait until WHEN --timeout 600`. For a background task, Actions run or pull request, use run_wait.".to_owned(),
        });
    }
    None
}

fn words(command: &Command) -> Vec<&str> {
    command.words.iter().map(String::as_str).collect()
}

fn sleep_body(commands: &[Command]) -> bool {
    let Some((first, rest)) = commands.split_first() else {
        return false;
    };
    let first = words(first);
    let (body, rest) = match first.as_slice() {
        ["do"] => {
            let Some((sleep, rest)) = rest.split_first() else {
                return false;
            };
            (words(sleep), rest)
        }
        ["do", ..] => (first.into_iter().skip(1).collect(), rest),
        _ => return false,
    };
    // A side-effecting or compound body may be doing real work between delays.
    matches!(body.as_slice(), ["sleep", _] | ["/bin/sleep", _] | ["/usr/bin/sleep", _])
        && rest.first().is_some_and(|end| matches!(words(end).as_slice(), ["done"]))
}

fn until_wait(condition: &[&str]) -> Option<String> {
    match condition {
        ["reach", host, remote] if safe_operand(host) && !host.contains('/') => {
            let remote = lex(remote)?;
            let [check] = remote.commands.as_slice() else {
                return None;
            };
            if !remote.subs.is_empty() || !remote.heredocs.is_empty() {
                return None;
            }
            let command = file_wait(&words(check))?;
            Some(format!("reach {} {}", shell_quote(host), shell_quote(&command)))
        }
        _ => file_wait(condition),
    }
}

fn file_wait(condition: &[&str]) -> Option<String> {
    match condition {
        ["[", flag @ ("-e" | "-s"), path, "]"] | ["test", flag @ ("-e" | "-s"), path]
            if safe_operand(path) =>
        {
            let args = format!("file {}", shell_quote(path));
            Some(if *flag == "-s" {
                wait_line(&args, " --nonempty")
            } else {
                wait_line(&format!("{args} --exists"), "")
            })
        }
        ["grep", "-q", pattern, path] if safe_operand(path) && safe_operand(pattern) => {
            // Only suggest exact equivalents for simple strings. grep and wait_for use
            // different regex dialects.
            let literal = pattern.chars().all(|c| c.is_ascii_alphanumeric() || " _-".contains(c));
            literal.then(|| {
                wait_line(
                    &format!("file {} --contains {}", shell_quote(path), shell_quote(pattern)),
                    "",
                )
            })
        }
        _ => None,
    }
}

/// Prefer the kernel-backed listener where installed. cmux-gh's local waits
/// are available on hosts that install the GitHub tooling alone.
fn wait_line(args: &str, wait_for_only: &str) -> String {
    format!(
        "if command -v wait_for >/dev/null 2>&1; then wait_for {args}{wait_for_only} --timeout 10m; else cmux-gh wait {args} --timeout 600 --max 600; fi"
    )
}

fn safe_operand(word: &str) -> bool {
    !word.is_empty()
        && !word.starts_with('-')
        && !word.contains(['$', '`', '*', '?', '[', ']', '~', '\n', '\r', '<', '>'])
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn bg_wait_command_refuses_local_and_remote_polling_with_bounded_replacements() {
        for (command, fragments) in [
            (
                "until [ -s '/tmp/build log' ]; do sleep 10; done",
                ["wait_for file", "/tmp/build log", "--nonempty", "--timeout 10m"],
            ),
            (
                "until reach build-host 'grep -q READY /tmp/status'; do sleep 15; done",
                ["reach", "build-host", "--contains", "--timeout 10m"],
            ),
            ("while kill -0 123; do\n sleep 2\ndone", ["wait_for pid", "123", "--timeout", "10m"]),
        ] {
            let reason = polling_refusal(command).expect(command);
            for fragment in fragments {
                assert!(reason.contains(fragment), "{reason}");
            }
            assert!(reason.contains("cmux-gh wait"), "{reason}");
            assert!(reason.contains("--timeout 600 --max 600"), "{reason}");
        }
    }

    #[test]
    fn bg_wait_command_bash_hook_refuses_a_foreground_loop_too() {
        let input = json!({"tool_input": {
            "command": "until test -e /tmp/ready; do sleep 5; done",
            "run_in_background": false,
        }});
        let answer = bash_refusal(&input).expect("foreground polling refusal");
        assert_eq!(answer["hookSpecificOutput"]["permissionDecision"], "deny");
        assert!(
            answer["hookSpecificOutput"]["permissionDecisionReason"]
                .as_str()
                .is_some_and(|text| text.contains("wait_for file") && text.contains("--timeout"))
        );
    }

    #[test]
    fn bg_wait_command_drops_truncation_and_defaults_to_a_bound() {
        let wait = "cmux-gh wait pr owner/repo#12";
        let script = format!("{wait} | tail -3");
        let (command, bound) = prepare_wait(&script);
        assert_eq!(command, wait);
        assert_eq!(bound, Some(crate::bg_run::MAX_TIMEOUT_SECONDS));

        let explicit = "wait_for pid 123 --timeout 10m";
        assert_eq!(prepare_wait(explicit), (Cow::Borrowed(explicit), None));

        let compound = "cmux-gh wait pr owner/repo#12; cat log | tail -3";
        assert_eq!(prepare_wait(compound), (Cow::Borrowed(compound), None));
    }

    #[test]
    fn bg_wait_command_leaves_regular_commands_and_side_effecting_loops_alone() {
        for command in [
            "printf '%s' 'until test -e /tmp/f; do sleep 10; done'",
            "while true; do echo step; sleep 1; done",
            "cat <<'EOF'\nuntil test -e /tmp/f; do sleep 10; done\nEOF",
            "sleep 0.1; echo done",
            "cmux-gh wait pr owner/repo#12 --timeout 600",
        ] {
            assert_eq!(polling_refusal(command), None, "{command}");
        }
    }
}
