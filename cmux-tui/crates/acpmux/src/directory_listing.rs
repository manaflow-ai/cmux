//! One folder's entries, a page at a time, for `_acpmux/directories` ([`handle`]):
//! what a client's folder browser shows (the Mac app's, and a paired phone's with the app's
//! rules, `server/pairing.rs` `origin_of`). One `read_dir` of the folder per page, never a walk
//! below it. An entry's kind comes from its directory entry's own type (`d_type`), so no entry is
//! stat'ed but a symbolic link, which is followed once to say whether it is a folder. The order
//! is decided here: folders first, then by name, case-insensitively and with numbers in order
//! (`file 2` before `file 10`), so a client sorts nothing.

use std::cmp::Ordering;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use crate::rpc::RpcError;

/// A page's entries when the request names no `limit`.
pub const DEFAULT_LIMIT: usize = 200;
/// The most entries one page holds.
pub const MAX_LIMIT: usize = 1000;

/// What a page lists.
#[derive(Clone, Copy, Debug, Default)]
pub struct Options {
    /// Names that start with a dot are listed too.
    pub hidden: bool,
    /// Files are listed too (after the folders), not only folders.
    pub files: bool,
}

/// One listed entry.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    pub name: String,
    pub path: PathBuf,
    pub dir: bool,
    pub hidden: bool,
}

impl Entry {
    pub fn value(&self) -> Value {
        json!({
            "name": self.name,
            "path": self.path,
            "kind": if self.dir { "dir" } else { "file" },
            "hidden": self.hidden,
        })
    }
}

/// A page of a folder's sorted entries.
#[derive(Debug)]
pub struct Page {
    pub entries: Vec<Entry>,
    /// The offset of the next page; None at the end.
    pub next: Option<usize>,
    /// How many entries the whole folder lists under these options.
    pub total: usize,
}

/// The cursor a page names its next page by (opaque to clients).
pub fn cursor_text(offset: usize) -> String {
    format!("o{offset}")
}

/// The offset a cursor names; an unreadable one is an error, never the first page.
pub fn parse_cursor(text: &str) -> Option<usize> {
    text.strip_prefix('o')?.parse().ok()
}

/// The page of `path`'s entries starting at `offset`, at most `limit` (clamped to
/// 1..=[`MAX_LIMIT`]). Blocking: run it off the runtime.
pub fn page(path: &Path, options: Options, offset: usize, limit: usize) -> std::io::Result<Page> {
    let mut entries = read(path, options)?;
    entries.sort_by(order);
    let total = entries.len();
    let limit = limit.clamp(1, MAX_LIMIT);
    let start = offset.min(total);
    let end = start.saturating_add(limit).min(total);
    let next = (end < total).then_some(end);
    let entries = entries.drain(start..end).collect();
    Ok(Page { entries, next, total })
}

/// The folder's entries under `options`, unsorted: one `read_dir`, each entry's kind from its
/// directory entry, a symbolic link followed once.
fn read(path: &Path, options: Options) -> std::io::Result<Vec<Entry>> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(path)? {
        let Ok(entry) = entry else { continue };
        let name = entry.file_name().to_string_lossy().into_owned();
        let hidden = name.starts_with('.');
        if hidden && !options.hidden {
            continue;
        }
        let Ok(kind) = entry.file_type() else { continue };
        let dir = if kind.is_symlink() {
            std::fs::metadata(entry.path()).is_ok_and(|m| m.is_dir())
        } else {
            kind.is_dir()
        };
        if !dir && !options.files {
            continue;
        }
        out.push(Entry { name, path: entry.path(), dir, hidden });
    }
    Ok(out)
}

/// Folders first, then [`natural`] by name.
fn order(a: &Entry, b: &Entry) -> Ordering {
    b.dir.cmp(&a.dir).then_with(|| natural(&a.name, &b.name))
}

/// Names compared case-insensitively, a run of digits by its number (`a2` before `a10`); equal
/// so far, by the names themselves, so the order is total.
pub fn natural(a: &str, b: &str) -> Ordering {
    let (mut x, mut y) = (a.chars().peekable(), b.chars().peekable());
    loop {
        match (x.peek().copied(), y.peek().copied()) {
            (None, None) => return a.cmp(b),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(c), Some(d)) if c.is_ascii_digit() && d.is_ascii_digit() => {
                let n = digits(&mut x);
                let m = digits(&mut y);
                let (n_trim, m_trim) = (n.trim_start_matches('0'), m.trim_start_matches('0'));
                let by_number = n_trim.len().cmp(&m_trim.len()).then_with(|| n_trim.cmp(m_trim));
                if by_number != Ordering::Equal {
                    return by_number;
                }
            }
            (Some(c), Some(d)) => {
                let by_char = c.to_lowercase().cmp(d.to_lowercase());
                if by_char != Ordering::Equal {
                    return by_char;
                }
                x.next();
                y.next();
            }
        }
    }
}

fn digits(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) -> String {
    let mut run = String::new();
    while let Some(c) = chars.peek().copied().filter(char::is_ascii_digit) {
        run.push(c);
        chars.next();
    }
    run
}

/// `_acpmux/directories {cwd?, path?, hidden?, files?, cursor?, limit?}`: `path` (resolved against
/// `cwd`, else the home folder) and its entries. With none of `hidden`, `files`, `cursor` or
/// `limit` the reply is the legacy one (`{path, parent, home, directories}`: every child folder,
/// hidden ones too, by path). Otherwise a page: `{path, parent, home, directories, entries, total,
/// nextCursor?}`, `entries` being `[{name, path, kind: "dir"|"file", hidden}]` in this module's
/// order, `directories` the page's folders by path, `total` every entry the options list, and
/// `nextCursor` the next page's cursor while one remains. Read on a blocking thread.
pub async fn handle(params: &Value) -> Result<Value, RpcError> {
    let home = dirs::home_dir().unwrap_or_default();
    let text = |key: &str| params.get(key).and_then(Value::as_str);
    let base = text("cwd").map(PathBuf::from).unwrap_or_else(|| home.clone());
    let path = crate::directory_input::resolve(&base, text("path").unwrap_or(""), &home, None)
        .map_err(|e| RpcError::invalid_params(e.to_string()))?;
    let flag = |key: &str| params.get(key).and_then(Value::as_bool).unwrap_or(false);
    let options = Options { hidden: flag("hidden"), files: flag("files") };
    let paged = ["cursor", "limit", "hidden", "files"].iter().any(|k| params.get(*k).is_some());
    let offset = match params.get("cursor") {
        None | Some(Value::Null) => 0,
        Some(Value::String(c)) => parse_cursor(c)
            .ok_or_else(|| RpcError::invalid_params("cursor is not one this daemon gave"))?,
        Some(_) => return Err(RpcError::invalid_params("cursor must be a string")),
    };
    let limit = match params.get("limit") {
        None | Some(Value::Null) if paged => DEFAULT_LIMIT,
        None | Some(Value::Null) => usize::MAX,
        Some(v) => {
            v.as_u64().ok_or_else(|| RpcError::invalid_params("limit must be a number"))? as usize
        }
    };
    tokio::task::spawn_blocking(move || -> Result<Value, std::io::Error> {
        let path = std::fs::canonicalize(path)?;
        if !path.is_dir() {
            return Err(std::io::Error::other("not a directory"));
        }
        if !paged {
            let children = crate::directory_input::children(&path);
            return Ok(
                json!({"path": path, "parent": path.parent(), "home": home, "directories": children}),
            );
        }
        let page = page(&path, options, offset, limit)?;
        let directories: Vec<&PathBuf> =
            page.entries.iter().filter(|e| e.dir).map(|e| &e.path).collect();
        let entries: Vec<Value> = page.entries.iter().map(Entry::value).collect();
        let mut reply = json!({"path": path, "parent": path.parent(), "home": home,
            "directories": directories, "entries": entries, "total": page.total});
        if let Some(next) = page.next {
            reply["nextCursor"] = json!(cursor_text(next));
        }
        Ok(reply)
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?
    .map_err(|e| RpcError::invalid_params(e.to_string()))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "directory_listing_tests.rs"]
mod tests;
