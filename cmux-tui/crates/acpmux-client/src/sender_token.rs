//! The host's sender token as a client finds it (acpmux `sender_token.rs` owns what the daemon
//! does with it): the one file in a daemon's home, and which copy of it to trust.
//!
//! Every client that sends a prompt for a first-party tool presents the token of the daemon it
//! reached: the acpmux CLI, `cmux agents chat new`'s first prompt (`acpmux::deliver`), and the
//! cmux daemon's agent message pump (`cmux agents chat send`). The daemon names its home to a
//! local client at `initialize` ([`HOME_KEY`]), so a client finds the right file even when it
//! runs with another home (a Chief's shell, whose own daemon is not the app's) or the socket is
//! not in the home (`ACPMUX_SOCKET`).

use std::path::{Path, PathBuf};

/// The token file in a daemon's home.
pub const FILE: &str = "sender-token";
/// The feature a daemon lists at `initialize` when it takes the token out of every request
/// before anything reads it: a client presents the token only to such a daemon.
pub const FEATURE: &str = "senderToken";
/// The `_meta.acpmux` key a request carries the token under.
pub const META_KEY: &str = "senderToken";
/// The `_meta.acpmux` key of a local connection's `initialize` reply naming the daemon's home.
pub const HOME_KEY: &str = "home";
/// Hex characters in a token the daemon made (32 random bytes).
pub const HEX_LEN: usize = 64;

/// The token file in `home`.
pub fn path_in(home: &Path) -> PathBuf {
    home.join(FILE)
}

/// The token in `path`, when the file is one to trust: a regular file (not a link), owned by
/// this process's user, with no group or other permission bits, holding one token.
pub fn read_trusted(path: &Path) -> Option<String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let meta = std::fs::symlink_metadata(path).ok()?;
        // SAFETY: geteuid has no preconditions and cannot fail.
        let uid = unsafe { libc::geteuid() };
        if !meta.file_type().is_file() || meta.uid() != uid || meta.mode() & 0o077 != 0 {
            return None;
        }
        let text = std::fs::read_to_string(path).ok()?;
        let token = text.trim();
        (token.len() == HEX_LEN && token.bytes().all(|b| b.is_ascii_hexdigit()))
            .then(|| token.to_owned())
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        None
    }
}

/// The token in the daemon home `home`, when it is a file to trust ([`read_trusted`]).
pub fn of_home(home: &Path) -> Option<String> {
    read_trusted(&path_in(home))
}

/// The home a daemon named in its `initialize` reply (`_meta.acpmux.home`), when absolute.
pub fn home_of_initialize(reply: &serde_json::Value) -> Option<PathBuf> {
    reply
        .pointer("/_meta/acpmux")
        .and_then(|meta| meta.get(HOME_KEY))
        .and_then(serde_json::Value::as_str)
        .map(PathBuf::from)
        .filter(|home| home.is_absolute())
}

/// Whether a daemon's `initialize` reply lists [`FEATURE`] (as a feature or a capability).
pub fn listed_in_initialize(reply: &serde_json::Value) -> bool {
    ["/_meta/acpmux/features", "/_meta/acpmux/capabilities"].iter().any(|pointer| {
        reply
            .pointer(pointer)
            .and_then(serde_json::Value::as_array)
            .is_some_and(|ids| ids.iter().any(|id| id.as_str() == Some(FEATURE)))
    })
}

/// The token a client presents to the daemon whose `initialize` answered `reply`: that daemon's
/// own, from the home it named, when it takes the token out of requests ([`FEATURE`]). `None`
/// for a daemon that named no home (a remote link, or one from before [`HOME_KEY`]) or lists no
/// [`FEATURE`].
pub fn for_initialize(reply: &serde_json::Value) -> Option<String> {
    if !listed_in_initialize(reply) {
        return None;
    }
    of_home(&home_of_initialize(reply)?)
}

#[cfg(test)]
#[path = "sender_token_tests.rs"]
mod tests;
