//! What the person configured for Claude Code and Codex, read and edited in those agents' own
//! files, so cmux can show it and change it without the agent's own CLI (Settings > MCP Servers
//! "Claude Code & Codex", behind Labs `labs.agentCustomization`; `cmux agent-config`).
//!
//! Leo, 2026-11-19: "when I say Claude Code, when I say Codex [...] I need you guys to be, like,
//! doing the thing. Like, actually looking at the functionality".
//!
//! One module per part of an agent's setup ([`mcp`] first, then [`hooks`]: every hook in Claude
//! Code's settings files and Codex's hooks.json, by event, turned off and on, and [`skills`] for
//! skills and slash commands, [`subagents`] for Claude Code's subagents (`.claude/agents`), and [`settings`] for each agent's effective settings and the curated
//! keys cmux edits: model, permission or approval mode, sandbox, env masked); [`paths`] names every file each agent
//! reads, so the modules agree on where things live. Every edit round-trips: unknown keys,
//! comments and key order stay as they were ([`ojson`] for JSON, `toml_edit` for TOML), the write
//! is atomic and keeps the file before it beside it ([`fsio`]), and nothing a server holds as a
//! secret (an env value, a header) leaves this crate unmasked.

#[cfg(feature = "full")]
pub mod commands;
pub mod frontmatter;
#[cfg(feature = "full")]
pub mod fsio;
#[cfg(feature = "full")]
pub mod hooks;
#[cfg(feature = "full")]
pub mod hooks_cli;
#[cfg(feature = "full")]
mod hooks_ojson;
#[cfg(feature = "full")]
pub mod hooks_paths;
#[cfg(feature = "full")]
pub mod mcp;
#[cfg(feature = "full")]
pub mod ojson;
#[cfg(feature = "full")]
mod ordered_json;
#[cfg(feature = "full")]
pub mod paths;
#[cfg(feature = "full")]
pub mod settings;
#[cfg(feature = "full")]
pub mod skills;
#[cfg(feature = "full")]
pub mod subagents;
#[cfg(feature = "full")]
pub mod write;

#[cfg(feature = "full")]
pub use paths::Homes;

/// The two agents whose own setup cmux reads.
#[cfg(feature = "full")]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Agent {
    Claude,
    Codex,
}

#[cfg(feature = "full")]
impl Agent {
    pub const ALL: [Agent; 2] = [Agent::Claude, Agent::Codex];

    /// The name the CLI and the page use: `claude` or `codex`.
    pub fn id(self) -> &'static str {
        match self {
            Agent::Claude => "claude",
            Agent::Codex => "codex",
        }
    }

    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "claude" | "claude-code" | "claudecode" => Some(Agent::Claude),
            "codex" => Some(Agent::Codex),
            _ => None,
        }
    }
}

#[cfg(test)]
mod feature_gate_tests {
    use crate::frontmatter::name_and_description;

    #[test]
    fn frontmatter_works_without_full_feature() {
        let doc = "---
name: demo-skill
description: A tiny test skill
---
body
";
        assert_eq!(
            name_and_description(doc),
            Some(("demo-skill".to_string(), "A tiny test skill".to_string())),
        );
    }
}
