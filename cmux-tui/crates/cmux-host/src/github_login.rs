//! `cmux github login [status|forget]`: whether a gh login synced from a Mac sits on this host.
//!
//! The carry of a Mac's gh login to Cloud machines (cmux#57143, lifecycle in RFD 0241) was removed
//! with Cloud v1 in cmux#76577: no Mac sends it and no machine reads it, so git and gh on a Cloud
//! machine use the cmux GitHub App through the platform's git edge. That change also dropped this
//! verb while `cmux github`'s usage kept listing it, so `cmux github login status` answered
//! "unknown verb login" on every Mac and machine. This verb says the state plainly: the sync is off
//! everywhere, and whether a login carried before the removal is still on disk here (a machine
//! made before it can keep its `github.com` file in the git-hosts token folder). It never reads the token: only
//! whether the file is there, its mode and its age. `forget` removes such a leftover.

use std::path::{Path, PathBuf};

use serde_json::json;

/// The file name a carried login had in the git-hosts token folder (0600, one line).
pub const CARRIED: &str = "github.com";

/// What `login status` reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoginState {
    /// This host is a Cloud machine (its VM agent socket is there), not a Mac.
    pub cloud_machine: bool,
    /// A login carried before cmux#76577 is still on disk here.
    pub held: Option<Held>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Held {
    pub path: PathBuf,
    pub mode: u32,
    pub age_secs: Option<u64>,
}

pub fn carried_path(home: &Path) -> PathBuf {
    home.join(crate::gitlab_cli::TOKENS_DIR).join(CARRIED)
}

/// Reads the state without opening the file.
pub fn state(home: &Path, cloud_machine: bool, now: std::time::SystemTime) -> LoginState {
    use std::os::unix::fs::PermissionsExt;
    let path = carried_path(home);
    let held = std::fs::symlink_metadata(&path).ok().filter(|m| m.is_file()).map(|m| Held {
        mode: m.permissions().mode() & 0o777,
        age_secs: m.modified().ok().and_then(|t| now.duration_since(t).ok()).map(|d| d.as_secs()),
        path,
    });
    LoginState { cloud_machine, held }
}

/// The lines `login status` prints.
pub fn report(state: &LoginState) -> String {
    let sync = "gh login sync: off everywhere (removed with Cloud v1 in cmux#76577); \
                Cloud machines use the cmux GitHub App";
    let here = if state.cloud_machine {
        match &state.held {
            None => "this machine holds no synced gh login".to_owned(),
            Some(h) => format!(
                "this machine still holds a gh login synced before the removal at {} (mode {:o}{}); \
                 nothing here uses it. Remove it: cmux github login forget",
                h.path.display(),
                h.mode,
                age(h.age_secs),
            ),
        }
    } else {
        "this Mac syncs its gh login to no Cloud machine (0 machines receive it from here); \
         a machine made before the removal can keep a copy: cmux vm exec NAME -- cmux github login status"
            .to_owned()
    };
    format!("{sync}\n{here}")
}

pub fn report_json(state: &LoginState) -> serde_json::Value {
    json!({
        "sync": "off",
        "removed_in": "cmux#76577",
        "host": if state.cloud_machine { "cloud_machine" } else { "mac" },
        "held_here": state.held.is_some(),
        "held_path": state.held.as_ref().map(|h| h.path.display().to_string()),
        "held_age_secs": state.held.as_ref().and_then(|h| h.age_secs),
    })
}

fn age(secs: Option<u64>) -> String {
    match secs {
        Some(s) if s >= 86_400 => format!(", written {} d ago", s / 86_400),
        Some(s) => format!(", written {} h ago", s / 3_600),
        None => String::new(),
    }
}

/// Removes a leftover carried login; Ok(false) when there was none.
pub fn forget(home: &Path) -> std::io::Result<bool> {
    match std::fs::remove_file(carried_path(home)) {
        Ok(()) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

pub fn command(args: &[String]) -> u8 {
    let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()).map(PathBuf::from) else {
        return crate::github_cli::usage("login needs HOME");
    };
    let cloud_machine = Path::new(crate::cloud::wire::AGENT_SOCKET).exists();
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    match words.as_slice() {
        [] | ["status"] => {
            println!("{}", report(&state(&home, cloud_machine, std::time::SystemTime::now())));
            0
        }
        ["status", "--json"] | ["--json"] => {
            println!("{}", report_json(&state(&home, cloud_machine, std::time::SystemTime::now())));
            0
        }
        ["forget"] => match forget(&home) {
            Ok(true) => {
                println!("removed the synced gh login from this host");
                0
            }
            Ok(false) => {
                println!("no synced gh login on this host");
                0
            }
            Err(e) => {
                eprintln!("cmux github login: cannot remove it: {e}");
                1
            }
        },
        _ => crate::github_cli::usage("login takes status [--json] or forget"),
    }
}

#[cfg(test)]
#[path = "github_login_tests.rs"]
mod tests;
