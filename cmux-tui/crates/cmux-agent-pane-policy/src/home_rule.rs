//! The home folder rule of a folder's trust answer that does not come from the person at the Mac
//! itself (T45): one definition for the daemon's `agent-session-trust` and `agent-session-start`
//! (cmux-tui-core, a phone or another Mac through the daemon) and for acpmux's `acp.trust.set`
//! from a phone, a Web client or a peer daemon (acpmux `server/remote_guard/home_rule.rs`).
//!
//! `/` and every folder above the user's home folder are never trusted from there, and the home
//! folder itself only once the person chose it as the chat's folder (Use Home Folder), so one
//! Trust never covers a whole home folder. The Mac's own pane holds the same line with its roots
//! ([`crate::path_policy`]: the home folder is a root only when the person granted it, and no
//! folder above it ever is).
//!
//! Pure: each caller resolves both folders first (symlinks, `..`, a trailing slash, and on macOS
//! the spelling the filesystem stores), and the comparison here is by path components.

use std::path::Path;

/// Why a folder's trust answer is refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HomeRefusal {
    /// `/`, or a folder that holds the home folder.
    AboveHome,
    /// The home folder itself, which the person did not choose. With no home folder known, every
    /// folder (the rule fails closed).
    HomeUnconfirmed,
}

impl HomeRefusal {
    /// The refusal in the words a person reads, the same from the daemon and from acpmux.
    pub fn message(self) -> &'static str {
        match self {
            Self::AboveHome => "a folder above the home folder is never trusted from here",
            Self::HomeUnconfirmed => {
                "the home folder is trusted only after the person chose it as the chat's folder"
            }
        }
    }
}

/// Whether an answer that trusts `folder` may be recorded. `folder` and `home` are already
/// resolved; `home` is None when no home folder is known. `home_confirmed`: the person chose the
/// home folder as the chat's folder.
pub fn judge(folder: &Path, home: Option<&Path>, home_confirmed: bool) -> Result<(), HomeRefusal> {
    if folder.parent().is_none() {
        return Err(HomeRefusal::AboveHome);
    }
    let chosen = if home_confirmed { Ok(()) } else { Err(HomeRefusal::HomeUnconfirmed) };
    let Some(home) = home else { return chosen };
    if folder == home {
        return chosen;
    }
    if home.starts_with(folder) { Err(HomeRefusal::AboveHome) } else { Ok(()) }
}
