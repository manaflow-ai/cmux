//! What care never deletes, whatever a family says. Three sources, merged:
//!
//! - the fleet's own list (glaeda-disk's `NEVER_DELETE`: the browser fleet,
//!   the release builder's warm trees, siso), built in;
//! - `/etc/cmux/care-never-delete`, for a machine's owner;
//! - `~/.cmux/care-never-delete`, the user's file: one glob per line,
//!   `#` starts a comment. A glob starting with `~/` is under the home
//!   folder; one with no `/` matches any entry with that name; `*` is any
//!   run of characters inside one path part, `**` any run of parts, `?` one
//!   character. A path is kept when it matches a glob, or lies inside a
//!   folder that does.
//!
//! A file that cannot be read keeps nothing extra but is reported by
//! [`NeverDelete::load`]'s second value, so a status can say so.

use std::borrow::Cow;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// Home-relative folders glaeda-disk never deletes.
const FLEET_HOME: &[&str] =
    &["cmux-browser-fleet", "Library/Caches/cmux-release-support", "Library/Caches/siso"];
/// Names glaeda-disk never deletes (case-insensitive substrings).
/// None contains `/`, so a byte-level ASCII case-insensitive match in a path
/// is guaranteed to lie inside a single path component.
const FLEET_NAMES: &[&str] =
    &["chromium", "cmux-browser", "siso", "depot_tools", "cmux-release-support", "vpython", "cipd"];

#[derive(Debug, Clone, Default)]
pub struct NeverDelete {
    globs: Vec<String>,
    problems: Vec<String>,
}

/// Zero-allocation ASCII case-insensitive substring search (`needle` must be lowercase ASCII).
#[inline]
fn contains_ascii_icase(haystack: &[u8], needle: &[u8]) -> bool {
    let nlen = needle.len();
    if nlen == 0 {
        return true;
    }
    if haystack.len() < nlen {
        return false;
    }
    let Some(&first) = needle.first() else { return true };
    let first_upper = first.to_ascii_uppercase();
    let end = haystack.len().saturating_sub(nlen);
    let mut i = 0usize;
    while i <= end {
        let Some(&b) = haystack.get(i) else { break };
        if (b == first || b == first_upper)
            && haystack
                .get(i..i.saturating_add(nlen))
                .is_some_and(|w| w.eq_ignore_ascii_case(needle))
        {
            return true;
        }
        i = i.saturating_add(1);
    }
    false
}

#[inline]
fn fleet_name_hit(bytes: &[u8]) -> Option<&'static str> {
    FLEET_NAMES.iter().copied().find(|n| contains_ascii_icase(bytes, n.as_bytes()))
}

struct CompiledGlob<'a> {
    original: &'a str,
    resolved: Cow<'a, str>,
    has_wildcard: bool,
}

struct TreeRules<'a> {
    by_name: Vec<CompiledGlob<'a>>,
    by_path: Vec<CompiledGlob<'a>>,
}

impl<'a> TreeRules<'a> {
    fn compile(globs: &'a [String], home: &Path, root: &Path) -> Self {
        let root_str = root.to_string_lossy();
        let mut by_name = Vec::new();
        let mut by_path = Vec::new();
        for glob in globs {
            let resolved: Cow<'a, str> = if let Some(rest) = glob.strip_prefix("~/") {
                Cow::Owned(home.join(rest).to_string_lossy().into_owned())
            } else {
                Cow::Borrowed(glob.as_str())
            };
            let has_wildcard = resolved.as_bytes().iter().any(|&b| b == b'*' || b == b'?');
            if !resolved.contains('/') {
                by_name.push(CompiledGlob { original: glob.as_str(), resolved, has_wildcard });
            } else {
                // Non-wildcard full-path globs can only match a descendant of `root` if they
                // begin with `root/` (ancestors and `root` itself were already checked).
                if !has_wildcard {
                    let could_match = resolved
                        .strip_prefix(root_str.as_ref())
                        .is_some_and(|tail| tail.starts_with('/') || root_str.ends_with('/'));
                    if !could_match {
                        continue;
                    }
                }
                by_path.push(CompiledGlob { original: glob.as_str(), resolved, has_wildcard });
            }
        }
        Self { by_name, by_path }
    }

    #[inline]
    fn check_name(&self, name_bytes: &[u8]) -> Option<String> {
        if let Some(hit) = fleet_name_hit(name_bytes) {
            return Some(format!("its name has {hit}"));
        }
        if !self.by_name.is_empty() {
            let name = String::from_utf8_lossy(name_bytes);
            for rule in &self.by_name {
                let matched = if rule.has_wildcard {
                    glob_match(&rule.resolved, &name)
                } else {
                    rule.resolved.as_ref() == name.as_ref()
                };
                if matched {
                    return Some(rule.original.to_string());
                }
            }
        }
        None
    }

    #[inline]
    fn check_path(&self, path: &Path) -> Option<String> {
        if self.by_path.is_empty() {
            return None;
        }
        let subject = path.to_string_lossy();
        for rule in &self.by_path {
            let matched = if rule.has_wildcard {
                glob_match(&rule.resolved, &subject)
            } else {
                rule.resolved.as_ref() == subject.as_ref()
            };
            if matched {
                return Some(rule.original.to_string());
            }
        }
        None
    }
}

impl NeverDelete {
    /// The built-in list plus the machine's and the user's files. The
    /// second value says which files could not be read.
    pub fn load(home: &Path) -> (Self, Vec<String>) {
        let mut globs = Vec::new();
        for folder in FLEET_HOME {
            globs.push(format!("~/{folder}"));
        }
        let mut problems = Vec::new();
        let files = [PathBuf::from("/etc/cmux/care-never-delete"), user_file(home)];
        for file in files {
            match std::fs::read_to_string(&file) {
                Ok(text) => globs.extend(parse(&text)),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => problems.push(format!("{}: {e}", file.display())),
            }
        }
        (Self { globs, problems: problems.clone() }, problems)
    }

    /// From glob lines, for a caller that has them already.
    pub fn from_globs(globs: impl IntoIterator<Item = String>) -> Self {
        Self { globs: globs.into_iter().collect(), problems: Vec::new() }
    }

    /// Why `path` must stay, if it must: the glob or name that holds it.
    pub fn holds(&self, home: &Path, path: &Path) -> Option<String> {
        if let Some(problem) = self.problems.first() {
            return Some(format!("could not read protection rules: {problem}"));
        }
        let text = path.to_string_lossy();
        if text.bytes().any(|b| b != b'/')
            && let Some(hit) = fleet_name_hit(text.as_bytes())
        {
            return Some(format!("its name has {hit}"));
        }
        for glob in &self.globs {
            if matches_glob(glob, home, path) {
                return Some(glob.clone());
            }
        }
        None
    }

    /// A recursive deletion must preserve protected descendants too. An
    /// incomplete inspection keeps the candidate; links are never followed.
    pub fn holds_tree(&self, home: &Path, path: &Path) -> Option<String> {
        self.inspect_tree(
            home,
            path,
            100_000,
            crate::inventory_fs::deadline_after(Duration::from_secs(1)),
        )
    }

    fn inspect_tree(
        &self,
        home: &Path,
        path: &Path,
        mut remaining: usize,
        deadline: Instant,
    ) -> Option<String> {
        let mut inspect = || -> Result<Option<String>, String> {
            if let Some(why) = self.holds(home, path) {
                return Ok(Some(why));
            }
            if !std::fs::symlink_metadata(path).map_err(|e| e.to_string())?.is_dir() {
                return Ok(None);
            }
            let rules = TreeRules::compile(&self.globs, home, path);
            let need_child_path = !rules.by_path.is_empty();
            let mut stack = vec![std::fs::read_dir(path).map_err(|e| e.to_string())?];
            let mut checked = 0usize;
            while !stack.is_empty() {
                if remaining == 0
                    || stack.len() > 64
                    || ((checked & 255) == 0 && Instant::now() >= deadline)
                {
                    return Err("descendant inspection limit reached".into());
                }
                let Some(entry) = stack.last_mut().and_then(Iterator::next) else {
                    stack.pop();
                    continue;
                };
                remaining = remaining.saturating_sub(1);
                checked = checked.saturating_add(1);
                let entry = entry.map_err(|e| e.to_string())?;
                let fname = entry.file_name();
                if let Some(why) = rules.check_name(fname.as_encoded_bytes()) {
                    return Ok(Some(why));
                }
                let is_dir = entry.file_type().map_err(|e| e.to_string())?.is_dir();
                if need_child_path || is_dir {
                    let child_path = entry.path();
                    if need_child_path && let Some(why) = rules.check_path(&child_path) {
                        return Ok(Some(why));
                    }
                    if is_dir {
                        stack.push(std::fs::read_dir(&child_path).map_err(|e| e.to_string())?);
                    }
                }
            }
            Ok(None)
        };
        match inspect() {
            Ok(why) => why,
            Err(error) => Some(format!("cannot rule out protected descendants: {error}")),
        }
    }

    pub fn len(&self) -> usize {
        self.globs.len()
    }

    pub fn is_empty(&self) -> bool {
        self.globs.is_empty()
    }
}

/// Nothing held but the built-in names; for tests and callers with no home.
pub static NONE: NeverDelete = NeverDelete { globs: Vec::new(), problems: Vec::new() };

pub fn user_file(home: &Path) -> PathBuf {
    home.join(".cmux/care-never-delete")
}

fn parse(text: &str) -> Vec<String> {
    text.lines()
        .map(|line| line.split('#').next().unwrap_or("").trim().to_string())
        .filter(|line| !line.is_empty())
        .collect()
}

/// Whether `glob` holds `path`: `path` or any folder above it matches.
fn matches_glob(glob: &str, home: &Path, path: &Path) -> bool {
    let has_wildcard = glob.as_bytes().iter().any(|&b| b == b'*' || b == b'?');
    if !has_wildcard {
        if let Some(rest) = glob.strip_prefix("~/") {
            let rest_path = Path::new(rest);
            return path.strip_prefix(home).is_ok_and(|rel| rel.starts_with(rest_path));
        }
        if !glob.contains('/') {
            let target = std::ffi::OsStr::new(glob);
            return path.components().any(|c| c.as_os_str() == target);
        }
        return path.starts_with(Path::new(glob));
    }
    let absolute: Cow<'_, str> = if let Some(rest) = glob.strip_prefix("~/") {
        Cow::Owned(home.join(rest).to_string_lossy().into_owned())
    } else {
        Cow::Borrowed(glob)
    };
    let by_name = !absolute.contains('/');
    let mut current = Some(path);
    while let Some(candidate) = current {
        let subject: Cow<'_, str> = if by_name {
            candidate.file_name().map(|n| n.to_string_lossy()).unwrap_or(Cow::Borrowed(""))
        } else {
            candidate.to_string_lossy()
        };
        if !subject.is_empty() && glob_match(&absolute, &subject) {
            return true;
        }
        current = candidate.parent();
    }
    false
}

/// `*` within a part, `**` across parts, `?` one character.
/// Iterative two-pointer matcher (zero-alloc on ASCII, linear-time without
/// exponential backtracking).
fn glob_match(glob: &str, text: &str) -> bool {
    if glob.is_ascii() && text.is_ascii() {
        return glob_match_bytes(glob.as_bytes(), text.as_bytes());
    }
    glob_match_unicode(glob, text)
}

fn glob_match_bytes(g: &[u8], t: &[u8]) -> bool {
    let (mut gi, mut ti) = (0usize, 0usize);
    let mut deep_star: Option<(usize, usize)> = None;
    let mut part_star: Option<(usize, usize)> = None;
    while ti < t.len() {
        match g.get(gi).copied() {
            Some(b'*') => {
                if g.get(gi.saturating_add(1)) == Some(&b'*') {
                    gi = gi.saturating_add(2);
                    while g.get(gi) == Some(&b'*') {
                        gi = gi.saturating_add(1);
                    }
                    deep_star = Some((gi, ti));
                    part_star = None;
                } else {
                    gi = gi.saturating_add(1);
                    part_star = Some((gi, ti));
                }
            }
            Some(b'?') if t.get(ti) != Some(&b'/') => {
                gi = gi.saturating_add(1);
                ti = ti.saturating_add(1);
            }
            Some(c) if t.get(ti) == Some(&c) => {
                gi = gi.saturating_add(1);
                ti = ti.saturating_add(1);
            }
            _ => {
                if let Some((ps_g, ps_t)) = part_star {
                    if t.get(ps_t) != Some(&b'/') {
                        let next_t = ps_t.saturating_add(1);
                        part_star = Some((ps_g, next_t));
                        gi = ps_g;
                        ti = next_t;
                        continue;
                    }
                    part_star = None;
                }
                if let Some((ds_g, ds_t)) = deep_star {
                    let next_t = ds_t.saturating_add(1);
                    deep_star = Some((ds_g, next_t));
                    gi = ds_g;
                    ti = next_t;
                    continue;
                }
                return false;
            }
        }
    }
    while g.get(gi) == Some(&b'*') {
        gi = gi.saturating_add(1);
    }
    gi == g.len()
}

fn glob_match_unicode(glob: &str, text: &str) -> bool {
    let g: Vec<char> = glob.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut gi, mut ti) = (0usize, 0usize);
    let mut deep_star: Option<(usize, usize)> = None;
    let mut part_star: Option<(usize, usize)> = None;
    while ti < t.len() {
        match g.get(gi).copied() {
            Some('*') => {
                if g.get(gi.saturating_add(1)) == Some(&'*') {
                    gi = gi.saturating_add(2);
                    while g.get(gi) == Some(&'*') {
                        gi = gi.saturating_add(1);
                    }
                    deep_star = Some((gi, ti));
                    part_star = None;
                } else {
                    gi = gi.saturating_add(1);
                    part_star = Some((gi, ti));
                }
            }
            Some('?') if t.get(ti) != Some(&'/') => {
                gi = gi.saturating_add(1);
                ti = ti.saturating_add(1);
            }
            Some(c) if t.get(ti) == Some(&c) => {
                gi = gi.saturating_add(1);
                ti = ti.saturating_add(1);
            }
            _ => {
                if let Some((ps_g, ps_t)) = part_star {
                    if t.get(ps_t) != Some(&'/') {
                        let next_t = ps_t.saturating_add(1);
                        part_star = Some((ps_g, next_t));
                        gi = ps_g;
                        ti = next_t;
                        continue;
                    }
                    part_star = None;
                }
                if let Some((ds_g, ds_t)) = deep_star {
                    let next_t = ds_t.saturating_add(1);
                    deep_star = Some((ds_g, next_t));
                    gi = ds_g;
                    ti = next_t;
                    continue;
                }
                return false;
            }
        }
    }
    while g.get(gi) == Some(&'*') {
        gi = gi.saturating_add(1);
    }
    gi == g.len()
}

#[cfg(test)]
#[path = "never_delete_tests.rs"]
mod tests;
