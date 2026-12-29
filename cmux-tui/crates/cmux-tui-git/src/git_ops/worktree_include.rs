//! `.worktreeinclude`: the files a new worktree needs that git does not
//! give it (`.env`, a local settings file, an installed dependency folder).
//! `git.worktree.create` copies them from the main checkout.
//!
//! The syntax is close to `.gitignore`, with the rules of the earlier
//! worktree-seed reader:
//!
//! - Every pattern is a path from the repository root: `.env` is the root's
//!   `.env` and nothing else, so no pattern walks the whole tree unless it
//!   writes `**`. A leading `/`, a `~` or a `..` segment is a problem, not a
//!   pattern: copying never reaches outside the repository.
//! - `*` and `?` match within one name, `**` any number of folders; a
//!   trailing `/` matches folders only; `!` takes back what an earlier
//!   pattern selected (the last match wins); `#` starts a comment and `\`
//!   escapes a leading `!` or `#`.
//! - A matched folder is copied whole, less what a later `!` takes back.
//! - A symlink is a leaf, as git reads one: the walk never goes through
//!   one, and one is copied (as a link) only when what it points at
//!   resolves inside the repository.
//! - Nothing in the new worktree is overwritten, so a tracked file stays as
//!   the branch has it, and nothing is written through a symlink out of it.

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// The file at the repository root that lists what to copy.
pub const FILE_NAME: &str = ".worktreeinclude";
/// The folders the walk may visit, for every pattern together.
const MAX_VISITED_DIRECTORIES: usize = 20_000;
/// The names a pattern may have, and the `**` among them: both bound the
/// walk's and the match's recursion.
const MAX_SEGMENTS: usize = 64;
const MAX_ANY_DEPTH: usize = 8;
/// The paths a report lists in each of its lists.
const MAX_LISTED: usize = 20;

#[derive(Clone, Debug, PartialEq, Eq)]
enum Segment {
    AnyDepth,
    Literal(String),
    Glob(String),
}

impl PartialEq<&str> for Segment {
    fn eq(&self, other: &&str) -> bool {
        match self {
            Self::AnyDepth => *other == "**",
            Self::Literal(s) | Self::Glob(s) => s == other,
        }
    }
}

impl Segment {
    fn from_str(s: &str) -> Self {
        if s == "**" {
            Self::AnyDepth
        } else if is_glob(s) {
            Self::Glob(s.to_owned())
        } else {
            Self::Literal(s.to_owned())
        }
    }

    #[inline]
    fn matches_name(&self, name: &str) -> bool {
        match self {
            Self::Literal(lit) => lit == name,
            Self::Glob(pat) => glob(pat.as_bytes(), name.as_bytes()),
            Self::AnyDepth => true,
        }
    }
}

/// One pattern line.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pattern {
    segments: Vec<Segment>,
    has_any_depth: bool,
    negated: bool,
    directory_only: bool,
}

/// The patterns of some lines, and the lines that are not patterns.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Patterns {
    pub patterns: Vec<Pattern>,
    pub problems: Vec<String>,
}

/// Reads pattern lines (the file's, or a saved list's).
pub fn parse<'a>(lines: impl IntoIterator<Item = &'a str>) -> Patterns {
    let mut parsed = Patterns::default();
    for (index, line) in lines.into_iter().enumerate() {
        match pattern(line) {
            Ok(Some(pattern)) => parsed.patterns.push(pattern),
            Ok(None) => {}
            Err(reason) => {
                parsed.problems.push(format!(
                    "line {}: {}: {reason}",
                    index.saturating_add(1),
                    line.trim()
                ));
            }
        }
    }
    parsed
}

fn pattern(line: &str) -> Result<Option<Pattern>, &'static str> {
    let text = trim_line(line);
    if text.is_empty() || text.starts_with('#') {
        return Ok(None);
    }
    let (negated, rest) = match text.strip_prefix('!') {
        Some(rest) => (true, rest.trim_start()),
        None => (false, text.as_ref()),
    };
    let rest = match rest.strip_prefix('\\') {
        Some(escaped) if escaped.starts_with(['!', '#']) => escaped,
        _ => rest,
    };
    if rest.starts_with('/') {
        return Err("patterns start at the repository root already; drop the leading /");
    }
    if rest.starts_with('~') {
        return Err("a pattern cannot start at the home folder");
    }
    let directory_only = rest.ends_with('/');
    let mut raw_segments: Vec<&str> =
        rest.split('/').filter(|segment| !segment.is_empty()).collect();
    // `**/**` is `**`.
    raw_segments.dedup_by(|next, last| *next == "**" && *last == "**");
    let any_depth_count = raw_segments.iter().filter(|segment| **segment == "**").count();
    if raw_segments.len() > MAX_SEGMENTS || any_depth_count > MAX_ANY_DEPTH {
        return Err("this pattern has too many names or ** to follow");
    }
    if raw_segments.is_empty() {
        return Err("nothing is left of this line to match");
    }
    if raw_segments.iter().any(|segment| *segment == ".." || *segment == ".") {
        return Err("a pattern cannot contain . or ..; copying stays inside the repository");
    }
    let segments: Vec<Segment> = raw_segments.into_iter().map(Segment::from_str).collect();
    Ok(Some(Pattern { segments, has_any_depth: any_depth_count > 0, negated, directory_only }))
}

/// Leading whitespace goes; trailing whitespace too, except one a `\`
/// escaped (a name can end in a space).
fn trim_line(line: &str) -> std::borrow::Cow<'_, str> {
    let trimmed = line.trim_start();
    let bytes = trimmed.as_bytes();
    if !matches!(bytes.last(), Some(b' ' | b'\t' | b'\r')) {
        return std::borrow::Cow::Borrowed(trimmed);
    }
    let mut end = bytes.len();
    while end > 0 && matches!(bytes.get(end.saturating_sub(1)), Some(b' ' | b'\t' | b'\r')) {
        let before = bytes.get(..end.saturating_sub(1)).unwrap_or_default();
        let escapes = before.iter().rev().take_while(|&&b| b == b'\\').count();
        if escapes % 2 == 1 {
            // Drop the escaping backslash right before the preserved whitespace byte.
            let mut owned = String::with_capacity(end.saturating_sub(1));
            if let Some(prefix) = trimmed.get(..end.saturating_sub(2)) {
                owned.push_str(prefix);
            }
            if let Some(ws) = trimmed.get(end.saturating_sub(1)..end) {
                owned.push_str(ws);
            }
            return std::borrow::Cow::Owned(owned);
        }
        end = end.saturating_sub(1);
    }
    std::borrow::Cow::Borrowed(trimmed.get(..end).unwrap_or_default())
}

/// What a copy did, for the setup output and the status.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Report {
    /// Files and links made in the new worktree.
    pub copied: u64,
    /// Paths left alone because the worktree already has them.
    pub kept: u64,
    /// Links left out because they point outside the repository.
    pub outside: Vec<String>,
    /// Lines that are not patterns, and paths that could not be copied.
    pub problems: Vec<String>,
}

impl Report {
    fn note(list: &mut Vec<String>, entry: String) {
        if list.len() < MAX_LISTED {
            list.push(entry);
        }
    }
}

/// Copies what `patterns` select from `source` (the main checkout) into
/// `destination` (the new worktree), until `cancelled` says to stop. Both
/// trees are opened once and then only gone through by folder handle,
/// never through a link, so neither can be swapped for one mid-copy.
pub fn copy(
    source: &Path,
    destination: &Path,
    patterns: &Patterns,
    cancelled: &dyn Fn() -> bool,
) -> Report {
    let mut report = Report::default();
    for problem in &patterns.problems {
        Report::note(&mut report.problems, problem.clone());
    }
    let roots = fs::canonicalize(source).and_then(|source_root| {
        let destination_root = fs::canonicalize(destination)?;
        Ok((at::root(&source_root)?, at::root(&destination_root)?, source_root))
    });
    let (source, destination, source_root) = match roots {
        Ok(roots) => roots,
        Err(error) if error.kind() == std::io::ErrorKind::Unsupported => {
            Report::note(&mut report.problems, error.to_string());
            return report;
        }
        Err(_) => {
            Report::note(&mut report.problems, "the checkout or the worktree is gone".into());
            return report;
        }
    };
    let (paths, ran_out) = select(&source_root, &patterns.patterns);
    if !paths.is_empty()
        && let Err(error) = destination.make_private()
    {
        let problem =
            format!("nothing is copied: the worktree could not be made private ({error})");
        Report::note(&mut report.problems, problem);
        return report;
    }
    if ran_out {
        Report::note(
            &mut report.problems,
            format!(
                "stopped looking after {MAX_VISITED_DIRECTORIES} folders: some matches are not copied"
            ),
        );
    }
    let has_negations = patterns.patterns.iter().any(|p| p.negated);
    let mut copier = Copier {
        source,
        destination,
        source_root,
        report,
        patterns: &patterns.patterns,
        has_negations,
        cancelled,
        folders_left: MAX_VISITED_DIRECTORIES,
        copy_buf: Vec::new(),
        cached_parent: None,
    };
    for path in paths {
        copier.entry(&path);
    }
    copier.report
}

/// The paths (relative to `root`) the patterns select: each positive
/// pattern's matches that [`deciding`] keeps, and whether
/// the walk stopped at its folder budget before it was done.
pub fn select(root: &Path, patterns: &[Pattern]) -> (Vec<PathBuf>, bool) {
    let mut budget = Budget { left: MAX_VISITED_DIRECTORIES, ran_out: false };
    let mut found = BTreeSet::new();
    for pattern in patterns.iter().filter(|pattern| !pattern.negated) {
        expand(
            root,
            Path::new(""),
            &pattern.segments,
            pattern.directory_only,
            &mut budget,
            &mut found,
        );
    }
    let selected = found
        .into_iter()
        .filter(|(path, is_directory)| {
            deciding(patterns, path, *is_directory).is_some_and(|pattern| !pattern.negated)
        })
        .map(|(path, _)| path)
        .collect();
    (selected, budget.ran_out)
}

/// The pattern that decides `path`: the last one in the list that matches
/// it or one of its folders, so `!private/` after `**/*.env` keeps
/// `private/token.env` out, and `private/*.env` after `!private/` takes it
/// back.
fn deciding<'a>(patterns: &'a [Pattern], path: &Path, is_directory: bool) -> Option<&'a Pattern> {
    let names: Vec<std::borrow::Cow<'_, str>> =
        path.iter().map(|name| name.to_string_lossy()).collect();
    let total = names.len();
    patterns.iter().rev().find(|pattern| {
        if !pattern.has_any_depth {
            let depth = pattern.segments.len();
            if depth == 0 || depth > total {
                return false;
            }
            let folder = depth < total || is_directory;
            if pattern.directory_only && !folder {
                return false;
            }
            return names.get(..depth).is_some_and(|prefix| {
                pattern
                    .segments
                    .iter()
                    .zip(prefix.iter())
                    .all(|(seg, name)| seg.matches_name(name.as_ref()))
            });
        }
        (1..=total).any(|depth| {
            let folder = depth < total || is_directory;
            (!pattern.directory_only || folder)
                && names
                    .get(..depth)
                    .is_some_and(|prefix| matches_compiled(&pattern.segments, prefix))
        })
    })
}

/// Adds to `found` the paths under `relative` that `segments` reach, with
/// whether each is a folder. Never goes through a symlink or into `.git`.
fn expand(
    root: &Path,
    relative: &Path,
    segments: &[Segment],
    directory_only: bool,
    budget: &mut Budget,
    found: &mut BTreeSet<(PathBuf, bool)>,
) {
    let Some((segment, rest)) = segments.split_first() else { return };
    match segment {
        Segment::AnyDepth => {
            // A trailing `**` is everything under the folder: each entry, a
            // folder copied whole.
            if rest.is_empty() {
                for (name, is_directory) in children(root, relative, budget) {
                    if !directory_only || is_directory {
                        found.insert((relative.join(name), is_directory));
                    }
                }
                return;
            }
            expand(root, relative, rest, directory_only, budget, found);
            for (name, is_directory) in children(root, relative, budget) {
                if is_directory {
                    expand(root, &relative.join(name), segments, directory_only, budget, found);
                }
            }
        }
        Segment::Glob(pat) => {
            let candidates: Vec<(String, bool)> = children(root, relative, budget)
                .into_iter()
                .filter(|(name, _)| glob(pat.as_bytes(), name.as_bytes()))
                .collect();
            for (name, is_directory) in candidates {
                if skipped(relative, &name) {
                    continue;
                }
                let path = relative.join(&name);
                if rest.is_empty() {
                    if !directory_only || is_directory {
                        found.insert((path, is_directory));
                    }
                } else if is_directory {
                    expand(root, &path, rest, directory_only, budget, found);
                }
            }
        }
        Segment::Literal(lit) => {
            if skipped(relative, lit) {
                return;
            }
            let Ok(metadata) = fs::symlink_metadata(root.join(relative).join(lit)) else {
                return;
            };
            let is_directory = metadata.is_dir();
            let path = relative.join(lit);
            if rest.is_empty() {
                if !directory_only || is_directory {
                    found.insert((path, is_directory));
                }
            } else if is_directory {
                expand(root, &path, rest, directory_only, budget, found);
            }
        }
    }
}

/// `.git`, and the project's worktree folder (`.claude/worktrees`,
/// `agentPane.sessionWorktrees` Project): a new worktree never gets a copy
/// of the others.
fn skipped(relative: &Path, name: &str) -> bool {
    name == ".git"
        || relative
            .iter()
            .chain(std::iter::once(std::ffi::OsStr::new(name)))
            .eq(cmux_config::session_worktrees::PROJECT_FOLDER.iter().map(std::ffi::OsStr::new))
}

/// The folders a walk may still visit.
struct Budget {
    left: usize,
    ran_out: bool,
}

/// A folder's entries, with whether each is a real folder (a symlink to one
/// is not), while the budget lasts.
fn children(root: &Path, relative: &Path, budget: &mut Budget) -> Vec<(String, bool)> {
    if budget.left == 0 {
        budget.ran_out = true;
        return Vec::new();
    }
    budget.left = budget.left.saturating_sub(1);
    let Ok(entries) = fs::read_dir(root.join(relative)) else { return Vec::new() };
    let mut listed: Vec<(String, bool)> = entries
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            let is_directory = entry.file_type().ok()?.is_dir();
            (!skipped(relative, &name)).then_some((name, is_directory))
        })
        .collect();
    listed.sort();
    listed
}

/// Whether a path's names match a pattern's segments. One table row per
/// segment, from the last: each `**` costs a pass over the names, never a
/// search through every way to split them.
fn matches_compiled(segments: &[Segment], names: &[std::borrow::Cow<'_, str>]) -> bool {
    let at = |row: &[bool], index: usize| row.get(index).copied().unwrap_or(false);
    let width = names.len().saturating_add(1);
    if width <= 65 {
        let mut after = [false; 65];
        let mut here = [false; 65];
        if let Some(slot) = after.get_mut(names.len()) {
            *slot = true;
        }
        for segment in segments.iter().rev() {
            if let Some(slice) = here.get_mut(..width) {
                slice.fill(false);
            }
            for index in (0..width).rev() {
                let next = index.saturating_add(1);
                let value = match segment {
                    Segment::AnyDepth => at(&after, index) || at(&here, next),
                    other => {
                        at(&after, next)
                            && names
                                .get(index)
                                .is_some_and(|name| other.matches_name(name.as_ref()))
                    }
                };
                if let Some(slot) = here.get_mut(index) {
                    *slot = value;
                }
            }
            std::mem::swap(&mut after, &mut here);
        }
        return at(&after, 0);
    }
    // `after[j]`: whether the segments after this one match `names[j..]`.
    let mut after: Vec<bool> = (0..width).map(|index| index == names.len()).collect();
    let mut here = vec![false; width];
    for segment in segments.iter().rev() {
        here.fill(false);
        for index in (0..width).rev() {
            let next = index.saturating_add(1);
            let value = match segment {
                Segment::AnyDepth => at(&after, index) || at(&here, next),
                other => {
                    at(&after, next)
                        && names.get(index).is_some_and(|name| other.matches_name(name.as_ref()))
                }
            };
            if let Some(slot) = here.get_mut(index) {
                *slot = value;
            }
        }
        std::mem::swap(&mut after, &mut here);
    }
    at(&after, 0)
}

#[cfg(test)]
fn matches(segments: &[String], names: &[String]) -> bool {
    let compiled: Vec<Segment> = segments.iter().map(|s| Segment::from_str(s)).collect();
    let borrowed: Vec<std::borrow::Cow<'_, str>> =
        names.iter().map(|s| std::borrow::Cow::Borrowed(s.as_str())).collect();
    matches_compiled(&compiled, &borrowed)
}

fn is_glob(segment: &str) -> bool {
    segment.contains(['*', '?'])
}

/// `*` (any run) and `?` (one byte) within one name.
fn glob(pattern: &[u8], name: &[u8]) -> bool {
    let (mut p, mut n) = (0, 0);
    let mut star: Option<(usize, usize)> = None;
    while n < name.len() {
        match pattern.get(p) {
            Some(b'*') => {
                star = Some((p, n));
                p = p.saturating_add(1);
            }
            Some(b'?') => {
                p = p.saturating_add(1);
                n = n.saturating_add(1);
            }
            Some(byte) if Some(byte) == name.get(n) => {
                p = p.saturating_add(1);
                n = n.saturating_add(1);
            }
            _ => match star {
                Some((star_p, star_n)) => {
                    let next_n = star_n.saturating_add(1);
                    p = star_p.saturating_add(1);
                    n = next_n;
                    star = Some((star_p, next_n));
                }
                None => return false,
            },
        }
    }
    pattern.get(p..).is_none_or(|rest| rest.iter().all(|byte| *byte == b'*'))
}

struct Copier<'a> {
    source: at::Folder,
    destination: at::Folder,
    /// Where the checkout is, to list a folder's names and to tell a link
    /// inside it from one out of it; every read goes through `source`.
    source_root: PathBuf,
    report: Report,
    /// A `!` pattern takes a path back inside a selected folder too.
    patterns: &'a [Pattern],
    has_negations: bool,
    cancelled: &'a dyn Fn() -> bool,
    /// The folders a selected folder's copy may still walk into.
    folders_left: usize,
    /// Reusable file copy buffer (avoids allocating 1 MiB per file).
    copy_buf: Vec<u8>,
    /// Cached open `(parent, source_parent, dest_parent)` for consecutive siblings.
    cached_parent: Option<(PathBuf, at::Folder, Option<at::Folder>)>,
}

impl Copier<'_> {
    /// Whether a link in `parent` to `target` stays in the repository, both
    /// as written (no `..` climbs out of it) and once every link it passes
    /// is followed.
    fn inside(&self, parent: &Path, target: &Path) -> bool {
        let mut lexical =
            if target.is_absolute() { PathBuf::new() } else { self.source_root.join(parent) };
        for component in target.components() {
            match component {
                std::path::Component::ParentDir => {
                    lexical.pop();
                }
                std::path::Component::CurDir => {}
                other => lexical.push(other),
            }
        }
        lexical.starts_with(&self.source_root)
            && fs::canonicalize(self.source_root.join(parent).join(target))
                .is_ok_and(|resolved| resolved.starts_with(&self.source_root))
    }

    fn entry(&mut self, relative: &Path) {
        if (self.cancelled)() {
            return;
        }
        let Some(name) = relative.file_name() else { return };
        let parent = relative.parent().unwrap_or(Path::new(""));
        let cache_hit = self.cached_parent.as_ref().is_some_and(|(p, _, _)| p == parent);
        if !cache_hit {
            let Ok(source_parent) = self.source.folder(parent, None) else { return };
            self.cached_parent = Some((parent.to_path_buf(), source_parent, None));
        }
        let Some((_, source_parent, _)) = &self.cached_parent else { return };
        let Ok(kind) = source_parent.kind(name) else { return };
        if self.has_negations
            && deciding(self.patterns, relative, kind == at::Kind::Folder)
                .is_some_and(|last| last.negated)
        {
            return;
        }
        if kind == at::Kind::Folder {
            self.copy_folder(relative);
            return;
        }
        if kind == at::Kind::Other {
            let entry = format!("{}: not a regular file", relative.display());
            Report::note(&mut self.report.problems, entry);
            return;
        }
        let made = match kind {
            at::Kind::Link => {
                let Some((_, source_parent, _)) = &self.cached_parent else { return };
                let target = match source_parent.read_link(name) {
                    Ok(target) => target,
                    Err(error) => {
                        self.problem(relative, &error);
                        return;
                    }
                };
                if !self.inside(parent, &target) {
                    Report::note(&mut self.report.outside, relative.display().to_string());
                    return;
                }
                self.ensure_dest_cached(parent).and_then(|dst| dst.link(name, &target))
            }
            at::Kind::File => {
                let mut cached = self.cached_parent.take();
                let res = if let Some((_, ref src_dir, ref mut dst_slot)) = cached {
                    let dst_res = match dst_slot {
                        Some(dst) => Ok(dst),
                        None => match self.destination.folder(parent, Some(&self.source)) {
                            Ok(dst) => Ok(dst_slot.insert(dst)),
                            Err(e) => Err(e),
                        },
                    };
                    dst_res.and_then(|dst| {
                        dst.copy_from(src_dir, name, self.cancelled, &mut self.copy_buf)
                    })
                } else {
                    Err(std::io::Error::other("missing cached parent"))
                };
                self.cached_parent = cached;
                res
            }
            at::Kind::Folder | at::Kind::Other => return,
        };
        self.record_outcome(relative, made);
    }

    fn ensure_dest_cached(&mut self, parent: &Path) -> std::io::Result<&at::Folder> {
        if let Some((_, _, dst_slot)) = &mut self.cached_parent {
            if dst_slot.is_none() {
                *dst_slot = Some(self.destination.folder(parent, Some(&self.source))?);
            }
            if let Some(dst) = dst_slot.as_ref() {
                return Ok(dst);
            }
        }
        Err(std::io::Error::other("missing cached parent"))
    }

    fn copy_folder(&mut self, relative: &Path) {
        let Some(left) = self.folders_left.checked_sub(1) else {
            let note = format!(
                "stopped copying after {MAX_VISITED_DIRECTORIES} folders: some files are not copied"
            );
            if !self.report.problems.contains(&note) {
                Report::note(&mut self.report.problems, note);
            }
            return;
        };
        self.folders_left = left;
        let Ok(src_dir) = self.source.folder(relative, None) else { return };
        let dst_dir = match self.destination.folder(relative, Some(&self.source)) {
            Ok(dir) => dir,
            Err(error) => {
                self.problem(relative, &error);
                return;
            }
        };
        self.cached_parent = Some((relative.to_path_buf(), src_dir, Some(dst_dir)));
        let Ok(entries) = fs::read_dir(self.source_root.join(relative)) else { return };
        let mut names: Vec<_> = entries.flatten().map(|entry| entry.file_name()).collect();
        names.sort();
        for name in names.into_iter().filter(|name| name != ".git") {
            self.entry(&relative.join(name));
        }
    }

    fn record_outcome(&mut self, relative: &Path, made: std::io::Result<()>) {
        match made {
            Ok(()) => self.report.copied = self.report.copied.saturating_add(1),
            // The worktree's own file (one saved since the walk began too).
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                self.report.kept = self.report.kept.saturating_add(1);
            }
            Err(error) => self.problem(relative, &error),
        }
    }

    fn problem(&mut self, relative: &Path, error: &std::io::Error) {
        let entry = if at::is_link_error(error) {
            format!("{}: the worktree has a link there", relative.display())
        } else {
            format!("{}: {error}", relative.display())
        };
        Report::note(&mut self.report.problems, entry);
    }
}

#[path = "worktree_include_at.rs"]
mod at;

#[cfg(test)]
#[path = "worktree_include_tests.rs"]
mod tests;
