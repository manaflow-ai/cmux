//! `cmux-mock-codex`: a stand-in for `codex app-server` that makes up its turns. It speaks the
//! app-server's JSON-RPC over stdio, so acpmux runs it through the same Codex bridge as the real
//! one (`codex_app_server::is_launch` takes any program named `*-codex`), and every client (the
//! Mac's agent chat, the iPhone) sees a Codex chat: streamed reasoning and text, commands with
//! output, file edits with diffs, web searches, plans, approvals, failed turns and long answers.
//!
//! It never calls a model. It has no network code and no dependency that has any (only
//! `serde_json`; its one socket is the Unix socket `--listen unix://PATH` names, [`listen`]), reads no credentials (only its own `CMUX_MOCK_CODEX_*` knobs, [`config`]) and
//! writes only the before text of its made-up edits under a scratch folder and the answer of an
//! `exec` to the file acpmux names. It is for stress tests: hundreds of busy chats without spending
//! anyone's usage.
//!
//! - [`exec`]: `codex exec`, acpmux's own completions (chat titles), answered with a made-up title;
//! - [`turn`]: one turn as steps (pure, seeded);
//! - [`server`]: the loop that plays them, for one client on stdio or many on a socket;
//! - [`listen`], [`ws`]: `app-server --listen unix://PATH`, the shared server acpmux's Codex pool
//!   runs for many chats (off unless `CMUX_MOCK_CODEX_POOL=1` makes `app-server --help` offer it);
//! - [`content`]: the made-up text;
//! - [`config`]: the knobs.

pub mod config;
pub mod content;
pub mod exec;
#[cfg(unix)]
pub mod listen;
pub mod rng;
pub mod server;
pub mod turn;
pub mod ws;

/// What `codex --version` prints for the mock.
pub const VERSION_LINE: &str = "codex-cli 0.162.1";

/// What the program does for its arguments.
#[derive(Debug, PartialEq, Eq)]
pub enum Command {
    /// `app-server` and the words after it ([`serving`]).
    AppServer(Vec<String>),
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
            "app-server" => {
                return Command::AppServer(args.get(i + 1..).unwrap_or_default().to_vec());
            }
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

/// How `app-server` serves.
#[derive(Debug, PartialEq, Eq)]
pub enum Serving {
    /// One client on stdio: an app-server per chat, as always.
    Stdio,
    /// `--help`, when the mock offers the shared server: [`HELP`] on stdout.
    Help,
    /// `--listen unix://PATH`: many clients on the Unix socket at this path.
    Listen(std::path::PathBuf),
    /// A `--listen` the mock does not serve; what to say.
    Refused(String),
}

/// What `app-server --help` prints when `CMUX_MOCK_CODEX_POOL` is on. acpmux pools a Codex whose
/// help names `unix://` (`codex_pool::serves_unix`).
pub const HELP: &str = "\
Run the app server (cmux-mock-codex: a mock with no model, no network and no account)

Usage: cmux-mock-codex app-server [OPTIONS]

Options:
  -c, --config <key=value>  Accepted and ignored
      --listen <URL>        Transport endpoint URL. Supported values: `stdio://` (default),
                            `unix://PATH`
  -h, --help                Print help";

/// How `app-server REST` serves. `pool` is the `CMUX_MOCK_CODEX_POOL` knob: without it `--help`
/// offers nothing and is served as before (stdio), so acpmux keeps an app-server per chat. A
/// `--listen` is honoured either way: only a caller that read the help passes one.
pub fn serving(rest: &[String], pool: bool) -> Serving {
    let mut listen = None;
    let mut words = rest.iter();
    while let Some(word) = words.next() {
        match word.as_str() {
            "--help" | "-h" if pool => return Serving::Help,
            "--listen" => listen = Some(words.next().cloned().unwrap_or_default()),
            w => {
                if let Some(url) = w.strip_prefix("--listen=") {
                    listen = Some(url.to_owned());
                }
            }
        }
    }
    match listen.as_deref() {
        None | Some("stdio://") => Serving::Stdio,
        Some(url) => match url.strip_prefix("unix://").filter(|path| !path.is_empty()) {
            Some(path) => Serving::Listen(path.into()),
            None => Serving::Refused(format!(
                "--listen {url}: the mock serves stdio:// and unix://PATH only"
            )),
        },
    }
}
