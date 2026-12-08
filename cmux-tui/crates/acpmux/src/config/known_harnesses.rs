//! The coding agents cmux knows by name: the one table harness discovery (`discover.rs`, a
//! program on PATH becomes a harness profile) and `cmux setup mcp` (Settings > Agents > Agents on
//! This Mac: each agent, whether cmux gives it its tools, and the line that adds cmux's MCP server
//! to that agent's own config) both read, so a harness added here shows up in both, with its name
//! and its MCP line decided in the same place.
//!
//! Each [`McpAdd`] line was read from the agent CLI's own `mcp add --help` (2026-12-08): Claude Code
//! 2.x, Codex 0.13x, Gemini CLI 0.2x, Antigravity's `agy` 1.x, Grok CLI and Hermes Agent. An agent
//! whose CLI has no one-line `mcp add` names why instead, and an agent whose line nobody here has
//! read from its CLI says that, never a guess.

/// Whether a program on PATH (Cursor's installer links it as `agent`) is Cursor's `cursor-agent`.
pub use super::cursor_agent_launcher;

/// How a person adds cmux's MCP server to an agent's own config, in a terminal.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum McpAdd {
    /// The agent's CLI words that add a stdio server, with [`NAME`], [`COMMAND`] and [`ARGS`] in
    /// place of the server's name, program and its arguments.
    Line(&'static [&'static str]),
    /// No one-line add, and why (shown to the person as it is).
    None(&'static str),
    /// The same agent, config and CLI as another entry (its id): listed once, there.
    SameAs(&'static str),
}

/// [`McpAdd::Line`]'s placeholder for the server's name.
pub const NAME: &str = "{name}";
/// [`McpAdd::Line`]'s placeholder for the server's program.
pub const COMMAND: &str = "{command}";
/// [`McpAdd::Line`]'s placeholder for the server's arguments (each its own word).
pub const ARGS: &str = "{args}";

/// Whether an agent cmux starts gets cmux's MCP server.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InCmux {
    /// Typed into a cmux terminal (its shim) and in cmux's agent chats.
    TerminalsAndChats,
    /// In cmux's agent chats (its ACP `session/new`), not when typed into a terminal.
    Chats,
    /// Never: its bridge refuses per-session MCP servers (`agent_tools::NO_SESSION_MCP_FAMILIES`).
    Never,
}

/// One coding agent cmux knows by name.
#[derive(Clone, Copy, Debug)]
pub struct KnownHarness {
    /// The harness profile's name (`cmux harness run ID`, the agent marks' id).
    pub id: &'static str,
    /// The program discovery looks for on PATH to start it (an ACP adapter, or the CLI itself).
    pub bin: &'static str,
    /// The agent's own CLI, the one a person types (`pi`, though cmux starts `pi-acp`).
    pub cli: &'static str,
    /// What a person calls it; a product name, never translated.
    pub name: &'static str,
    pub in_cmux: InCmux,
    pub mcp: McpAdd,
}

const fn known(
    id: &'static str,
    bin: &'static str,
    cli: &'static str,
    name: &'static str,
    in_cmux: InCmux,
    mcp: McpAdd,
) -> KnownHarness {
    KnownHarness { id, bin, cli, name, in_cmux, mcp }
}

const NOT_READ: &str = "cmux has not checked this agent's `mcp add` yet; add cmux's server to its \
                        MCP settings the way its docs say";

/// Every agent discovery looks for on PATH, in the order Settings lists them.
pub const KNOWN_HARNESSES: &[KnownHarness] = &[
    known(
        "claude",
        "claude",
        "claude",
        "Claude Code",
        InCmux::TerminalsAndChats,
        McpAdd::Line(&["mcp", "add", "--scope", "user", NAME, "--", COMMAND, ARGS]),
    ),
    // Codex runs in chats through the codex-acp adapter; a person's own CLI is `codex`.
    known(
        "codex",
        "codex-acp",
        "codex",
        "Codex",
        InCmux::TerminalsAndChats,
        McpAdd::Line(&["mcp", "add", NAME, "--", COMMAND, ARGS]),
    ),
    // Its `mcp add` writes the project's settings unless told `--scope user`.
    known(
        "gemini",
        "gemini",
        "gemini",
        "Gemini CLI",
        InCmux::Chats,
        McpAdd::Line(&["mcp", "add", "--scope", "user", NAME, COMMAND, ARGS]),
    ),
    // Google Antigravity's CLI speaks ACP itself since 1.5: `agy acp`
    // (antigravity.google/docs/ide/extensions/acp). Its flags go before the name.
    known(
        "antigravity",
        "agy",
        "agy",
        "Antigravity CLI",
        InCmux::Chats,
        McpAdd::Line(&["mcp", "add", NAME, "--", COMMAND, ARGS]),
    ),
    known(
        "opencode",
        "opencode",
        "opencode",
        "OpenCode",
        InCmux::Chats,
        McpAdd::None(
            "OpenCode's `opencode mcp add` asks its questions one by one; run it and give cmux's \
             server as a local command",
        ),
    ),
    known(
        "opencode-v2",
        "opencode2",
        "opencode2",
        "OpenCode",
        InCmux::Chats,
        McpAdd::SameAs("opencode"),
    ),
    // pi (earendil-works/pi) speaks ACP through the pi-acp adapter,
    // which spawns `pi --mode rpc`: `bun add -g pi-acp`.
    known(
        "pi",
        "pi-acp",
        "pi",
        "Pi",
        InCmux::Chats,
        McpAdd::None("Pi has no MCP support by design"),
    ),
    // Cursor's CLI speaks ACP itself: `cursor-agent acp` (newer installs
    // name the launcher `agent`; see `cursor_agent_launcher` in discover.rs).
    known(
        "cursor",
        "cursor-agent",
        "cursor-agent",
        "Cursor",
        InCmux::Chats,
        McpAdd::None(
            "Cursor's CLI has no `mcp add`; add cmux's server to ~/.cursor/mcp.json, then `cursor-agent \
             mcp enable cmux`",
        ),
    ),
    // Grok (xAI's grok CLI) speaks ACP itself: `grok agent stdio`.
    known(
        "grok",
        "grok",
        "grok",
        "Grok CLI",
        InCmux::Chats,
        McpAdd::Line(&["mcp", "add", "--scope", "user", NAME, "--", COMMAND, ARGS]),
    ),
    // Hermes Agent (NousResearch/hermes-agent) speaks ACP itself:
    // `hermes acp`. Its provider and model come from ~/.hermes
    // (`hermes model`). `--args` takes the rest of the line.
    known(
        "hermes",
        "hermes",
        "hermes",
        "Hermes Agent",
        InCmux::Chats,
        McpAdd::Line(&["mcp", "add", NAME, "--command", COMMAND, "--args", ARGS]),
    ),
    known("deepseek", "dsh", "dsh", "DeepSeek", InCmux::Chats, McpAdd::None(NOT_READ)),
    // oh-my-pi (can1357/oh-my-pi), a pi fork with a native ACP server.
    known("omp", "omp", "omp", "oh-my-pi", InCmux::Chats, McpAdd::None(NOT_READ)),
    // Prime Agent (PrimeIntellect-ai/prime-agent), a pi fork: `--mode acp`.
    known(
        "prime",
        "prime-agent",
        "prime-agent",
        "Prime Agent",
        InCmux::Chats,
        McpAdd::None(NOT_READ),
    ),
    // OpenClaw (openclaw/openclaw): `openclaw acp`, a bridge to its own Gateway. Its bridge
    // refuses per-session MCP servers (`agent_tools::NO_SESSION_MCP_FAMILIES`); a Chief turn
    // reaches it through the Chief's own OpenClaw home (optchat-chief `brain_home.rs`).
    known("openclaw", "openclaw", "openclaw", "OpenClaw", InCmux::Never, McpAdd::None(NOT_READ)),
    // Kiro CLI (Amazon's `kiro-cli`) speaks ACP itself: `kiro-cli acp` (kiro.dev/docs/cli/acp/).
    known("kiro", "kiro-cli", "kiro-cli", "Kiro", InCmux::Chats, McpAdd::None(NOT_READ)),
    // Claude through the subrouter account pool: `sr claude proxy`.
    // Only when a user names `claude-sr`; never a default or fallback.
    known(
        "claude-sr",
        "sr",
        "claude",
        "Claude Code",
        InCmux::TerminalsAndChats,
        McpAdd::SameAs("claude"),
    ),
];

/// The agent named `id`, if cmux knows it.
pub fn known_harness(id: &str) -> Option<&'static KnownHarness> {
    KNOWN_HARNESSES.iter().find(|harness| harness.id == id)
}

impl KnownHarness {
    /// Whether Settings lists it as an agent of its own (not one sharing another's config).
    pub fn listed(&self) -> bool {
        !matches!(self.mcp, McpAdd::SameAs(_))
    }

    /// The words after [`Self::cli`] that add an MCP server named `name` running `command` with
    /// `args` to this agent's own config, or `None` when it has no one-line add.
    pub fn mcp_add_args(&self, name: &str, command: &str, args: &[&str]) -> Option<Vec<String>> {
        let McpAdd::Line(words) = self.mcp else { return None };
        let mut out = Vec::with_capacity(words.len() + args.len());
        for word in words {
            match *word {
                NAME => out.push(name.to_owned()),
                COMMAND => out.push(command.to_owned()),
                ARGS => out.extend(args.iter().map(|arg| (*arg).to_owned())),
                literal => out.push(literal.to_owned()),
            }
        }
        Some(out)
    }

    /// Why it has no one-line add, when it has none.
    pub fn mcp_note(&self) -> Option<&'static str> {
        match self.mcp {
            McpAdd::None(why) => Some(why),
            McpAdd::Line(_) | McpAdd::SameAs(_) => None,
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "known_harnesses_tests.rs"]
mod tests;
