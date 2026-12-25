//! Which agent a CLI call runs under, from its environment: the `caller.agent`
//! claim the app reads for `browser.agents.openSignedOut` (an agent's links,
//! tabs and page calls stay out of the person's signed-in browser profiles),
//! and why an agent's `cmux open` does not take the focus.
//!
//! The variables are the agents' own marks of their child processes (Claude
//! Code's `CLAUDECODE`, Codex's thread and sandbox, OpenCode's session), an
//! acpmux agent session's shell (`ACPMUX_SESSION_ID`), and the name a caller
//! gives itself (`CMUX_AGENT_NAME`, `AI_AGENT`). Like every caller field the
//! claim grants nothing: it only makes the app treat the call as an agent's.

/// The agents and the variables that mark their processes, first match wins.
const MARKS: [(&str, &[&str]); 5] = [
    ("claude", &["CLAUDECODE", "CLAUDE_CODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID"]),
    (
        "codex",
        &[
            "CODEX_THREAD_ID",
            "CODEX_SESSION_ID",
            "CODEX_SANDBOX",
            "CODEX_SANDBOX_NETWORK_DISABLED",
            "CODEX_CI",
            "CODEX_MANAGED_BY_BUN",
        ],
    ),
    ("opencode", &["OPENCODE", "OPENCODE_PORT", "OPENCODE_SESSION_ID"]),
    ("gemini", &["GEMINI_CLI"]),
    ("agent", &["ACPMUX_SESSION_ID", "CMUX_AGENT_SESSION"]),
];

/// The agent the environment `env` reads says this process runs under, or
/// `None` for a person's shell.
pub(in crate::cli) fn agent_claim(env: impl Fn(&str) -> Option<String>) -> Option<String> {
    let set = |key: &str| env(key).map(|value| value.trim().to_owned()).filter(|v| !v.is_empty());
    if let Some(name) = set("CMUX_AGENT_NAME") {
        return Some(name);
    }
    for (agent, keys) in MARKS {
        if keys.iter().any(|key| set(key).is_some()) {
            return Some(agent.to_owned());
        }
    }
    set("AI_AGENT").map(|value| if value == "1" { "agent".to_owned() } else { value })
}

#[cfg(test)]
mod tests {
    use super::agent_claim;

    fn env(pairs: &'static [(&'static str, &'static str)]) -> impl Fn(&str) -> Option<String> {
        move |key| pairs.iter().find(|(k, _)| *k == key).map(|(_, v)| (*v).to_owned())
    }

    /// Claude Code's Bash tool runs `open URL` with `CLAUDECODE=1`: the call
    /// is Claude's, so the app opens it signed out when the person asked.
    #[test]
    fn names_the_agent_its_process_runs_under() {
        assert_eq!(agent_claim(env(&[("CLAUDECODE", "1")])).as_deref(), Some("claude"));
        assert_eq!(agent_claim(env(&[("CODEX_THREAD_ID", "t")])).as_deref(), Some("codex"));
        assert_eq!(agent_claim(env(&[("OPENCODE", "1")])).as_deref(), Some("opencode"));
        assert_eq!(agent_claim(env(&[("ACPMUX_SESSION_ID", "s1")])).as_deref(), Some("agent"));
        assert_eq!(agent_claim(env(&[("AI_AGENT", "1")])).as_deref(), Some("agent"));
        assert_eq!(agent_claim(env(&[("AI_AGENT", "amp")])).as_deref(), Some("amp"));
        assert_eq!(
            agent_claim(env(&[("CMUX_AGENT_NAME", "a201"), ("CLAUDECODE", "1")])).as_deref(),
            Some("a201")
        );
    }

    /// A person's shell names none; an empty variable is none.
    #[test]
    fn a_person_s_shell_names_no_agent() {
        assert_eq!(agent_claim(env(&[])), None);
        assert_eq!(agent_claim(env(&[("CLAUDECODE", " "), ("CMUX_TUI_TERMINAL_ID", "t1")])), None);
    }
}
