//! A shadow account home: a second Codex login that keeps its own `auth.json`
//! and shares everything else with the CLI's own `CODEX_HOME` (Leo,
//! 2026-11-05, pointing at T3 Code's "Shadow home path: Account-specific Codex
//! home. Keeps auth.json separate while sharing state from CODEX_HOME").
//!
//! The shadow folder holds `auth.json` and a link to every other entry of the
//! base folder (`config.toml`, `sessions/`, `AGENTS.md`, ...). Codex signs in
//! there with `CODEX_HOME=<shadow> codex login`, and its conversations land in
//! the shared `sessions/`, so a chat may move between the base login and its
//! shadows and resume the same conversation: the routing that moves a chat off
//! an account that hit its limit relies on that ([`shares_conversations`]).
//! Links are made when the route is written and refreshed at every spawn, for
//! entries the base gained since; an entry the shadow already has is kept.
use std::path::{Path, PathBuf};

/// The entries a shadow keeps of its own: its login.
const OWN: &[&str] = &["auth.json"];

/// The folder conversations live in: shared, so a chat can move.
const CONVERSATIONS: &str = "sessions";

/// The Codex CLI's own home: `$CODEX_HOME` when absolute, else `~/.codex`.
pub fn codex_base() -> Option<PathBuf> {
    std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| dirs::home_dir().map(|h| h.join(".codex")))
}

/// The Antigravity CLI's own home: the user's `$HOME`, where `agy` reads
/// `$HOME/.gemini/antigravity-cli/antigravity-oauth-token`.
pub fn antigravity_base() -> Option<PathBuf> {
    dirs::home_dir()
}

/// Safe non-auth dotfiles/directories from the user's real `$HOME` linked into an isolated
/// Antigravity account home so child shells and tools (`git`, `ssh`, `cargo`, `bun`, `npm`, ...)
/// keep working while `.gemini/antigravity-cli/antigravity-oauth-token` stays strictly isolated.
const ANTIGRAVITY_HOME_LINKS: &[&str] = &[
    ".gitconfig",
    ".ssh",
    ".config",
    ".local",
    ".cargo",
    ".rustup",
    ".npm",
    ".bun",
    ".cache",
    ".agents",
    ".zshrc",
    ".zprofile",
    ".zshenv",
    ".bashrc",
    ".profile",
    ".gnupg",
    ".kube",
    ".aws",
    ".docker",
    ".netrc",
];

/// Non-auth configuration files under `~/.gemini` shared into an Antigravity account home.
/// Auth files (`antigravity-cli/antigravity-oauth-token`, `antigravity-acp`, `oauth_creds.json`,
/// `google_accounts.json`, `state.json`) are NEVER linked.
const ANTIGRAVITY_GEMINI_LINKS: &[&str] = &[
    "GEMINI.md",
    "settings.json",
    "trustedFolders.json",
    "config",
];

/// Entries inside `.gemini/antigravity-cli` that each Antigravity account owns privately.
const ANTIGRAVITY_CLI_OWN: &[&str] = &["antigravity-oauth-token"];

/// Subdirectory inside an Antigravity account home where conversations live.
pub(crate) const ANTIGRAVITY_CONVERSATIONS: &str = ".gemini/antigravity-cli/conversations";

/// Links safe dotfiles and non-auth `.gemini` config from `user_home` into an isolated
/// Antigravity account home `home`. When `share_conversations` is true (a shadow home), also
/// links non-token entries of `.gemini/antigravity-cli` (including `conversations/`) so an active
/// chat can switch accounts without losing conversation history while keeping each account's
/// `antigravity-oauth-token` strictly separate.
#[cfg(unix)]
pub fn link_antigravity(home: &Path, user_home: &Path, share_conversations: bool) -> std::io::Result<()> {
    let gemini = home.join(".gemini");
    let cli_dir = gemini.join("antigravity-cli");
    crate::home_fs::create_dir_all(&cli_dir, 0o700)?;
    crate::home_fs::set_mode(home, 0o700)?;
    crate::home_fs::set_mode(&gemini, 0o700)?;
    crate::home_fs::set_mode(&cli_dir, 0o700)?;

    for name in ANTIGRAVITY_HOME_LINKS {
        let src = user_home.join(name);
        let dst = home.join(name);
        if src.symlink_metadata().is_ok() && dst.symlink_metadata().is_err() {
            let _ = crate::home_fs::symlink(&src, &dst);
        }
    }
    let base_gemini = user_home.join(".gemini");
    for name in ANTIGRAVITY_GEMINI_LINKS {
        let src = base_gemini.join(name);
        let dst = gemini.join(name);
        if src.symlink_metadata().is_ok() && dst.symlink_metadata().is_err() {
            let _ = crate::home_fs::symlink(&src, &dst);
        }
    }
    if share_conversations {
        let base_cli = base_gemini.join("antigravity-cli");
        crate::home_fs::create_dir_all(base_cli.join("conversations"), 0o700)?;
        let convs = cli_dir.join("conversations");
        if convs.symlink_metadata().is_ok_and(|m| !m.file_type().is_symlink()) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                format!("{} has conversations of its own; pick an empty folder", home.display()),
            ));
        }
        for entry in std::fs::read_dir(&base_cli)? {
            let name = entry?.file_name();
            if ANTIGRAVITY_CLI_OWN.iter().any(|own| name == *own) {
                continue;
            }
            let at = cli_dir.join(&name);
            if at.symlink_metadata().is_ok() {
                continue;
            }
            crate::home_fs::symlink(base_cli.join(&name), &at)?;
        }
    }
    Ok(())
}

#[cfg(not(unix))]
pub fn link_antigravity(_home: &Path, _user_home: &Path, _share_conversations: bool) -> std::io::Result<()> {
    Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "an Antigravity shadow account home needs symlinks (macOS or Linux)",
    ))
}

/// Links every entry of `base` but the login into `home`, creating both
/// folders (and the shared conversation folder) when missing. The shadow is
/// owner-only like every account home, a folder that was there before too: it
/// holds a login. Entries `home` already has stay as they are.
#[cfg(unix)]
pub fn link(home: &Path, base: &Path) -> std::io::Result<()> {
    crate::home_fs::create_dir_all(base.join(CONVERSATIONS), 0o700)?;
    crate::home_fs::create_dir_all(home, 0o700)?;
    // A folder with conversations of its own would not share the base's: refuse it, never make a
    // shadow that cannot move a chat.
    let sessions = home.join(CONVERSATIONS);
    if sessions.symlink_metadata().is_ok_and(|m| !m.file_type().is_symlink()) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::AlreadyExists,
            format!("{} has conversations of its own; pick an empty folder", home.display()),
        ));
    }
    crate::home_fs::set_mode(home, 0o700)?;
    for entry in std::fs::read_dir(base)? {
        let name = entry?.file_name();
        if OWN.iter().any(|own| name == *own) {
            continue;
        }
        let at = home.join(&name);
        if at.symlink_metadata().is_ok() {
            continue;
        }
        crate::home_fs::symlink(base.join(&name), &at)?;
    }
    Ok(())
}

/// Without symlinks a shadow would share nothing: it is refused, never made empty.
#[cfg(not(unix))]
pub fn link(_home: &Path, _base: &Path) -> std::io::Result<()> {
    Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "a shadow account home needs symlinks (macOS or Linux)",
    ))
}

/// Whether a conversation started in `a` resumes in `b`: both resolve their
/// conversation folder to the same place (the base and its shadows), for either
/// Codex (`sessions`) or Antigravity (`.gemini/antigravity-cli/conversations`).
pub fn shares_conversations(a: &Path, b: &Path) -> bool {
    let codex = match (a.join(CONVERSATIONS).canonicalize(), b.join(CONVERSATIONS).canonicalize()) {
        (Ok(a), Ok(b)) => a == b,
        _ => false,
    };
    if codex {
        return true;
    }
    match (
        a.join(ANTIGRAVITY_CONVERSATIONS).canonicalize(),
        b.join(ANTIGRAVITY_CONVERSATIONS).canonicalize(),
    ) {
        (Ok(a), Ok(b)) => a == b,
        _ => false,
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "route_shadow_tests.rs"]
mod tests;
