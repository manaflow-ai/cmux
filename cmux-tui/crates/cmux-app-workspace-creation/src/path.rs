//! The two path rules a spawn uses: `~` expansion (`NSString.expandingTildeInPath`) and a folder's
//! name (`WorkspaceSpawn.folderName`).

/// `path` with a leading `~` (alone, or followed by `/`) replaced by `home`, as
/// `NSString.expandingTildeInPath` does for the person's own home. An expanded path loses its
/// trailing slashes (`~/` is `home`), as NSString's path methods give it. `~user` and any other
/// path come back as they are: the app never names another user's home here.
pub fn expand_tilde(path: &str, home: &str) -> String {
    let rest = if path == "~" {
        ""
    } else if let Some(rest) = path.strip_prefix("~/") {
        rest
    } else {
        return path.to_owned();
    };
    let home = trim_trailing_slashes(home);
    if rest.is_empty() {
        return home.to_owned();
    }
    let rest_trimmed = rest.trim_end_matches('/');
    if rest_trimmed.is_empty() {
        return if home.is_empty() { "/".to_owned() } else { home.to_owned() };
    }
    let mut out = String::with_capacity(home.len() + 1 + rest_trimmed.len());
    out.push_str(home);
    out.push('/');
    out.push_str(rest_trimmed);
    out
}

fn trim_trailing_slashes(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() && path.starts_with('/') { "/" } else { trimmed }
}

struct ResolvedParts<'a> {
    inline: [&'a str; 16],
    len: usize,
    heap: Vec<&'a str>,
}

impl<'a> ResolvedParts<'a> {
    fn new() -> Self {
        Self { inline: [""; 16], len: 0, heap: Vec::new() }
    }

    #[inline]
    fn last(&self) -> Option<&'a str> {
        if !self.heap.is_empty() {
            self.heap.last().copied()
        } else {
            self.len.checked_sub(1).and_then(|i| self.inline.get(i).copied())
        }
    }

    #[inline]
    fn pop(&mut self) {
        if !self.heap.is_empty() {
            self.heap.pop();
            if self.heap.is_empty() {
                self.len = 0;
            }
        } else {
            self.len = self.len.saturating_sub(1);
        }
    }

    #[inline]
    fn push(&mut self, part: &'a str) {
        if !self.heap.is_empty() {
            self.heap.push(part);
        } else if let Some(slot) = self.inline.get_mut(self.len) {
            *slot = part;
            self.len += 1;
        } else {
            self.heap.reserve(32);
            self.heap.extend_from_slice(self.inline.as_slice());
            self.heap.push(part);
        }
    }

    fn as_slice(&self) -> &[&'a str] {
        if !self.heap.is_empty() {
            self.heap.as_slice()
        } else {
            self.inline.get(..self.len).unwrap_or_default()
        }
    }
}

fn resolve_components<'a>(path: &'a str, base: Option<&'a str>) -> ResolvedParts<'a> {
    let mut parts = ResolvedParts::new();
    let mut push_segment = |part: &'a str, is_abs: bool| match part {
        "" | "." => {}
        ".." => {
            if parts.last().is_some_and(|last| last != "..") {
                parts.pop();
            } else if !is_abs {
                parts.push("..");
            }
        }
        other => parts.push(other),
    };
    match base {
        Some(base) if !path.starts_with('/') => {
            let is_abs = base.is_empty() || base.starts_with('/');
            for part in base.split('/').chain(path.split('/')) {
                push_segment(part, is_abs);
            }
        }
        _ => {
            let is_abs = path.starts_with('/');
            for part in path.split('/') {
                push_segment(part, is_abs);
            }
        }
    }
    parts
}

/// The components of `path` once `.` is dropped and `..` takes back the one before it
/// (`URL.standardizedFileURL`). A relative `path` is first put under `base` (the process's
/// folder, as `URL(fileURLWithPath:)` resolves it); with no `base` it stays relative.
pub fn standardized_components(path: &str, base: Option<&str>) -> Vec<String> {
    let parts = resolve_components(path, base);
    parts.as_slice().iter().map(|s| (*s).to_owned()).collect()
}

/// A folder's name for a workspace opened on it (`WorkspaceSpawn.folderName`): the last component of
/// the standardized path, trimmed of whitespace and newlines; nil for the root, an empty name, or a
/// relative path that standardizes to nothing. `base` resolves a relative path (see
/// [`standardized_components`]).
pub fn folder_name(directory: &str, base: Option<&str>) -> Option<String> {
    let parts = resolve_components(directory, base);
    let last = parts.last()?;
    let name = last.trim();
    if name.is_empty() || name == "/" || name == ".." { None } else { Some(name.to_owned()) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tilde_expands_only_the_persons_home() {
        assert_eq!(expand_tilde("~", "/Users/a"), "/Users/a");
        assert_eq!(expand_tilde("~/", "/Users/a"), "/Users/a");
        assert_eq!(expand_tilde("~/src/x", "/Users/a/"), "/Users/a/src/x");
        assert_eq!(expand_tilde("~/src/x/", "/Users/a"), "/Users/a/src/x");
        assert_eq!(expand_tilde("~bob/x", "/Users/a"), "~bob/x");
        assert_eq!(expand_tilde("/tmp/~", "/Users/a"), "/tmp/~");
        assert_eq!(expand_tilde("", "/Users/a"), "");
        assert_eq!(expand_tilde("~", "/"), "/");
    }

    #[test]
    fn folder_name_is_the_standardized_last_component() {
        assert_eq!(folder_name("/Users/a/proj", None).as_deref(), Some("proj"));
        assert_eq!(folder_name("/Users/a/proj/", None).as_deref(), Some("proj"));
        assert_eq!(folder_name("/Users/a/proj/./", None).as_deref(), Some("proj"));
        assert_eq!(folder_name("/Users/a/proj/sub/..", None).as_deref(), Some("proj"));
        assert_eq!(folder_name("/Users/a/  spaced  ", None).as_deref(), Some("spaced"));
        assert_eq!(folder_name("/", None), None);
        assert_eq!(folder_name("/..", None), None);
        assert_eq!(folder_name("/a/   ", None), None);
        assert_eq!(folder_name("proj", Some("/work")).as_deref(), Some("proj"));
        assert_eq!(folder_name("..", Some("/work/x")).as_deref(), Some("work"));
        // Deep paths exceeding the 16-component inline buffer spill cleanly to heap.
        let deep = "/a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/s/../t/./";
        assert_eq!(folder_name(deep, None).as_deref(), Some("t"));
        assert_eq!(standardized_components(deep, None).len(), 19);
        // Empty base acts like leading slash when joining "{base}/{path}".
        assert_eq!(standardized_components("../x", Some("")), vec!["x"]);
        assert_eq!(standardized_components("../../x", None), vec!["..", "..", "x"]);
    }

    #[test]
    fn tilde_edge_cases_match_nsstring_trimming() {
        assert_eq!(expand_tilde("~///", "/Users/a/"), "/Users/a");
        assert_eq!(expand_tilde("~///", ""), "/");
        assert_eq!(expand_tilde("~/", ""), "");
        assert_eq!(expand_tilde("~///", "/"), "/");
        assert_eq!(expand_tilde("~/src/x///", "/"), "//src/x");
    }
}
