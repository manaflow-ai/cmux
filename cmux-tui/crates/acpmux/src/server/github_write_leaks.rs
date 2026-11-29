//! The public-text leak check for `_acpmux/github/write` (`github_write.rs`): a write to a repo
//! that is not declared private may not name a fleet host, a host's numbered alias or address,
//! or carry a readable agent link. It ports `leaks()`, `names()` and `whole()` from
//! leo-workspace's `tools/public_body_guard.py`, which still runs in front of every write in
//! `gh-quota-shim`. This is a second enforcement, in the daemon, so the check holds once the shim
//! goes; it weakens nothing.
//!
//! It runs only when it can judge: the fleet registry (`ACPMUX_FLEET_REGISTRY`) and the declared
//! private repos (`ACPMUX_PRIVATE_REPOS`, `machines/private-repos.json`) both read, and the call
//! names its repo (`-R`, `--repo`, or an `api` path `repos/OWNER/NAME/...`). Otherwise the Python
//! guard stays the gate. A refusal (`github.write.public_leak`) names what kind of word leaked and
//! its first characters, never the whole word.

use regex::Regex;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::SystemTime;

pub const REGISTRY_ENV: &str = "ACPMUX_FLEET_REGISTRY";
pub const PRIVATE_ENV: &str = "ACPMUX_PRIVATE_REPOS";
/// The most bytes of one body file read.
const MAX_FILE: u64 = 1024 * 1024;

/// What one leaked word was, said without the word itself.
#[derive(Debug, PartialEq, Eq)]
pub enum Leak {
    Host(String),
    AgentLink(String),
}

impl Leak {
    /// The word cut to its first three characters, so a refusal never repeats it.
    pub fn said(&self) -> String {
        let (kind, word) = match self {
            Leak::Host(w) => ("fleet host", w),
            Leak::AgentLink(w) => ("readable agent link", w),
        };
        let head: String = word.chars().take(3).collect();
        format!("{kind} '{head}…' ({} chars)", word.chars().count())
    }
}

fn readable_link() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"(?i)cmux://agent/\S*|deeplink/agent\?\S*\b(?:host|session|name)=\S*")
            .expect("static regex")
    })
}

/// Every machine name, numbered alias and address a registry document lists, longest first.
/// An alias counts only with a digit in it ("ios" and "mbp" are ordinary words).
pub fn names_of(doc: &Value) -> Vec<String> {
    let mut out = std::collections::BTreeSet::new();
    if let Some(machines) = doc.get("machines").and_then(Value::as_object) {
        for (name, entry) in machines {
            out.insert(name.clone());
            if let Some(aliases) = entry.get("aliases").and_then(Value::as_array) {
                out.extend(
                    aliases
                        .iter()
                        .filter_map(Value::as_str)
                        .filter(|a| a.chars().any(|c| c.is_ascii_digit()))
                        .map(str::to_owned),
                );
            }
            if let Some(address) = entry.get("address").and_then(Value::as_object) {
                out.extend(address.values().filter_map(Value::as_str).map(str::to_owned));
            }
        }
    }
    let mut v: Vec<String> = out.into_iter().filter(|n| n.chars().count() >= 3).collect();
    v.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
    v
}

type Key = (SystemTime, u64);

/// The registry's names, parsed once per change of the file; None when it cannot be read.
fn names(path: &Path) -> Option<Vec<String>> {
    static CACHE: OnceLock<Mutex<Option<(PathBuf, Key, Vec<String>)>>> = OnceLock::new();
    let meta = std::fs::metadata(path).ok()?;
    let key = (meta.modified().ok()?, meta.len());
    let cache = CACHE.get_or_init(|| Mutex::new(None));
    let mut slot = cache.lock().unwrap_or_else(|p| p.into_inner());
    if let Some((p, k, v)) = slot.as_ref()
        && p == path
        && *k == key
    {
        return Some(v.clone());
    }
    let doc: Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    let v = names_of(&doc);
    *slot = Some((path.to_owned(), key, v.clone()));
    Some(v)
}

/// The repos a `private-repos.json` declares private, lowercased; None when it cannot be read.
pub fn private_of(doc: &Value) -> Option<Vec<String>> {
    let list = doc.get("private")?.as_array()?;
    Some(
        list.iter()
            .filter_map(Value::as_str)
            .filter(|n| n.matches('/').count() == 1)
            .map(str::to_ascii_lowercase)
            .collect(),
    )
}

fn word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

/// WORD in TEXT as a whole word, not inside a longer name, path or address: Python's
/// `(?<![\w.-])WORD(?![\w-]|\.\w)`, case-insensitive for ASCII.
pub fn whole(word: &str, text: &str) -> bool {
    if word.is_empty() || !word.is_ascii() {
        return false;
    }
    let hay = text.to_ascii_lowercase();
    let needle = word.to_ascii_lowercase();
    let mut from = 0;
    while let Some(i) = hay[from..].find(&needle) {
        let start = from + i;
        let end = start + needle.len();
        let before = hay[..start].chars().next_back();
        let mut after = hay[end..].chars();
        let next = after.next();
        let next2 = after.next();
        let left_ok = !before.is_some_and(|c| word_char(c) || c == '.' || c == '-');
        let right_ok = match next {
            None => true,
            Some(c) if word_char(c) || c == '-' => false,
            Some('.') => !next2.is_some_and(word_char),
            Some(_) => true,
        };
        if left_ok && right_ok {
            return true;
        }
        from = start + hay[start..].chars().next().map_or(1, char::len_utf8);
    }
    false
}

/// What in TEXT may not appear in a public repo, each named once.
pub fn leaks(text: &str, hosts: &[String]) -> Vec<Leak> {
    let mut found = Vec::new();
    for m in readable_link().find_iter(text) {
        let w = Leak::AgentLink(m.as_str().chars().take(80).collect());
        if !found.contains(&w) {
            found.push(w);
        }
    }
    let folded = text.to_ascii_lowercase();
    for host in hosts {
        if host.is_ascii() && !folded.contains(&host.to_ascii_lowercase()) {
            continue;
        }
        if whole(host, text) {
            let w = Leak::Host(host.clone());
            if !found.contains(&w) {
                found.push(w);
            }
        }
    }
    found
}

/// The OWNER/NAME a gh call names (`-R`, `--repo`, or an `api` path), lowercased.
pub fn repo_of(args: &[String]) -> Option<String> {
    let mut it = args.iter().enumerate();
    while let Some((i, a)) = it.next() {
        let named = if a == "-R" || a == "--repo" {
            args.get(i + 1).cloned()
        } else if let Some(v) = a.strip_prefix("--repo=") {
            Some(v.to_owned())
        } else if let Some(v) = a.strip_prefix("-R").filter(|v| !v.is_empty()) {
            Some(v.to_owned())
        } else {
            None
        };
        if let Some(r) = named {
            let r = r.trim_start_matches("https://github.com/").trim_end_matches('/');
            let parts: Vec<&str> = r.split('/').collect();
            if parts.len() == 2 && parts.iter().all(|p| !p.is_empty()) {
                return Some(r.to_ascii_lowercase());
            }
            return None;
        }
    }
    if args.first().map(String::as_str) == Some("api") {
        for a in &args[1..] {
            let p = a.trim_start_matches("https://api.github.com").trim_start_matches('/');
            if let Some(rest) = p.strip_prefix("repos/") {
                let mut parts = rest.split(['/', '?']);
                if let (Some(o), Some(n)) = (parts.next(), parts.next())
                    && !o.is_empty()
                    && !n.is_empty()
                {
                    return Some(format!("{o}/{n}").to_ascii_lowercase());
                }
            }
        }
    }
    None
}

/// The body files a call reads: `--body-file F`, `--body-file=F`, pr/issue `-F F` (`-FF`), and an
/// api field `key=@F`. `-` (stdin) is not one: gh-write gives gh no stdin.
pub fn body_files(args: &[String]) -> Vec<String> {
    let pr_or_issue = matches!(args.first().map(String::as_str), Some("pr" | "issue"));
    let mut out = Vec::new();
    for (i, a) in args.iter().enumerate() {
        let f = if a == "--body-file" || (pr_or_issue && a == "-F") {
            args.get(i + 1).cloned()
        } else if let Some(v) = a.strip_prefix("--body-file=") {
            Some(v.to_owned())
        } else if pr_or_issue && a.starts_with("-F") && a.len() > 2 {
            Some(a[2..].to_owned())
        } else if !pr_or_issue && let Some((_, v)) = a.split_once("=@") {
            Some(v.to_owned())
        } else {
            None
        };
        if let Some(f) = f.filter(|f| f != "-" && !f.is_empty()) {
            out.push(f);
        }
    }
    out
}

fn read_capped(path: &Path) -> Option<String> {
    use std::io::Read;
    let mut s = Vec::new();
    std::fs::File::open(path).ok()?.take(MAX_FILE).read_to_end(&mut s).ok()?;
    Some(String::from_utf8_lossy(&s).into_owned())
}

/// The leaks in one write, judged with HOSTS against the PRIVATE repos; empty when the call names no
/// repo or names a private one.
pub fn check_call(
    args: &[String],
    cwd: Option<&str>,
    hosts: &[String],
    private: &[String],
) -> Vec<Leak> {
    let Some(repo) = repo_of(args) else { return Vec::new() };
    if private.contains(&repo) {
        return Vec::new();
    }
    let mut text = args.join("\n");
    // An attached short flag's value (`-tTITLE`, `-bBODY`) as text of its own: inside the flag the
    // word has a letter in front of it and would not read as whole.
    for a in args {
        if a.starts_with('-') && !a.starts_with("--") && a.len() > 2 && a.is_char_boundary(2) {
            text.push('\n');
            text.push_str(&a[2..]);
        }
    }
    for f in body_files(args) {
        let p = match cwd {
            Some(c) if !Path::new(&f).is_absolute() => Path::new(c).join(&f),
            _ => PathBuf::from(&f),
        };
        if let Some(body) = read_capped(&p) {
            text.push('\n');
            text.push_str(&body);
        }
    }
    leaks(&text, hosts)
}

/// The leaks in one write, with the registry and private list this daemon's env names; empty when
/// either is unset or unreadable (the shim's Python guard is the gate then).
pub fn check(args: &[String], cwd: Option<&str>) -> Vec<Leak> {
    let (Some(reg), Some(private)) =
        (std::env::var_os(REGISTRY_ENV), std::env::var_os(PRIVATE_ENV))
    else {
        return Vec::new();
    };
    let Some(hosts) = names(Path::new(&reg)) else { return Vec::new() };
    let Some(private) = std::fs::read(&private)
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|d| private_of(&d))
    else {
        return Vec::new();
    };
    check_call(args, cwd, &hosts, &private)
}

#[cfg(test)]
#[path = "github_write_leaks_tests.rs"]
mod tests;
