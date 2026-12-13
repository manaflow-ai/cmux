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

use std::path::{Path, PathBuf};

const PROJECTION_FSNAME: &str = "cmux-projection";

/// `cmux_projection::GIT_STAT_CONFIG` (acpmux does not depend on that crate).
pub const STAT_CONFIG: [(&str, &str); 2] =
    [("core.checkStat", "minimal"), ("core.trustctime", "false")];

/// The variables to add to a session in `cwd` whose environment is `env`: none when `cwd` is no
/// projection on this machine.
pub fn entries(env: &[(String, String)], cwd: &Path) -> Vec<(String, String)> {
    let mountinfo = std::fs::read_to_string("/proc/self/mountinfo").unwrap_or_default();
    let resolved = std::fs::canonicalize(cwd).unwrap_or_else(|_| cwd.to_path_buf());
    if !is_projection(&resolved, &mountinfo) {
        return Vec::new();
    }
    entries_with(env)
}

fn is_projection(path: &Path, mountinfo: &str) -> bool {
    let mut deepest: Option<(PathBuf, String, String)> = None;
    for line in mountinfo.lines() {
        let Some((before, after)) = line.split_once(" - ") else { continue };
        let Some(mount) = before.split(' ').nth(4).map(unescape) else { continue };
        let mut fields = after.split(' ');
        let (Some(kind), Some(source)) = (fields.next(), fields.next()) else { continue };
        let mount = PathBuf::from(mount);
        if path.starts_with(&mount)
            && deepest.as_ref().is_none_or(|(current, ..)| {
                mount.components().count() >= current.components().count()
            })
        {
            deepest = Some((mount, kind.to_owned(), unescape(source)));
        }
    }
    let Some((_, kind, source)) = deepest else { return false };
    if !kind.starts_with("fuse") {
        return false;
    }
    let Some(mac) = source.strip_prefix(PROJECTION_FSNAME) else { return false };
    mac.is_empty() || mac.strip_prefix(':').and_then(percent_decode).is_some()
}

fn unescape(field: &str) -> String {
    let bytes = field.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        let octal = bytes.get(index + 1..index + 4).filter(|digits| {
            bytes[index] == b'\\' && digits.iter().all(|b| (b'0'..=b'7').contains(b))
        });
        if let Some(digits) = octal {
            out.push(
                digits
                    .iter()
                    .fold(0u8, |value, digit| value.wrapping_mul(8).wrapping_add(digit - b'0')),
            );
            index += 4;
        } else {
            out.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn percent_decode(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' {
            let hex = std::str::from_utf8(bytes.get(index + 1..index + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            index += 3;
        } else {
            out.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8(out).ok()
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

#[cfg(all(test, acpmux_tests_rest))]
#[path = "projected_git_env_tests.rs"]
mod tests;
