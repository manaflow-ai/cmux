//! Which names and paths a machine may hand `cmux link sync pull`. The
//! machine is not trusted: a name it lists is one plain component, and no
//! path that comes back may reach a repository folder under any spelling a
//! Mac or Windows file system resolves to `.git`.

/// One plain name of a listing: not empty, not `.` or `..`, no `/` or NUL.
pub(super) fn plain_name(name: &str) -> bool {
    !matches!(name, "" | "." | "..") && !name.contains(['/', '\0'])
}

/// A relative path that may come back: plain names, none of them a
/// repository folder ([`is_dotgit`]).
pub(super) fn safe_relative(relative: &str) -> bool {
    super::plain_relative(relative)
        && relative.split('/').all(|name| plain_name(name) && !is_dotgit(name))
}

/// Whether a file system could resolve `name` to `.git`: git's own rules
/// (`is_hfs_dotgit`, `is_ntfs_dotgit` in git's path.c and utf8.c), case
/// ignored. HFS+ drops the code points git calls ignorable; NTFS drops
/// trailing dots and spaces, an alternate stream (`:...`) and knows the
/// 8.3 short name `git~1`. A backslash counts as a separator there.
pub(super) fn is_dotgit(name: &str) -> bool {
    if !name.as_bytes().contains(&b'\\') {
        return is_hfs_dotgit(name) || is_ntfs_dotgit(name);
    }
    name.split('\\').any(|part| is_hfs_dotgit(part) || is_ntfs_dotgit(part))
}

#[inline]
fn hfs_eq_ascii_lower(name: &str, target_lower: &str) -> bool {
    if name.is_ascii() {
        return name.eq_ignore_ascii_case(target_lower);
    }
    let mut chars = name.chars().filter(|&c| !is_hfs_ignorable(c));
    for tb in target_lower.bytes() {
        let Some(c) = chars.next() else {
            return false;
        };
        if !c.is_ascii() || (c as u8).to_ascii_lowercase() != tb {
            return false;
        }
    }
    chars.next().is_none()
}

#[inline]
fn hfs_eq(a: &str, b: &str) -> bool {
    if a.is_ascii() && b.is_ascii() {
        return a.eq_ignore_ascii_case(b);
    }
    let mut ca = a.chars().filter(|&c| !is_hfs_ignorable(c)).map(|c| c.to_ascii_lowercase());
    let mut cb = b.chars().filter(|&c| !is_hfs_ignorable(c)).map(|c| c.to_ascii_lowercase());
    loop {
        match (ca.next(), cb.next()) {
            (Some(x), Some(y)) if x == y => {}
            (None, None) => return true,
            _ => return false,
        }
    }
}

#[inline]
fn is_hfs_dotgit(name: &str) -> bool {
    hfs_eq_ascii_lower(name, ".git")
}

/// Whether `name` makes the folder holding it a repository to git's
/// discovery (`is_git_directory`: a `HEAD`, or a linked worktree's
/// `commondir`), under any spelling a Mac's disk resolves to one.
pub(super) fn is_repository_marker(name: &str) -> bool {
    hfs_eq_ascii_lower(name, "head") || hfs_eq_ascii_lower(name, "commondir")
}

/// `relative` as a Mac's disk compares names (normalization, case and
/// HFS-ignorable code points ignored, past ASCII too), for looking one path
/// up under any spelling.
pub(super) fn folded_path(relative: &str) -> String {
    if relative.is_ascii() {
        return relative.to_ascii_lowercase();
    }
    use unicode_normalization::UnicodeNormalization as _;
    let mut out = String::with_capacity(relative.len());
    let mut scratch = String::new();
    for (idx, name) in relative.split('/').enumerate() {
        if idx > 0 {
            out.push('/');
        }
        if name.is_ascii() {
            for b in name.bytes() {
                out.push(b.to_ascii_lowercase() as char);
            }
        } else {
            scratch.clear();
            scratch.extend(name.nfd().filter(|&c| !is_hfs_ignorable(c)));
            // Use whole-component `str::to_lowercase()` to preserve context-sensitive mappings
            // such as Greek final sigma (`ΟΣ` -> `ος`) and canonical NFD reordering.
            out.extend(scratch.to_lowercase().nfd());
        }
    }
    out
}

/// Whether `relative` is `folder` or below it, as a Mac's disk compares
/// names (case and HFS-ignorable code points ignored).
pub(super) fn folded_within(relative: &str, folder: &str) -> bool {
    let mut parts = relative.split('/');
    folder.split('/').all(|name| parts.next().is_some_and(|part| hfs_eq(part, name)))
}

/// Whether a path of a tree the machine sends (a commit, staged entries)
/// carries a repository or a hook here: a `.git` under any spelling, a
/// repository marker in a subfolder, or anything in `hooks`.
pub(super) fn carries_repository_or_hook(relative: &str, hooks: &[String]) -> bool {
    let mut count = 0usize;
    let mut last = "";
    for name in relative.split('/') {
        if is_dotgit(name) {
            return true;
        }
        count = count.saturating_add(1);
        last = name;
    }
    (count > 1 && is_repository_marker(last))
        || hooks.iter().any(|folder| folded_within(relative, folder))
}

/// The names of a repository's own files and folders: what stays out of a
/// top folder that has a [`is_repository_marker`] name.
pub(super) fn is_repository_part(name: &str) -> bool {
    const PARTS: [&str; 14] = [
        "head",
        "commondir",
        "gitdir",
        "config",
        "config.worktree",
        "objects",
        "refs",
        "packed-refs",
        "hooks",
        "info",
        "logs",
        "index",
        "worktrees",
        "modules",
    ];
    PARTS.iter().any(|&part| hfs_eq_ascii_lower(name, part))
}

/// The code points HFS+ ignores in names (git's `next_hfs_char`).
#[inline]
fn is_hfs_ignorable(c: char) -> bool {
    matches!(c as u32, 0x200c..=0x200f | 0x202a..=0x202e | 0x206a..=0x206f | 0xfeff)
}

#[inline]
fn is_ntfs_dotgit(name: &str) -> bool {
    let stem = name.split(':').next().unwrap_or_default();
    let stem = stem.trim_end_matches(['.', ' ']);
    stem.eq_ignore_ascii_case(".git") || stem.eq_ignore_ascii_case("git~1")
}

/// A path at the top of a folder that stays on the side it is on: no push sends it and no pull
/// lists it. `.DS_Store` (Finder's), and [`PARTIAL_FILE`](cmux_cloud_start_core::moves::promote::PARTIAL_FILE),
/// the note a folder brought back from a partial Cloud copy carries (RFD 0206, option 3), so it
/// never reaches the machine and a later push never reads it as the person's file.
pub(super) fn local_only(relative: &str) -> bool {
    relative == ".DS_Store" || relative == cmux_cloud_start_core::moves::promote::PARTIAL_FILE
}

#[cfg(test)]
#[path = "names_tests.rs"]
mod tests;
