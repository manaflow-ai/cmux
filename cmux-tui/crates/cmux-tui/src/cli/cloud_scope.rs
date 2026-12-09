//! The `cmux` CLI on a cmux Cloud machine, in an agent chat's processes: only what cmux-host's
//! one table lists (`cloud/agent_scope.rs`). Anything else answers with one plain line naming
//! what works here, instead of a person's command failing somewhere deeper (Leo, 2026-12-01:
//! "cloud machines need to be able to have a scoped set of cli commands/mcp").
//!
//! A convenience, not the guard: the machine's agent socket and its own `vm` install credential
//! are, server-side. Off a Cloud machine, or outside an agent chat (the machine's services, a
//! person's ssh shell), nothing changes.

use cmux_host::cloud::agent_scope::{self, CliRoute};

/// Env an agent chat's processes carry (acpmux `agent/command.rs`, `agent_tools.rs`).
const CHAT_ENV: [&str; 2] = ["ACPMUX_SESSION_ID", "CMUX_AGENT_SESSION"];

fn in_agent_chat() -> bool {
    CHAT_ENV.iter().any(|k| std::env::var_os(k).is_some_and(|v| !v.is_empty()))
}

/// The leading words of a command: up to its first flag.
fn leading(words: &[String]) -> Vec<&str> {
    words.iter().map(String::as_str).take_while(|w| !w.starts_with('-')).collect()
}

/// The failure for `words` on a Cloud machine, or `None` when it runs.
pub(super) fn refusal(words: &[String]) -> Option<(&'static str, String)> {
    let lead = leading(words);
    // `cmux --help`, `cmux --version`: a first word that is a flag is help.
    if lead.is_empty() {
        return None;
    }
    match agent_scope::cli_route(&lead) {
        CliRoute::Verb(_) | CliRoute::Plumbing => None,
        CliRoute::Missing(why) => Some(("cloud.not_available_yet", why.to_owned())),
        CliRoute::Refused => {
            Some(("cloud.not_available", agent_scope::refusal_text(&lead.join(" "))))
        }
    }
}

/// Whether the scope applies to this process: an agent chat on a Cloud machine.
pub(super) fn applies() -> bool {
    in_agent_chat() && acpmux::cloud_host::is_cloud_vm()
}

/// The `cmux` MCP server's refusal of its own tool `name` on a Cloud machine, or `None`.
pub(super) fn mcp_refusal(name: &str) -> Option<String> {
    if agent_scope::mcp_allows(name) {
        return None;
    }
    Some(agent_scope::mcp_missing(name).map_or_else(
        || {
            format!(
                "{name} is not available from a Cloud machine. What works here: {}.",
                agent_scope::list_text()
            )
        },
        str::to_owned,
    ))
}

/// Refuses a command out of scope, when this is an agent chat on a Cloud machine.
pub(super) fn run_if_refused(args: &[String]) -> Option<i32> {
    if !applies() {
        return None;
    }
    let (global, words) = super::parse_globals(args).ok()?;
    let (code, message) = refusal(&words)?;
    Some(super::app::failure(code, &format!("cmux: {message}"), global.output, 2))
}

#[cfg(test)]
mod tests {
    use super::refusal;

    fn words(line: &str) -> Vec<String> {
        line.split(' ').filter(|w| !w.is_empty()).map(str::to_owned).collect()
    }

    #[test]
    fn listed_commands_run_and_others_say_what_works() {
        for ok in [
            "machine info",
            "machine request --vcpu 8 --for build",
            "machine resize L --for build",
            "machine keep-warm --hours 2 --for x",
            "machine preview 3000",
            "chat move --on local",
            "capabilities",
            "github credential get",
            "agent hook emit",
            "--help",
            "",
        ] {
            assert_eq!(refusal(&words(ok)), None, "{ok}");
        }
        let (code, message) = refusal(&words("vm resize dev --size xl")).unwrap();
        assert_eq!(code, "cloud.not_available");
        assert!(message.starts_with("`cmux vm resize dev` is not available from a Cloud machine."));
        assert!(message.contains("`cmux machine resize`"), "{message}");
        let (code, message) = refusal(&words("machine pause")).unwrap();
        assert_eq!(code, "cloud.not_available_yet");
        assert!(message.contains("not available yet"), "{message}");
    }
}
