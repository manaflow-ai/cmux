//! What an agent is called, as the GUI chat names it (`webviews/.../agents.ts` `agentDisplayName`,
//! 7b72b14d1187: "DeepSeek", not "Deepseek"). acpmux names a harness by its config id ("codex",
//! "claude-sr", "providers/deepseek"), which is not what the agent is called.

const KNOWN: &[(&str, &str)] = &[
    ("claude", "Claude Code"),
    ("codex", "Codex"),
    ("gemini", "Antigravity"),
    ("muse", "Muse Code"),
    ("opencode", "OpenCode"),
    ("cursor", "Cursor"),
    ("pi", "Pi"),
    ("goose", "Goose"),
    ("amp", "Amp"),
    ("qwen", "Qwen Code"),
    ("copilot", "GitHub Copilot"),
    ("aider", "Aider"),
    ("deepseek", "DeepSeek"),
    ("kiro", "Kiro"),
    ("ollama", "Ollama"),
    ("chief", "Chief"),
];

fn words(id: &str) -> impl Iterator<Item = &str> {
    // A peer's harness ("providers/deepseek") is named by its last part.
    let id = id.rsplit('/').next().unwrap_or(id);
    id.split(|c: char| c == '-' || c == '_' || c.is_whitespace()).filter(|w| !w.is_empty())
}

/// The name this app knows a harness id as ("claude-sr" is Claude Code), or None.
pub(crate) fn known(id: &str) -> Option<&'static str> {
    let key = words(id).next()?;
    KNOWN.iter().find(|(k, _)| key.eq_ignore_ascii_case(k)).map(|(_, name)| *name)
}

/// The agent's name for a harness id; an unknown id is title-cased ("my-agent" is "My Agent").
pub(crate) fn display_name(id: &str) -> String {
    if let Some(name) = known(id) {
        return name.to_owned();
    }
    let mut out = String::with_capacity(id.len());
    for w in words(id) {
        if !out.is_empty() {
            out.push(' ');
        }
        let mut c = w.chars();
        if let Some(first) = c.next() {
            out.extend(first.to_uppercase());
            out.push_str(c.as_str());
        }
    }
    if out.is_empty() { id.to_owned() } else { out }
}

#[cfg(test)]
#[path = "agent_names_tests.rs"]
mod tests;
