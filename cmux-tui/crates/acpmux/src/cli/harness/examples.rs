//! Shipped harness profile examples (`cmux harness add --example`).

/// Example profiles shipped with acpmux, by id (`harness add --example`).
pub const EXAMPLES: &[(&str, &str)] = &[
    ("claude", include_str!("../../../harnesses/claude.toml")),
    ("codex", include_str!("../../../harnesses/codex.toml")),
    ("opencode", include_str!("../../../harnesses/opencode.toml")),
    ("cursor", include_str!("../../../harnesses/cursor.toml")),
    ("pi", include_str!("../../../harnesses/pi.toml")),
    ("gemini", include_str!("../../../harnesses/gemini.toml")),
    ("antigravity", include_str!("../../../harnesses/antigravity.toml")),
    ("aider", include_str!("../../../harnesses/aider.toml")),
    ("muse", include_str!("../../../harnesses/muse.toml")),
    ("muse-terminal", include_str!("../../../harnesses/muse-terminal.toml")),
    ("unii", include_str!("../../../harnesses/unii.toml")),
    ("hermes", include_str!("../../../harnesses/hermes.toml")),
    ("openclaw", include_str!("../../../harnesses/openclaw.toml")),
    ("kiro", include_str!("../../../harnesses/kiro.toml")),
];

/// An example by id or by its longer name (`claude-code`, `gemini-cli`).
pub fn example(name: &str) -> Option<&'static str> {
    let id = match name {
        "claude-code" => "claude",
        "gemini-cli" => "gemini",
        "agy" | "antigravity-cli" => "antigravity",
        "muse-code" => "muse",
        "hermes-agent" => "hermes",
        "cursor-agent" | "cursor-cli" => "cursor",
        "kiro-cli" | "kiro-code" => "kiro",
        "aider-terminal" | "terminal" => "aider",
        other => other,
    };
    EXAMPLES.iter().find(|(e, _)| *e == id).map(|(_, text)| *text)
}
