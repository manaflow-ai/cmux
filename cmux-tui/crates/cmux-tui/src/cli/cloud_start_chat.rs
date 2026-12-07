//! Cloud v1 `cmux cloud start-chat`, `cmux cloud start-session`, and `cmux cloud resume-machine`
//! are removed: Cloud is Cloud v2 (cloud-ts, 2026-12-04).

use serde_json::json;

use super::{GlobalArgs, OutputMode};

pub(super) const START_CHAT_UNAVAILABLE: &str =
    "cmux cloud start-chat is not available: start a Cloud chat from the chat composer";
pub(super) const START_SESSION_UNAVAILABLE: &str =
    "cmux cloud start-session is not available: start a Cloud chat from the chat composer";
pub(super) const RESUME_MACHINE_UNAVAILABLE: &str =
    "cmux cloud resume-machine is not available: Cloud chats start from the chat composer";

/// `Some(exit code)` when `args` asks for a removed Cloud v1 verb (`cloud start-chat`,
/// `cloud start-session`, or `cloud resume-machine`, other than `--help`).
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let [cloud, verb, rest @ ..] = command_args.as_slice() else { return None };
    if cloud != "cloud" {
        return None;
    }
    let message = match verb.as_str() {
        "start-chat" => START_CHAT_UNAVAILABLE,
        "start-session" => START_SESSION_UNAVAILABLE,
        "resume-machine" => RESUME_MACHINE_UNAVAILABLE,
        _ => return None,
    };
    if rest.iter().any(|word| word == "--help" || word == "-h") {
        return None;
    }
    Some(refuse(&global, message))
}

/// Prints an immediate unsupported refusal for removed Cloud v1 verbs (human stderr or JSON error).
pub(super) fn refuse(global: &GlobalArgs, message: &str) -> i32 {
    match global.output {
        OutputMode::Human => {
            eprintln!("{message}");
            1
        }
        OutputMode::Quiet => 1,
        _ => super::wire::print_local_error(
            &json!({
                "code": "cloud.v1_unavailable",
                "message": message,
                "retryable": false,
            }),
            global.output,
            1,
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(list: &[&str]) -> Vec<String> {
        list.iter().map(|word| (*word).to_owned()).collect()
    }

    #[test]
    fn removed_cloud_v1_verbs_refuse_and_leave_help_alone() {
        for verb in ["start-chat", "start-session", "resume-machine"] {
            assert_eq!(run_if_requested(&words(&["cloud", verb])), Some(1), "{verb}");
            assert_eq!(run_if_requested(&words(&["cloud", verb, "--help"])), None, "{verb} --help");
        }
        assert_eq!(run_if_requested(&words(&["cloud", "list-machines"])), None);
    }
}
