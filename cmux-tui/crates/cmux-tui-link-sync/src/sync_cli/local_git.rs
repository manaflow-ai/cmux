use super::*;

/// A relative path that stays below its folder: no root, no empty, `.` or
/// `..` part.
pub(crate) fn below(path: &str) -> bool {
    !path.starts_with('/') && path.split('/').all(|part| !matches!(part, "" | "." | ".."))
}

/// Most alternates levels git follows.
pub(crate) const ALTERNATES_DEPTH: usize = 5;

/// The object folders `objects` borrows from (`info/alternates`), and the
/// ones those borrow from in turn, each once, nearest first. A path in an
/// alternates file is absolute or relative to the object folder holding it.
pub(crate) fn borrowed_objects(objects: &Path) -> anyhow::Result<Vec<PathBuf>> {
    let mut seen: BTreeSet<PathBuf> =
        BTreeSet::from([std::fs::canonicalize(objects).unwrap_or_else(|_| objects.into())]);
    let mut found = Vec::new();
    let mut level = vec![objects.to_path_buf()];
    for _ in 0..ALTERNATES_DEPTH {
        let mut next = Vec::new();
        for dir in &level {
            let Ok(bytes) = std::fs::read(dir.join("info/alternates")) else { continue };
            for line in bytes.split(|byte| *byte == b'\n') {
                let line = line.strip_suffix(b"\r").unwrap_or(line);
                if line.is_empty() || line.starts_with(b"#") {
                    continue;
                }
                let named = unquote(line);
                let path = dir.join(std::ffi::OsStr::from_bytes(&named));
                let path = std::fs::canonicalize(&path).with_context(|| {
                    format!(
                        "{} borrows objects from {}, which cannot be read",
                        dir.display(),
                        path.display()
                    )
                })?;
                if seen.insert(path.clone()) {
                    found.push(path.clone());
                    next.push(path);
                }
            }
        }
        level = next;
    }
    Ok(found)
}

/// An alternates line as a path: one in double quotes is C-quoted the way
/// git writes it (`\\`, `\"`, `\t`, `\n`, octal `\NNN`).
pub(crate) fn unquote(line: &[u8]) -> Vec<u8> {
    let Some(inner) = line.strip_prefix(b"\"").and_then(|rest| rest.strip_suffix(b"\"")) else {
        return line.to_vec();
    };
    let mut out = Vec::with_capacity(inner.len());
    let mut bytes = inner.iter().copied().peekable();
    while let Some(byte) = bytes.next() {
        if byte != b'\\' {
            out.push(byte);
            continue;
        }
        match bytes.next() {
            Some(b'n') => out.push(b'\n'),
            Some(b't') => out.push(b'\t'),
            Some(digit @ b'0'..=b'7') => {
                let mut value = u32::from(digit - b'0');
                for _ in 0..2 {
                    match bytes.peek().copied() {
                        Some(next @ b'0'..=b'7') => {
                            value = value * 8 + u32::from(next - b'0');
                            bytes.next();
                        }
                        _ => break,
                    }
                }
                out.push(u8::try_from(value).unwrap_or(u8::MAX));
            }
            Some(other) => out.push(other),
            None => out.push(b'\\'),
        }
    }
    out
}

/// Whether a file of a borrowed object folder (by its path in the folder)
/// stays here: its own alternates and the indexes that describe only its
/// packs or commits (the repository's own describe the copy).
pub(crate) fn borrowed_skipped(relative: &str) -> bool {
    matches!(
        relative,
        "info/alternates"
            | "info/http-alternates"
            | "info/packs"
            | "info/commit-graph"
            | "info/commit-graphs/commit-graph-chain"
    ) || relative.starts_with("pack/multi-pack-index")
        || relative.ends_with(".lock")
        || relative.rsplit('/').next().is_some_and(|name| name.starts_with("tmp_"))
}

/// Whether a file of a borrowed object folder (by its path in the folder)
/// is one of git's object files: a loose object (`xx/` and 38 more hex
/// digits, 62 for SHA-256), a pack and its companions, or a commit graph.
/// Symlinks are never followed ([`walk`], [`add`]).
pub(crate) fn borrowed_object(relative: &str) -> bool {
    let hex = |text: &str| {
        !text.is_empty() && text.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    };
    let parts: Vec<&str> = relative.split('/').collect();
    match parts.as_slice() {
        [dir, file] if dir.len() == 2 && hex(dir) => matches!(file.len(), 38 | 62) && hex(file),
        ["pack", file] => file
            .strip_prefix("pack-")
            .and_then(|rest| rest.split_once('.'))
            .is_some_and(|(hash, extension)| {
                hex(hash)
                    && matches!(
                        extension,
                        "pack" | "idx" | "rev" | "promisor" | "bitmap" | "mtimes" | "keep"
                    )
            }),
        ["info", "commit-graph"] => true,
        ["info", "commit-graphs", "commit-graph-chain"] => true,
        ["info", "commit-graphs", file] => file
            .strip_prefix("graph-")
            .and_then(|rest| rest.strip_suffix(".graph"))
            .is_some_and(hex),
        _ => false,
    }
}

/// A working copy's own git folder and the common one (the same folder
/// except in a linked worktree).
pub(crate) struct GitDirs {
    pub own: PathBuf,
    pub common: PathBuf,
}

impl GitDirs {
    /// None outside git. A subfolder of a working copy is refused: its
    /// repository is above it, so pushing it alone would lose the git state.
    pub(crate) fn of(folder: &Path) -> anyhow::Result<Option<Self>> {
        let Some(top) = work_tree_top(folder)? else { return Ok(None) };
        if top != folder {
            bail!(
                "{} is inside the git working copy {}; push its top folder",
                folder.display(),
                top.display()
            );
        }
        let output =
            git(folder, &["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"])?;
        let mut lines = output.lines();
        match (lines.next(), lines.next()) {
            (Some(own), Some(common)) => Ok(Some(Self { own: own.into(), common: common.into() })),
            _ => bail!("git rev-parse gave no git folder for {}", folder.display()),
        }
    }
}

/// Calls `each(path, untracked)` for every tracked and untracked-not-ignored
/// path, once, as `git ls-files` prints it: the listing streams, so an error
/// from `each` (a copy's [`super::super::size_cap::FileLimit`] at the first file past
/// its limit) stops git there instead of after millions of names. A path that
/// is not UTF-8 is skipped and counted.
pub(crate) fn working_files(
    folder: &Path,
    skipped: &mut u64,
    each: &mut dyn FnMut(String, bool) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    working_files_at(folder, &[], skipped, each)
}

pub(crate) fn working_files_at(
    folder: &Path,
    pathspec: &[&str],
    skipped: &mut u64,
    each: &mut dyn FnMut(String, bool) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    let listing = |options: &[&str], emit: &mut dyn FnMut(Vec<u8>) -> anyhow::Result<()>| {
        let mut args = vec!["--literal-pathspecs", "ls-files", "-z"];
        args.extend_from_slice(options);
        args.push("--");
        args.extend_from_slice(pathspec);
        git_listing(folder, &args, emit)
    };
    // A conflicted path is listed once a stage; it goes once.
    let mut tracked: HashSet<String> = HashSet::new();
    let submodules = checked_out_submodules(folder);
    let mut inside: Vec<String> = Vec::new();
    listing(&["--cached"], &mut |path| {
        let Ok(path) = String::from_utf8(path) else {
            *skipped += 1;
            return Ok(());
        };
        if !tracked.insert(path.clone()) {
            return Ok(());
        }
        // A checked-out submodule's gitlink is a folder: its own files go instead, below.
        if submodules.contains(&path) {
            inside.push(path);
            return Ok(());
        }
        each(path, false)
    })?;
    // A submodule's files are its own repository's listing, under its path, and its `.git`
    // file, which names its repository in the outer one's `.git/modules` (that goes with
    // the outer repository's git state).
    for submodule in inside {
        let prefix = format!("{submodule}/");
        working_files(&folder.join(&submodule), skipped, &mut |path, untracked| {
            each(format!("{prefix}{path}"), untracked)
        })?;
        each(format!("{prefix}.git"), false)?;
    }
    listing(&["--others", "--exclude-standard"], &mut |path| {
        let Ok(path) = String::from_utf8(path) else {
            *skipped += 1;
            return Ok(());
        };
        if tracked.contains(&path) {
            return Ok(());
        }
        each(path, true)
    })
}

/// The submodules of the repository at `folder` that are checked out with a `.git` file (as
/// `git submodule add` and `clone --recurse-submodules` leave them), by path. Read from
/// `.gitmodules`, so a repository without one costs one stat. A submodule not checked out, or
/// with its own `.git` folder, is left as its gitlink.
pub(crate) fn checked_out_submodules(folder: &Path) -> HashSet<String> {
    if !folder.join(".gitmodules").is_file() {
        return HashSet::new();
    }
    let Ok(listed) = git(
        folder,
        &["config", "--file", ".gitmodules", "-z", "--get-regexp", r"^submodule\..*\.path$"],
    ) else {
        return HashSet::new();
    };
    listed
        .split('\0')
        .filter_map(|entry| entry.split_once('\n').map(|(_, path)| path))
        .filter(|path| below(path))
        .filter(|path| {
            std::fs::symlink_metadata(folder.join(path).join(".git"))
                .is_ok_and(|meta| meta.is_file())
        })
        .map(str::to_owned)
        .collect()
}
