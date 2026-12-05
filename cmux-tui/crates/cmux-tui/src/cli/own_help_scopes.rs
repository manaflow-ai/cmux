//! `OWN_HELP_SCOPES`, kept out of cli.rs (god-file budget).

/// Scopes that print their own help (`cmux agents --help`) but route before
/// the parser whose `help <scope>` knows only its own scopes, so `cmux help
/// agents` answered "unknown resource scope".
pub(crate) const OWN_HELP_SCOPES: &[&str] = &[
    "agents",
    "chats",
    "board",
    "care",
    "harness",
    "remote",
    "script",
    "host",
    "github",
    "avatar",
    "chief",
    "setup",
    "device",
    "workflow",
    "remote-host",
    "computer-use",
    "chat",
    "vm",
    "env",
    "customize",
    "agent-config",
    "move",
    "teleport",
    "evacuate",
    "video",
    "feedback",
    "usage",
];
