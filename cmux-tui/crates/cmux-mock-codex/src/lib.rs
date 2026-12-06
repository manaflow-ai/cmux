//! `cmux-mock-codex`: a stand-in for `codex app-server` that makes up its turns. It speaks the
//! app-server's JSON-RPC over stdio, so acpmux runs it through the same Codex bridge as the real
//! one (`codex_app_server::is_launch` takes any program named `*-codex`), and every client (the
//! Mac's agent chat, the iPhone) sees a Codex chat: streamed reasoning and text, commands with
//! output, file edits with diffs, web searches, plans, approvals, failed turns and long answers.
//!
//! It never calls a model. It has no network code and no dependency that has any (only
//! `serde_json`), reads no credentials (only its own `CMUX_MOCK_CODEX_*` knobs, [`config`]) and
//! writes only the before text of its made-up edits under a scratch folder and the answer of an
//! `exec` to the file acpmux names. It is for stress tests: hundreds of busy chats without spending
//! anyone's usage.
//!
//! - [`exec`]: `codex exec`, acpmux's own completions (chat titles), answered with a made-up title;
//! - [`turn`]: one turn as steps (pure, seeded);
//! - [`server`]: the stdio loop that plays them;
//! - [`content`]: the made-up text;
//! - [`config`]: the knobs.

pub mod config;
pub mod content;
pub mod exec;
pub mod rng;
pub mod server;
pub mod turn;

/// What `codex --version` prints for the mock.
pub const VERSION_LINE: &str = "codex-cli 0.162.1";

/// What the program does for its arguments.
#[derive(Debug, PartialEq, Eq)]
pub enum Command {
    AppServer,
    /// `exec` and the words after it.
    Exec(Vec<String>),
    LoginStatus,
    Version,
    Usage,
}

/// Parses argv after the program name the way `codex` does: global options (`-c k=v`, `-m M`,
/// `-p P`, `--flag=v`) before the subcommand take one value each.
pub fn command(args: &[String]) -> Command {
    let mut i = 0;
    while let Some(a) = args.get(i) {
        match a.as_str() {
            "app-server" => return Command::AppServer,
            "exec" | "e" => return Command::Exec(args.get(i + 1..).unwrap_or_default().to_vec()),
            "login" if args.get(i + 1).map(String::as_str) == Some("status") => {
                return Command::LoginStatus;
            }
            "--version" | "-V" => return Command::Version,
            a if a.starts_with('-') => i += if a.contains('=') { 1 } else { 2 },
            _ => return Command::Usage,
        }
    }
    Command::Usage
}
