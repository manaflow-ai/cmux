//! The public-text check on `_acpmux/github/write` (`github_write.rs`): a PR or issue title, body
//! or comment that a write would post to a repo not known private is refused when it carries a
//! readable agent link, one of the caller's private words (its machines' names and addresses), or
//! the id of the session asking. GitHub keeps the first revision of a body in its edit history, so
//! the check runs before `gh` does.
//!
//! The daemon ships in a public product and knows no one's machines: the private words come with the call
//! (`leakWords`), and the daemon adds the calling session's own ids itself. A repo is private only
//! when the call says `private: true`; anything else is public. Words shorter than [`MIN_WORD`]
//! are ignored, as ordinary words would match.
//!
//! What is read: `gh pr|issue create|edit|comment`'s `--title`/`-t`, `--body`/`-b` and
//! `--body-file`/`-F` (a file it reads; `-` is stdin, which a write never gets), and a `gh api`
//! call's `title=`/`body=` fields (`-f`, `--raw-field`, `-F`, `--field`, `@FILE` read) and its
//! `--input FILE`, read whole. A file that cannot be read is refused, as it cannot be checked.

use regex::Regex;
use serde_json::{Value, json};
use std::sync::LazyLock;

use crate::rpc::RpcError;

/// The shortest private word or session id checked.
pub const MIN_WORD: usize = 6;
/// The most bytes read from one body file.
const MAX_FILE: u64 = 1024 * 1024;

// A constant pattern, so it always compiles; None only keeps the daemon from panicking if not.
static READABLE_LINK: LazyLock<Option<Regex>> = LazyLock::new(|| {
    Regex::new(r"(?i)cmux://agent/\S*|deeplink/agent\?\S*\b(?:host|session|name)=\S*").ok()
});

/// The env naming this daemon's private-repo list: a JSON file whose `private` is a list of
/// OWNER/REPO, as `{"private": ["owner/repo"]}`. Unset by default. With a list loaded, it alone
/// says which repos are private: a caller's `private: true` for a repo not in it is ignored, so a
/// caller cannot turn the check off. With none, the caller's `private` is taken as before.
pub const PRIVATE_REPOS_ENV: &str = "ACPMUX_GH_PRIVATE_REPOS";
/// The most bytes read from the private-repo list.
const MAX_LIST: u64 = 256 * 1024;

/// The private repos in the list [`PRIVATE_REPOS_ENV`] names, lowercased; None when no list is
/// named. A list that is named but cannot be read or parsed is empty, so every repo is public.
pub(super) fn private_list() -> Option<Vec<String>> {
    let path = std::env::var_os(PRIVATE_REPOS_ENV)?;
    Some(read_list(std::path::Path::new(&path)))
}

pub(super) fn read_list(path: &std::path::Path) -> Vec<String> {
    use std::io::Read;
    let mut s = String::new();
    let read = std::fs::File::open(path).and_then(|f| f.take(MAX_LIST).read_to_string(&mut s));
    if read.is_err() {
        return Vec::new();
    }
    let Ok(v) = serde_json::from_str::<Value>(&s) else { return Vec::new() };
    v.get("private")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).map(str::to_ascii_lowercase).collect())
        .unwrap_or_default()
}

/// The OWNER/REPO a call writes to: `--repo`/`-R`, a `gh api repos/OWNER/REPO/...` path, else the
/// checkout's `origin` (see `github_write_pr_target::repo_of`). None when unknown.
pub(super) fn named_repo(args: &[String]) -> Option<String> {
    let mut i = 0;
    while let Some(a) = args.get(i).map(String::as_str) {
        if a == "--" {
            break;
        }
        if let Some((v, _)) = value_at(args, i, "--repo", "-R") {
            let parts: Vec<&str> = v.rsplitn(3, '/').collect();
            if let [name, owner, ..] = parts.as_slice() {
                return Some(format!("{owner}/{name}"));
            }
            return None;
        }
        i += 1;
    }
    if args.first().map(String::as_str) == Some("api") {
        for a in args.get(1..).unwrap_or_default() {
            let p = a.strip_prefix("https://api.github.com").unwrap_or(a);
            let p = p.trim_start_matches('/');
            if let Some(rest) = p.strip_prefix("repos/") {
                let mut parts = rest.split(['/', '?']);
                if let (Some(o), Some(n)) = (parts.next(), parts.next())
                    && !o.is_empty()
                    && !n.is_empty()
                    && !o.contains('{')
                    && !n.contains('{')
                {
                    return Some(format!("{o}/{n}"));
                }
            }
        }
    }
    None
}

/// Whether the repo counts private: by the daemon's list when it has one, else the caller's word.
pub(super) fn is_private(caller_says: bool, repo: Option<&str>, list: Option<&[String]>) -> bool {
    match list {
        Some(list) => repo.is_some_and(|r| list.iter().any(|p| p.eq_ignore_ascii_case(r))),
        None => caller_says,
    }
}

/// What the check reads from a call: whether the repo is private and the words it may not name.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Guard {
    pub private: bool,
    pub words: Vec<String>,
}

pub(super) fn guard_of(params: &Value) -> Result<Guard, RpcError> {
    let private = match params.get("private") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(_) => return Err(RpcError::invalid_params("private must be true or false")),
    };
    let words = match params.get("leakWords") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(a)) => a
            .iter()
            .map(|w| w.as_str().map(str::to_owned))
            .collect::<Option<Vec<_>>>()
            .ok_or_else(|| RpcError::invalid_params("leakWords must be strings"))?,
        Some(_) => return Err(RpcError::invalid_params("leakWords must be a list of strings")),
    };
    Ok(Guard { private, words })
}

fn word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

/// WORD in TEXT as a whole name, not inside a longer name, path or address (ASCII case folded).
pub(super) fn whole(word: &str, text: &str) -> bool {
    if word.is_empty() {
        return false;
    }
    let (w, t) = (word.to_ascii_lowercase(), text.to_ascii_lowercase());
    let mut from = 0;
    while let Some(at) = t[from..].find(&w) {
        let start = from + at;
        let end = start + w.len();
        let before = t[..start].chars().next_back();
        let mut after = t[end..].chars();
        let next = after.next();
        let ok_before = !before.is_some_and(|c| word_char(c) || c == '.' || c == '-');
        let ok_after = match next {
            None => true,
            Some(c) if word_char(c) || c == '-' => false,
            Some('.') => !after.next().is_some_and(word_char),
            Some(_) => true,
        };
        if ok_before && ok_after {
            return true;
        }
        from = start + t[start..].chars().next().map_or(1, char::len_utf8);
    }
    false
}

/// What in TEXT may not appear in a public repo, each named once. `words` are the caller's private
/// words, `sessions` the ids of the session asking.
pub fn leaks(text: &str, words: &[String], sessions: &[String]) -> Vec<String> {
    let mut found: Vec<String> = Vec::new();
    let mut add = |s: String| {
        if !found.contains(&s) {
            found.push(s);
        }
    };
    for m in READABLE_LINK.iter().flat_map(|re| re.find_iter(text)) {
        let shown: String = m.as_str().chars().take(80).collect();
        add(format!("a readable agent link {shown:?}"));
    }
    for word in words.iter().map(|w| w.trim()).filter(|w| w.chars().count() >= MIN_WORD) {
        if whole(word, text) {
            add(format!("the private name {word:?}"));
        }
    }
    for sid in sessions.iter().map(|s| s.trim()).filter(|s| s.chars().count() >= MIN_WORD) {
        if whole(sid, text) {
            add("this session's id".to_owned());
        }
    }
    found
}

/// The value of FLAG at `args[i]`: `--flag=v` or `-fv` in the word, else the next word.
fn value_at<'a>(args: &'a [String], i: usize, long: &str, short: &str) -> Option<(&'a str, usize)> {
    let word = args.get(i)?.as_str();
    if word == long || word == short {
        return args.get(i + 1).map(|v| (v.as_str(), 2));
    }
    if let Some(v) = word.strip_prefix(long).and_then(|r| r.strip_prefix('=')) {
        return Some((v, 1));
    }
    if !short.is_empty()
        && let Some(v) = word.strip_prefix(short).filter(|r| !r.is_empty())
    {
        return Some((v.strip_prefix('=').unwrap_or(v), 1));
    }
    None
}

/// One piece of text the write would post, or a file to read for it.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Text {
    Inline(String),
    File(String),
}

/// The titles and bodies a write would post (`gh pr|issue create|edit|comment`, `gh api`).
pub(super) fn texts(args: &[String]) -> Vec<Text> {
    let mut out = Vec::new();
    let verb = (args.first().map(String::as_str), args.get(1).map(String::as_str));
    let posts =
        matches!(verb, (Some("pr" | "issue"), Some("create" | "edit" | "comment" | "review")));
    let api = verb.0 == Some("api");
    if !posts && !api {
        return out;
    }
    let mut i = 2.min(args.len());
    if api {
        i = 1;
    }
    while i < args.len() {
        if args.get(i).map(String::as_str) == Some("--") {
            break;
        }
        if posts {
            if let Some((v, n)) =
                value_at(args, i, "--title", "-t").or_else(|| value_at(args, i, "--body", "-b"))
            {
                out.push(Text::Inline(v.to_owned()));
                i += n;
                continue;
            }
            if let Some((v, n)) = value_at(args, i, "--body-file", "-F") {
                out.push(Text::File(v.to_owned()));
                i += n;
                continue;
            }
        } else {
            if let Some((v, n)) = value_at(args, i, "--raw-field", "-f") {
                if let Some(t) = field_text(v) {
                    out.push(Text::Inline(t.to_owned()));
                }
                i += n;
                continue;
            }
            if let Some((v, n)) = value_at(args, i, "--field", "-F") {
                if let Some(t) = field_text(v) {
                    out.push(match t.strip_prefix('@') {
                        Some(path) => Text::File(path.to_owned()),
                        None => Text::Inline(t.to_owned()),
                    });
                }
                i += n;
                continue;
            }
            if let Some((v, n)) = value_at(args, i, "--input", "") {
                out.push(Text::File(v.to_owned()));
                i += n;
                continue;
            }
        }
        i += 1;
    }
    out
}

/// A `gh api` field's value when the field is text that gets posted (title, body; a GraphQL
/// mutation's query and variables are read whole as well).
fn field_text(field: &str) -> Option<&str> {
    let (name, value) = field.split_once('=')?;
    let name = name.trim_end_matches("[]");
    matches!(name, "title" | "body" | "query" | "input" | "variables").then_some(value)
}

fn read(path: &str, cwd: Option<&str>) -> Result<String, String> {
    if path == "-" {
        return Err("a body on stdin, which a write never gets".to_owned());
    }
    let p = std::path::Path::new(path);
    let p = match cwd {
        Some(dir) if p.is_relative() => std::path::Path::new(dir).join(p),
        _ => p.to_path_buf(),
    };
    use std::io::Read;
    let mut s = String::new();
    std::fs::File::open(&p)
        .and_then(|f| f.take(MAX_FILE).read_to_string(&mut s))
        .map_err(|e| format!("a body file that cannot be read ({e})"))?;
    Ok(s)
}

fn refused(what: &[String]) -> RpcError {
    RpcError::new(
        -32003,
        format!(
            "this write would post {} to a repo not known private: take it out (or send private: true \
             when the repo is private)",
            what.join(", ")
        ),
    )
    .with_data(json!({"reason": "github.write.leak", "found": what}))
}

/// The refusal for a write whose public text leaks, or Ok when it is clean or the repo is private.
pub(super) fn check(
    args: &[String],
    cwd: Option<&str>,
    guard: &Guard,
    sessions: &[String],
) -> Result<(), RpcError> {
    if guard.private {
        return Ok(());
    }
    let mut found: Vec<String> = Vec::new();
    for text in texts(args) {
        let body = match text {
            Text::Inline(s) => s,
            Text::File(path) => match read(&path, cwd) {
                Ok(s) => s,
                Err(why) => {
                    found.push(why);
                    continue;
                }
            },
        };
        for f in leaks(&body, &guard.words, sessions) {
            if !found.contains(&f) {
                found.push(f);
            }
        }
    }
    if found.is_empty() { Ok(()) } else { Err(refused(&found)) }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "github_write_leaks_tests.rs"]
mod tests;
