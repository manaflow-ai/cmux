//! Git settings for an agent session whose folder is a projection (RFD 0007): the Mac's
//! `.git/index` holds the Mac's inode, owner and ctime for every file, and the mount serves its
//! own, so git's default stat check finds every entry changed and reads every tracked file to
//! hash it. Each read fetches the file from the Mac: on the start matrix's Big Mac folder
//! (microsoft/vscode, about 22,000 files) Claude Code's start-up `git status` held the first turn
//! past 419 s, three runs of three. `core.checkStat=minimal` compares size, mode and the
//! mtime's seconds (what the manifest carries from the Mac) and `core.trustctime=false` drops
//! ctime: the same `git status` reads no file. The same pair as `cmux_projection::GIT_STAT_CONFIG`,
//! which a swapped `.git` sets in its own config; this covers a `.git` that stays projected (a
//! shallow clone is never swapped) and the moments before a swap.
//!
//! Set through `GIT_CONFIG_COUNT`, after any entries the environment has, so every git the
//! session starts reads them and a person's own `-c` still wins.

use std::path::Path;

/// `cmux_projection::GIT_STAT_CONFIG` (acpmux does not depend on that crate).
pub const STAT_CONFIG: [(&str, &str); 2] =
    [("core.checkStat", "minimal"), ("core.trustctime", "false")];

/// The variables to add to a session in `cwd` whose environment is `env`: none when `cwd` is no
/// projection on this machine.
pub fn entries(env: &[(String, String)], cwd: &Path) -> Vec<(String, String)> {
    let mountinfo = std::fs::read_to_string("/proc/self/mountinfo").unwrap_or_default();
    let resolved = std::fs::canonicalize(cwd).unwrap_or_else(|_| cwd.to_path_buf());
    if !crate::cloud_folder::is_projection(&resolved, &mountinfo) {
        return Vec::new();
    }
    entries_with(env)
}

/// [`STAT_CONFIG`] as `GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n` after `env`'s own entries.
pub fn entries_with(env: &[(String, String)]) -> Vec<(String, String)> {
    let start: usize = env
        .iter()
        .find(|(key, _)| key == "GIT_CONFIG_COUNT")
        .and_then(|(_, n)| n.trim().parse().ok())
        .unwrap_or(0);
    let mut out = Vec::new();
    for (i, (key, value)) in STAT_CONFIG.iter().enumerate() {
        out.push((format!("GIT_CONFIG_KEY_{}", start + i), (*key).to_owned()));
        out.push((format!("GIT_CONFIG_VALUE_{}", start + i), (*value).to_owned()));
    }
    out.push(("GIT_CONFIG_COUNT".to_owned(), (start + STAT_CONFIG.len()).to_string()));
    out
}

#[cfg(test)]
#[path = "projected_git_env_tests.rs"]
mod tests;
