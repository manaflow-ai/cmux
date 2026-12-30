//! Sparse-checkout pattern, fill-marker, and folder-check helpers for [`super::Seed`].

use std::path::Path;

use super::super::SeedRefusal;
use super::super::git::{Credential, Git};
use super::super::params::HeadFirst;
use super::FILLING;

/// Whether `folder`'s last head-first seed never finished its fill.
pub(in crate::git_seed) fn fill_unfinished(folder: &Path) -> bool {
    std::fs::symlink_metadata(folder.join(".git").join(FILLING)).is_ok()
}

/// Writes how full the checkout is, 0..=100, into the [`FILLING`] marker as `{"fill":N}`
/// (RFD 0139 readiness: acpmux reads it and tells a client that asked, `_acpmux/fill`). Only
/// the marker's presence means "not whole"; its text is a hint, written whole by a rename, and
/// nothing fails on it. Never writes once the marker is gone (the fill ended).
pub(in crate::git_seed) fn write_fill(folder: &Path, fill: u8) {
    let git_dir = folder.join(".git");
    let marker = git_dir.join(FILLING);
    if std::fs::symlink_metadata(&marker).is_err() {
        return;
    }
    let staged = git_dir.join(format!("{FILLING}.next"));
    let text = format!("{{\"fill\":{}}}\n", fill.min(100));
    if std::fs::write(&staged, text).is_ok() && std::fs::rename(&staged, &marker).is_err() {
        let _ = std::fs::remove_file(&staged);
    }
}

/// The fill after `done` of `total` download chunks: the head and hot files are in place
/// before the first chunk, so the figure starts at 10 and reaches 99 with the last chunk; 100
/// is the marker's removal, once the whole tree is checked out.
pub(in crate::git_seed) fn fill_after(done: usize, total: usize) -> u8 {
    if total == 0 {
        return 99;
    }
    let share = done.min(total).saturating_mul(89).checked_div(total).unwrap_or(89);
    10_u8.saturating_add(u8::try_from(share).unwrap_or(89))
}

/// The head's non-cone patterns: the root's files, then each subpath folder's own files
/// (each re-includes what its parent's `!.../*/` left out), then every head folder's harness
/// folders whole. A folder is judged by the last pattern that matches the folder itself, and
/// `/.claude/` matches only `.claude`: with a subpath inside it (`.claude/skills/task`),
/// `!/.claude/*/` would leave `.claude/rules/` out. So each harness folder also gets
/// `/.claude/**`, which matches every folder below it, after every exclusion.
pub(in crate::git_seed) fn head_patterns(head: &HeadFirst) -> String {
    let mut patterns = String::from("/*\n!/*/\n");
    let mut folders = vec![String::new()];
    let mut at = String::new();
    for part in &head.subpath {
        at.push('/');
        at.push_str(part);
        patterns.push_str(&format!("{at}/\n!{at}/*/\n"));
        folders.push(at.clone());
    }
    for folder in &folders {
        for dir in cmux_git::harness_head::HEAD_DIRS {
            patterns.push_str(&format!("{folder}/{dir}/\n{folder}/{dir}/**\n"));
        }
    }
    patterns
}

/// How many of HEAD's last commits name the hot files ([`Seed::hot_files`]).
pub(super) const HOT_COMMITS: usize = 50;
/// Most hot files a seed checks out before the rest downloads.
pub(super) const HOT_MAX: usize = 4000;

/// The ledger lines of a marked head ([`head_patterns`]): the root's own files, each
/// subpath folder's own files, and every head folder's harness folders whole.
pub(in crate::git_seed) fn head_ledger(head: &HeadFirst) -> Vec<String> {
    let mut lines = vec![String::from("/")];
    let mut folders = vec![String::new()];
    let mut at = String::new();
    for part in &head.subpath {
        at.push_str(part);
        at.push('/');
        lines.push(at.clone());
        folders.push(at.clone());
    }
    for folder in &folders {
        for dir in cmux_git::harness_head::HEAD_DIRS {
            lines.push(format!("{folder}{dir}/**"));
        }
    }
    lines
}

/// What a filling checkout holds past its head, as ledger lines: a file (`a/b.rs`), a
/// folder's own files (`a/`) or a folder whole (`a/**`).
#[derive(Default)]
pub(in crate::git_seed) struct Widened {
    pub(in crate::git_seed) lines: std::collections::BTreeSet<String>,
}

impl Widened {
    /// The sparse patterns of the head and every line. A folder's own files take an
    /// exclusion of its subfolders (`!/a/*/`), which would take out a file or folder below
    /// it that an earlier line brought in, and a later pattern wins: so every such pair
    /// comes first, parents before children (the set's order), and the lines that only
    /// include (files, whole folders) come last, where nothing excludes them again.
    pub(in crate::git_seed) fn patterns(&self, head: &HeadFirst) -> String {
        let mut patterns = head_patterns(head);
        for line in &self.lines {
            if line != "/" && line.ends_with('/') {
                patterns.push_str(&format!("/{line}\n!/{line}*/\n"));
            }
        }
        for line in &self.lines {
            match line.strip_suffix("/**") {
                Some(folder) => patterns.push_str(&format!("/{folder}/\n/{folder}/**\n")),
                None if !line.ends_with('/') => patterns.push_str(&format!("/{line}\n")),
                None => {}
            }
        }
        patterns
    }
}

/// Whether a non-cone sparse pattern names `path` as it is: no glob, escape or comment
/// character, no leading `!` and no surrounding space.
pub(in crate::git_seed) fn literal_path(path: &str) -> bool {
    !path.is_empty()
        && path.trim() == path
        && !path.starts_with('!')
        && !path.starts_with('#')
        && !path.contains(['*', '?', '[', ']', '\\', '\n', '\r'])
        && !path.split('/').any(|part| part.is_empty() || part == "." || part == "..")
}

/// How many blobs one background fetch asks for: each is its own pack, so a kill loses
/// one chunk's download at most.
const DOWNLOAD_CHUNK: usize = 1000;

/// Downloads every blob of `work`'s tree the clone does not have yet, in chunks of
/// [`DOWNLOAD_CHUNK`], into the object store only (no checkout, no index lock), so a
/// chat's tools and the wants' checkouts run beside it. Which blobs are missing comes from
/// one tree walk with no fetch (`rev-list --missing=print`, about 0.5 s on cmux's 60k
/// files), so a seed started again after a kill downloads only what the last one did
/// not. `git backfill` would do it too, but it walks the whole history's trees first:
/// minutes of CPU on cmux before its first blob. False when a fetch failed.
#[cfg(test)]
pub(in crate::git_seed) fn download_missing(
    git: &Git,
    credential: &Credential,
    folder: &Path,
    work: &str,
) -> bool {
    download_missing_counted(git, credential, folder, work, &mut |_, _| {})
}

/// [`download_missing`], calling `chunk_done(done, total)` after each chunk lands (and once
/// with `(0, total)` before the first).
pub(in crate::git_seed) fn download_missing_counted(
    git: &Git,
    credential: &Credential,
    folder: &Path,
    work: &str,
    chunk_done: &mut dyn FnMut(usize, usize),
) -> bool {
    let tree = format!("{work}^{{tree}}");
    let Ok(listing) =
        git.quiet(Some(folder), credential, &["rev-list", "--objects", "--missing=print", &tree])
    else {
        return false;
    };
    let missing: Vec<String> = String::from_utf8_lossy(&listing)
        .lines()
        .filter_map(|line| line.strip_prefix('?'))
        .filter(|oid| oid.len() >= 40 && oid.bytes().all(|byte| byte.is_ascii_hexdigit()))
        .map(str::to_owned)
        .collect();
    let base = [
        "-c",
        "fetch.negotiationAlgorithm=noop",
        "fetch",
        "-q",
        "origin",
        "--no-tags",
        "--no-write-fetch-head",
        "--recurse-submodules=no",
        "--filter=blob:none",
    ];
    let total = missing.len().div_ceil(DOWNLOAD_CHUNK);
    chunk_done(0, total);
    missing.chunks(DOWNLOAD_CHUNK).enumerate().all(|(at, chunk)| {
        let args: Vec<&str> =
            base.iter().copied().chain(chunk.iter().map(String::as_str)).collect();
        let landed = git.quiet(Some(folder), credential, &args).is_ok();
        if landed {
            chunk_done(at.saturating_add(1), total);
        }
        landed
    })
}

/// Refuses a folder that holds something other than this repository: a
/// non-empty folder without `.git`, or a clone of another remote.
/// The checkout's github.com helper (`cmux github setup`'s key, local).
pub(super) const HELPER_KEY: &str = "credential.https://github.com.helper";
pub(super) const USE_HTTP_PATH_KEY: &str = "credential.https://github.com.useHttpPath";

pub fn check_folder(git: &Git, folder: &Path, url: &str) -> Result<(), SeedRefusal> {
    let not_empty =
        |message: &str| SeedRefusal { code: "seed.folder_not_empty", message: message.into() };
    if std::fs::symlink_metadata(folder.join(".git")).is_ok_and(|meta| meta.is_dir()) {
        return if origin_url(git, folder).as_deref() == Some(url) {
            Ok(())
        } else {
            Err(not_empty("the folder holds another repository"))
        };
    }
    match std::fs::read_dir(folder) {
        Ok(entries) => {
            let mut entries = entries;
            if entries.next().is_some() {
                Err(not_empty("the folder exists and is not empty"))
            } else {
                Ok(())
            }
        }
        Err(_) => Ok(()),
    }
}

/// `remote.origin.url` as configured (never rewritten by `insteadOf`).
pub(super) fn origin_url(git: &Git, folder: &Path) -> Option<String> {
    let out = git
        .quiet(
            Some(folder),
            &Credential::Anonymous,
            &["config", "--local", "--get", "remote.origin.url"],
        )
        .ok()?;
    Some(String::from_utf8_lossy(&out).trim().to_owned())
}

/// Whether two remote URLs name one GitHub repository: `https://github.com/O/N(.git)`,
/// `git@github.com:O/N(.git)` and `ssh://git@github.com/O/N(.git)` alike, owner and name
/// compared as GitHub does (case aside). Any other URL must be the same string.
pub(in crate::git_seed) fn same_github_repo(a: &str, b: &str) -> bool {
    fn repo(url: &str) -> Option<String> {
        let url = url.trim();
        let rest = ["https://github.com/", "ssh://git@github.com/", "git@github.com:"]
            .into_iter()
            .find_map(|prefix| url.strip_prefix(prefix))?;
        let rest = rest.trim_end_matches('/');
        let rest = rest.strip_suffix(".git").unwrap_or(rest);
        let (owner, name) = rest.split_once('/')?;
        let fine = |part: &str| {
            !part.is_empty()
                && part.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        };
        (fine(owner) && fine(name)).then(|| format!("{owner}/{name}").to_ascii_lowercase())
    }
    a == b || matches!((repo(a), repo(b)), (Some(x), Some(y)) if x == y)
}
