//! Canonical cmux MCP instruction bytes and compact launch-source inventory.
//! Full tool schemas and skill bodies stay out of persisted session metadata.

use super::{AgentTools, MCP_TOOLS_ENV, PLUGIN_NAME, SKILL_FILES};
use crate::context_inventory::{ContextPart, estimated_tokens};

pub const BASE_INSTRUCTIONS: &str = "These tools control the cmux app and its session daemon (workspaces, screens, panes, tabs, terminals, browsers). \
    Objects have stable public ids (ws_…, screen_…, pane_…, tab_…, term_…, win_…) reported by the *_list tools; a unique prefix works, and <session>:<id> targets another session. \
    `current` is this chat's own workspace or pane; `focused` is the one the user currently has focused. \
    Mutating calls accept idempotency_key: when a call fails with state in_progress, retry it with the key from the error so it cannot apply twice. \
    Tools do not change focus unless focus: true is passed or the tool's purpose is focus. \
    In a cmux chat reply, ![alt](/abs/path.png) draws an image and [clip](/abs/path.mp4) a video player (two in one paragraph sit side by side); render({ path | pair }) draws live 1:1 HTML cards.";

/// Pure tool mechanics for code mode (without behavioral directives).
pub const CODE_MODE_INSTRUCTIONS: &str = "cmux tools run through cmux_exec scripts (`await cmux.<tool>({...})`, `await cmux.docs(\"query\")`). \
    Selectors take a public id (ws_…, screen_…, pane_…, tab_…, term_…, win_…), a unique prefix, <session>:<id>, or an exact name; workspace, screen, pane, and tab also take `current` (this chat's own) or `focused` (the one currently focused). \
    Folded servers (cu_*, secrets_*, sessions_*, subsessions_*, forum_*) expose their tool schemas and server notes via cmux.docs. \
    Mutating calls accept idempotency_key: on in_progress, retry with the key from the error; an upstream call that fails in_progress has no key and may have run, so check its effect first. \
    Tools do not change focus unless focus: true is passed or the tool's purpose is focus. \
    In a cmux chat reply, ![alt](/abs/path.png) draws an image and [clip](/abs/path.mp4) a video player (two in one paragraph sit side by side); cmux.render({ path | pair }) draws live 1:1 HTML cards.";

fn source(id: String, kind: &str, label: String, channel: &str) -> ContextPart {
    ContextPart {
        id: format!("cmux-source-{id}"),
        source: format!("cmux-{kind}"),
        label,
        tokens: 0,
        included: false,
        editable: false,
        measurement: "unavailable".into(),
        source_bytes: None,
        channel: Some(channel.into()),
        text: None,
    }
}

fn with_text(mut part: ContextPart, text: &str, included: bool) -> ContextPart {
    part.tokens = estimated_tokens(text);
    part.source_bytes = Some(text.len() as u64);
    part.text = Some(text.into());
    part.measurement = "estimated".into();
    part.included = included;
    part
}

impl AgentTools {
    /// Compact launch inputs, before folding upstreams into the cmux server.
    /// Instruction bytes share the emitter's constants. Descriptions are small;
    /// runtime schemas, credentials, plugin bodies and hook outputs are not copied.
    /// The separately captured cmux guidance owns its own row and tokens.
    pub fn context_parts(&self, claude: bool) -> Vec<ContextPart> {
        let mut parts = Vec::new();
        let cmux = self.servers.iter().find(|server| server.name == "cmux");
        let filtered =
            cmux.is_some_and(|server| server.env.iter().any(|(key, _)| key == MCP_TOOLS_ENV));
        let code_mode = cmux
            .is_some_and(|server| !server.args.iter().any(|arg| arg == "--all-tools") && !filtered);
        if cmux.is_some() {
            let (mode, instructions) = if code_mode {
                ("code mode", CODE_MODE_INSTRUCTIONS)
            } else if filtered {
                ("filtered tool listing", BASE_INSTRUCTIONS)
            } else {
                ("tool listing", BASE_INSTRUCTIONS)
            };
            parts.push(with_text(
                source(
                    "mcp-base".into(),
                    "mcp-instructions",
                    format!("cmux MCP instructions ({mode}; prompt_sources.rs)"),
                    "mcp-instructions",
                ),
                instructions,
                true,
            ));
        }
        for server in &self.servers {
            let placement =
                if server.name != "cmux" && cmux.is_some() { "folded into cmux" } else { "stdio" };
            parts.push(source(
                format!("mcp-server-{}", server.name),
                "mcp-catalog",
                format!(
                    "MCP server: {} ({placement}{}; runtime tool schemas unavailable)",
                    server.name,
                    if filtered { "; cmux tool allowlist applies" } else { "" }
                ),
                "mcp-tools",
            ));
        }
        // The Computer Use server's instructions go with its tools folded behind
        // cmux. Code mode reveals them via docs; tool listing may defer them via
        // tool search. Their load status is not known, so they are excluded from totals.
        if cmux.is_some()
            && self
                .servers
                .iter()
                .any(|server| server.name == crate::computer_use::mcp::SERVER_NAME)
        {
            parts.push(with_text(
                source(
                    "computer-use-rule".into(),
                    "mcp-instructions",
                    "Computer Use instructions (cmux_computer_use::tools::INSTRUCTIONS; loaded on demand)"
                        .into(),
                    "mcp-tool-description",
                ),
                crate::computer_use::tools::INSTRUCTIONS,
                false,
            ));
        }
        if claude && let Some(dir) = &self.user_plugin_dir {
            // The person's own skills (`agent_guidance.rs`), as Claude Code lists them.
            for skill in crate::agent_guidance::user_skills(&dir.join("skills")) {
                let text = format!("name: {}\ndescription: {}", skill.name, skill.description);
                parts.push(with_text(
                    source(
                        format!("skill-{}-{}", crate::agent_guidance::USER_PLUGIN_NAME, skill.name),
                        "skill-listing",
                        format!(
                            "Your skill: {}:{}",
                            crate::agent_guidance::USER_PLUGIN_NAME,
                            skill.name
                        ),
                        "skill-listing",
                    ),
                    &text,
                    true,
                ));
            }
        }
        if claude && self.plugin_dir.is_some() {
            for (path, body) in SKILL_FILES {
                let Some(name) = path.strip_suffix("/SKILL.md") else { continue };
                if !self.lists_skill(name) {
                    continue;
                }
                // Store only the exact name/description frontmatter. The harness
                // supplies its own catalog wrapper, hence this is an estimate.
                let Some(frontmatter) =
                    body.strip_prefix("---\n").and_then(|s| s.split_once("\n---").map(|p| p.0))
                else {
                    continue;
                };
                parts.push(with_text(
                    source(
                        format!("skill-{PLUGIN_NAME}-{name}"),
                        "skill-listing",
                        format!("Skill description: {PLUGIN_NAME}:{name} (skills/{path})"),
                        "skill-listing",
                    ),
                    frontmatter,
                    true,
                ));
            }
            parts.push(source(
                "bash-hook".into(),
                "hook",
                "Bash PreToolUse context (bg_hook.rs; generated only when a call is redirected)"
                    .into(),
                "hook-output",
            ));
        }
        parts
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "prompt_sources_tests.rs"]
mod tests;
