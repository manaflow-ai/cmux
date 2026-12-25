//! Compose login and profile paths with the selected app's CLI first.

use super::*;

/// A profile's, preset's or session's own PATH `own`, then every
/// [`agent_path`] directory it does not list, each directory once. A PATH a
/// preset saved (the Chief's built-in subagent preset takes the daemon's PATH
/// when it is installed, which can be before the login import, or a launchd
/// start's bare `/usr/bin:/bin:/usr/sbin:/sbin`) must not hide the login
/// PATH's tools: the harness is looked up on this PATH (`claude`), and so is
/// every tool it runs.
///
/// The app's bundled CLI directory stays first even over the profile's own
/// PATH: a preset or profile that saved a PATH listing `/usr/local/bin` or
/// `/opt/homebrew/bin` first (where cmux classic links its `cmux`) made
/// `cmux` in that chat classic's CLI, and its commands opened cmux classic
/// next to NEXT (ask-3b6366d31e: agents kept opening cmux classic).
pub fn with_agent_path(own: &str) -> String {
    with_bundled_first(own, agent_path(), bundled_bin_dir())
}

/// [`with_agent_path`] over explicit inputs.
pub(crate) fn with_bundled_first(
    own: &str,
    login: Option<OsString>,
    bundled: Option<String>,
) -> String {
    let login =
        login.iter().flat_map(std::env::split_paths).map(|p| p.to_string_lossy().into_owned());
    merge_paths(bundled.into_iter().chain(own.split(':').map(str::to_owned)).chain(login))
}
