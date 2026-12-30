//! The files a session's tool calls read and edited, and who else touches the same ones.
//!
//! Each `tool_call` or `tool_call_update` that names a file (its `locations`, a diff in its
//! content, `rawInput.file_path`) adds the file to the session's index (`SessionMeta::
//! touched_files`, `hub/touched.rs`): its repository, its path there, whether it was edited and
//! when. A file is keyed by repository and path in it, not by its path on disk, so two worktrees
//! of one repository, or two clones of it on two machines, name it the same way: the repository
//! is its `origin` remote (`github.com/OWNER/REPO`), else its common git directory.
//!
//! [`Query`] and [`rank`] answer "who else is working on these files": given files, a topic, a
//! branch or a worktree, the other sessions that touch them, best first. Everything here is pure
//! but the repository lookup ([`repo_of`]), which reads a few small git files and caches them.
//! Leo, 2026-11-05: "I feel like ACP mugs can maybe reveal that, like CMUX next can maybe do
//! that, like for other agents, other harnesses as well."

use cmux_tui_util::sort::SliceSortErased as _;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};

/// A session keeps at most this many files: the oldest go first.
pub const MAX_FILES: usize = 300;
/// How far back "recent" reaches when a query names no window: a day.
pub const DEFAULT_SINCE_MS: u64 = 24 * 60 * 60 * 1000;
/// The most files one answer row lists; `filesInCommon` counts them all.
const MAX_ROW_FILES: usize = 20;

/// One file a session touched.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TouchedFile {
    /// The repository ([`Repo::id`]); empty outside one, where `path` is absolute.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub repo: String,
    /// The path in the repository, `/`-separated.
    pub path: String,
    /// A tool call edited it (an edit, a write, a delete, a move); else it was only read.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub edited: bool,
    /// When it was last touched, Unix ms. A file a query names (`{repo, path}`) has none.
    #[serde(default)]
    pub at: u64,
    /// When it was last edited, Unix ms: a later read moves `at` on, not this. An index kept
    /// before this field has none, and its `at` stands in.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub edited_at: u64,
}

fn is_zero(n: &u64) -> bool {
    *n == 0
}

impl TouchedFile {
    fn key(&self) -> (&str, &str) {
        (&self.repo, &self.path)
    }

    /// It was edited at or after `since`, Unix ms.
    pub fn edited_since(&self, since: u64) -> bool {
        self.edited && (if self.edited_at == 0 { self.at } else { self.edited_at }) >= since
    }
}

/// A repository a file is in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Repo {
    /// The same on every machine for one GitHub repository: its `origin` remote without scheme,
    /// user and `.git` (`github.com/manaflow-ai/cmux`); else its common git directory.
    pub id: String,
    /// The worktree's top folder.
    pub root: PathBuf,
    /// The branch `origin/HEAD` names (the repository's default), when the clone has it.
    pub default_branch: Option<String>,
}

/// The repositories found so far, by worktree top folder (they never move under a live session).
static REPOS: LazyLock<Mutex<HashMap<PathBuf, Option<Repo>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// The repository `path` (absolute) is in, or `None` outside one. Read from git's own files,
/// never a git process (`git_state.rs`), and cached by worktree.
pub fn repo_of(path: &Path) -> Option<Repo> {
    let top = path.ancestors().find(|folder| folder.join(".git").exists())?;
    if let Some(known) = REPOS.lock().unwrap_or_else(|e| e.into_inner()).get(top) {
        return known.clone();
    }
    let repo = read_repo(top);
    let mut repos = REPOS.lock().unwrap_or_else(|e| e.into_inner());
    // A bound, not an LRU: a daemon sees a few hundred worktrees at most.
    if repos.len() > 4096 {
        repos.clear();
    }
    repos.insert(top.to_path_buf(), repo.clone());
    repo
}

fn read_repo(top: &Path) -> Option<Repo> {
    let dot_git = top.join(".git");
    let common = if dot_git.is_dir() {
        dot_git
    } else {
        let text = small_file(&dot_git)?;
        let git_dir = top.join(text.strip_prefix("gitdir:")?.trim());
        match small_file(&git_dir.join("commondir")) {
            Some(common) => git_dir.join(common.trim()),
            None => git_dir,
        }
    };
    let common = std::fs::canonicalize(&common).unwrap_or(common);
    let id = std::fs::read_to_string(common.join("config"))
        .ok()
        .and_then(|config| origin_url(&config))
        .and_then(|url| remote_id(&url))
        .unwrap_or_else(|| common.to_string_lossy().into_owned());
    let default_branch = small_file(&common.join("refs/remotes/origin/HEAD"))
        .and_then(|head| head.trim().strip_prefix("ref: refs/remotes/origin/").map(str::to_owned));
    Some(Repo { id, root: top.to_path_buf(), default_branch })
}

fn small_file(path: &Path) -> Option<String> {
    use std::io::Read;
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    if len > 4096 {
        return None;
    }
    let mut out = String::with_capacity(usize::try_from(len).unwrap_or(0));
    file.read_to_string(&mut out).ok()?;
    Some(out)
}

/// True when `line` (trimmed, starting with `[`) equals `[remote"origin"]` with spaces stripped.
fn is_remote_origin_header(line: &str) -> bool {
    const TARGET: &[u8] = b"[remote\"origin\"]";
    let mut t = 0usize;
    for &b in line.as_bytes() {
        if b == b' ' {
            continue;
        }
        if TARGET.get(t) != Some(&b) {
            return false;
        }
        t = t.saturating_add(1);
    }
    t == TARGET.len()
}

/// The `url` of `[remote "origin"]` in a git config.
fn origin_url(config: &str) -> Option<String> {
    let mut in_origin = false;
    for line in config.lines().map(str::trim) {
        if line.starts_with('[') {
            in_origin = is_remote_origin_header(line);
        } else if in_origin
            && let Some((key, value)) = line.split_once('=')
            && key.trim() == "url"
        {
            return Some(value.trim().to_owned());
        }
    }
    None
}

/// Normalizes `head` (optional prefix before `/`) + `tail`, replacing `:/` with `/` and
/// lowercasing in a single allocation for ASCII remotes, while preserving whole-string Unicode
/// casefolding (e.g. Greek final sigma) for non-ASCII remotes.
fn normalize_remote_parts(head: Option<&str>, tail: &str) -> String {
    let cap = head.map_or(0, |h| h.len().saturating_add(1)).saturating_add(tail.len());
    let mut out = String::with_capacity(cap);
    let is_ascii = head.is_none_or(str::is_ascii) && tail.is_ascii();
    let push_part = |s: &str, out: &mut String| {
        let mut rest = s;
        while let Some(pos) = rest.find(":/") {
            if let Some(before) = rest.get(..pos) {
                if is_ascii {
                    for &b in before.as_bytes() {
                        out.push(b.to_ascii_lowercase() as char);
                    }
                } else {
                    out.push_str(before);
                }
            }
            out.push('/');
            rest = rest.get(pos.saturating_add(2)..).unwrap_or_default();
        }
        if is_ascii {
            for &b in rest.as_bytes() {
                out.push(b.to_ascii_lowercase() as char);
            }
        } else {
            out.push_str(rest);
        }
    };
    if let Some(h) = head {
        push_part(h, &mut out);
        out.push('/');
    }
    push_part(tail, &mut out);
    if is_ascii { out } else { out.to_lowercase() }
}

/// `https://github.com/o/r.git`, `git@github.com:o/r`, `ssh://git@github.com/o/r` all become
/// `github.com/o/r`, lowercased; a local path stays as it is.
pub fn remote_id(url: &str) -> Option<String> {
    let url = url.trim();
    if url.is_empty() {
        return None;
    }
    if let Some((_, rest)) = url.split_once("://") {
        let rest = rest.rsplit_once('@').map_or(rest, |(_, r)| r);
        let rest = rest.trim_end_matches('/').trim_end_matches(".git");
        return Some(normalize_remote_parts(None, rest));
    }
    // scp-like `user@host:path`, not a Windows drive or a local path.
    let Some((host, path)) = url.split_once(':') else {
        return Some(url.to_owned());
    };
    if host.contains('/') || host.len() <= 1 {
        return Some(url.to_owned());
    }
    if let Some((_, after_at)) = path.rsplit_once('@') {
        let rest = after_at.trim_end_matches('/').trim_end_matches(".git");
        return Some(normalize_remote_parts(None, rest));
    }
    let host = host.rsplit_once('@').map_or(host, |(_, h)| h);
    let path_trimmed = path.trim_end_matches('/');
    if path_trimmed.is_empty() {
        let host = host.trim_end_matches('/').trim_end_matches(".git");
        return Some(normalize_remote_parts(None, host));
    }
    let path_norm = path_trimmed.trim_end_matches(".git");
    Some(normalize_remote_parts(Some(host), path_norm))
}

/// The file `abs` (absolute, canonical) as the index keys it: its repository and path there.
pub fn key_of(abs: &str) -> (String, String) {
    let path = Path::new(abs);
    match repo_of(path) {
        Some(repo) => match path.strip_prefix(&repo.root) {
            Ok(rel) => (repo.id, rel.to_string_lossy().replace('\\', "/")),
            Err(_) => (String::new(), abs.to_owned()),
        },
        None => (String::new(), abs.to_owned()),
    }
}

/// The files a tool update names, as written (the canonical form beside each when the hub has
/// added it), and whether the call edits them: `Some(true)` for an edit, delete or move or a
/// call carrying a diff, `Some(false)` for a read or search, `None` when the update says neither
/// (a later update of a call keeps what its first said).
pub fn paths_of(update: &Value) -> (Vec<String>, Option<bool>) {
    let mut out: Vec<String> = vec![];
    let mut add = |v: &Value| {
        let canon = v.pointer("/_meta/acpmux/canonicalPath").and_then(Value::as_str);
        if let Some(p) = canon.or_else(|| v.get("path").and_then(Value::as_str))
            && !p.is_empty()
            && !out.iter().any(|o| o == p)
        {
            out.push(p.to_owned());
        }
    };
    for location in update.get("locations").and_then(Value::as_array).into_iter().flatten() {
        add(location);
    }
    let mut diff = false;
    for block in update.get("content").and_then(Value::as_array).into_iter().flatten() {
        if block.get("type").and_then(Value::as_str) == Some("diff") {
            diff = true;
            add(block);
        }
    }
    if let Some(input) = update.get("rawInput") {
        for key in ["file_path", "filePath", "notebook_path"] {
            if let Some(p) = input.get(key).and_then(Value::as_str) {
                let canon = update.pointer("/_meta/acpmux/canonicalPath").and_then(Value::as_str);
                add(&json!({"path": canon.filter(|_| key == "file_path").unwrap_or(p)}));
            }
        }
    }
    let edited = match update.get("kind").and_then(Value::as_str) {
        Some("edit" | "delete" | "move") => Some(true),
        _ if diff => Some(true),
        Some("read" | "search") => Some(false),
        Some(_) if !out.is_empty() => Some(false),
        _ => None,
    };
    (out, edited)
}

/// Adds `file` to `files`, or moves its time on (an edit stays an edit, at the time it was made). Past [`MAX_FILES`] the
/// least recently touched goes.
pub fn merge(files: &mut Vec<TouchedFile>, file: TouchedFile) {
    let edited_at = if file.edited { file.edited_at.max(file.at) } else { 0 };
    if let Some(old) = files.iter_mut().find(|f| f.key() == file.key()) {
        // An edit kept before `edited_at` existed was made at its `at`: pin it there before a
        // read moves `at` on.
        if old.edited && old.edited_at == 0 {
            old.edited_at = old.at;
        }
        old.at = old.at.max(file.at);
        old.edited |= file.edited;
        old.edited_at = old.edited_at.max(edited_at);
        return;
    }
    files.push(TouchedFile { edited_at, ..file });
    if files.len() > MAX_FILES
        && let Some((oldest, _)) = files.iter().enumerate().min_by_key(|(_, f)| f.at)
    {
        files.swap_remove(oldest);
    }
}

/// What a who-else question asks about. Any of its parts makes a match.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Query {
    /// Files, keyed as the index keys them (`repo`, `path`; `edited` and `at` unused).
    #[serde(default)]
    pub files: Vec<TouchedFile>,
    /// The asker's repository and branch: another clone on the same branch matches.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// The asker's worktree top folder on this machine: another session in it matches.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree: Option<String>,
    /// Words a session's name, title or last prompt must share.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub topic: Option<String>,
    /// Only files touched and sessions active since this Unix ms count.
    #[serde(default)]
    pub since: u64,
    /// The asker's session and the root of its tree: neither it nor its own sub-sessions are
    /// "someone else".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exclude_root: Option<String>,
}

/// One session a who-else question looks at.
#[derive(Debug, Clone, Default)]
pub struct Candidate {
    pub session_id: String,
    pub root: String,
    pub name: String,
    pub title: Option<String>,
    pub last_prompt: Option<String>,
    pub harness: String,
    pub status: String,
    pub cwd: String,
    pub repo: Option<String>,
    pub worktree: Option<String>,
    pub branch: Option<String>,
    pub default_branch: Option<String>,
    pub pull_requests: Vec<String>,
    pub updated_at: u64,
    pub files: Vec<TouchedFile>,
    /// The session that answers for this one (its `session.reply_to` tag), when it is not itself.
    pub reply_to: Option<String>,
}

/// Words that say nothing about a topic.
const STOPWORDS: &[&str] = &[
    "about", "after", "also", "from", "have", "into", "just", "like", "make", "more", "only",
    "other", "same", "should", "that", "their", "them", "then", "there", "these", "this", "what",
    "when", "where", "which", "with", "work", "working", "would", "your", "else", "files", "file",
];

/// Lowercases an ASCII token into `buf` (up to `buf.len()` bytes) with zero heap allocation.
#[inline]
fn ascii_lower_stack<'a>(token: &str, buf: &'a mut [u8]) -> Option<&'a str> {
    let bytes = token.as_bytes();
    if bytes.len() > buf.len() || !bytes.is_ascii() {
        return None;
    }
    let dst = buf.get_mut(..bytes.len())?;
    for (d, &s) in dst.iter_mut().zip(bytes) {
        *d = s.to_ascii_lowercase();
    }
    std::str::from_utf8(dst).ok()
}

/// Matches significant topic words from `raw_topic` against candidate text `parts` in sorted
/// order with zero `BTreeSet`/per-word `String` heap allocations on the common ASCII path.
fn match_topic_words(raw_topic: &str, parts: [Option<&str>; 3]) -> Vec<String> {
    // Fast path for ASCII topics (99.9%+): store all lowercased topic words in one flat buffer
    // with `(start, end)` ranges, sorted & deduped, and track hits in a `u64` bitmask.
    if raw_topic.is_ascii() {
        let mut flat = String::with_capacity(raw_topic.len());
        let mut spans: Vec<(usize, usize)> = Vec::new();
        for word in raw_topic.split(|c: char| !c.is_ascii_alphanumeric()) {
            if word.len() < 4 {
                continue;
            }
            let start = flat.len();
            for &b in word.as_bytes() {
                flat.push(b.to_ascii_lowercase() as char);
            }
            let end = flat.len();
            if let Some(lower) = flat.get(start..end)
                && !STOPWORDS.contains(&lower)
            {
                spans.push((start, end));
            } else {
                flat.truncate(start);
            }
        }
        if spans.is_empty() {
            return vec![];
        }
        spans.sort_unstable_by(|a, b| flat.get(a.0..a.1).cmp(&flat.get(b.0..b.1)));
        spans.dedup_by(|a, b| flat.get(a.0..a.1) == flat.get(b.0..b.1));
        if spans.len() <= 64 {
            let want_len = spans.len();
            let mut hit_mask = 0u64;
            let all_mask =
                if want_len == 64 { u64::MAX } else { (1u64 << want_len).wrapping_sub(1) };
            let mut stack = [0u8; 64];
            for part in parts.into_iter().flatten() {
                for word in part.split(|ch: char| !ch.is_alphanumeric()) {
                    if word.len() < 4 {
                        continue;
                    }
                    let Some(lower) = ascii_lower_stack(word, &mut stack) else {
                        let owned = word.to_lowercase();
                        if let Ok(idx) = spans.binary_search_by(|&(s, e)| {
                            flat.get(s..e).unwrap_or_default().cmp(owned.as_str())
                        }) {
                            hit_mask |= 1u64 << idx;
                            if hit_mask == all_mask {
                                break;
                            }
                        }
                        continue;
                    };
                    if let Ok(idx) = spans
                        .binary_search_by(|&(s, e)| flat.get(s..e).unwrap_or_default().cmp(lower))
                    {
                        hit_mask |= 1u64 << idx;
                        if hit_mask == all_mask {
                            break;
                        }
                    }
                }
                if hit_mask == all_mask {
                    break;
                }
            }
            let hits = usize::try_from(hit_mask.count_ones()).unwrap_or(0);
            let enough = hits >= 2.min(want_len) && hits.saturating_mul(2) >= want_len;
            if !enough {
                return vec![];
            }
            let mut out = Vec::with_capacity(hits);
            for (idx, &(s, e)) in spans.iter().enumerate() {
                if (hit_mask & (1u64 << idx)) != 0
                    && let Some(word) = flat.get(s..e)
                {
                    out.push(word.to_owned());
                }
            }
            return out;
        }
    }

    let want = topic_words(raw_topic);
    if want.is_empty() {
        return vec![];
    }
    let mut matched: BTreeSet<&str> = BTreeSet::new();
    let mut stack = [0u8; 64];
    for part in parts.into_iter().flatten() {
        for word in part.split(|ch: char| !ch.is_alphanumeric()) {
            if word.len() < 4 {
                continue;
            }
            if let Some(lower) = ascii_lower_stack(word, &mut stack) {
                if let Some(hit) = want.get(lower) {
                    matched.insert(hit.as_str());
                    if matched.len() == want.len() {
                        break;
                    }
                }
            } else {
                let lower = word.to_lowercase();
                if let Some(hit) = want.get(lower.as_str()) {
                    matched.insert(hit.as_str());
                    if matched.len() == want.len() {
                        break;
                    }
                }
            }
        }
        if matched.len() == want.len() {
            break;
        }
    }
    let enough =
        matched.len() >= 2.min(want.len()) && matched.len().saturating_mul(2) >= want.len();
    if enough { matched.into_iter().map(str::to_owned).collect() } else { vec![] }
}

/// A topic's significant words: lowercase, four letters or more, no stopwords, once each.
pub fn topic_words(text: &str) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    let mut stack = [0u8; 64];
    for word in text.split(|c: char| !c.is_alphanumeric()) {
        if word.len() < 4 {
            continue;
        }
        if let Some(lower) = ascii_lower_stack(word, &mut stack) {
            if !STOPWORDS.contains(&lower) && !out.contains(lower) {
                out.insert(lower.to_owned());
            }
            continue;
        }
        let lower = word.to_lowercase();
        if lower.chars().count() >= 4 && !STOPWORDS.contains(&lower.as_str()) {
            out.insert(lower);
        }
    }
    out
}

/// Branches every clone has: sitting on one is not working on the same thing.
fn shared_branch(branch: &str, default_branch: Option<&str>) -> bool {
    matches!(branch, "main" | "master") || Some(branch) == default_branch
}

/// How `c` matches `q`, as an answer row, or `None` when it does not. `host` is the machine the
/// row is on (`None` for this one).
pub fn row(q: &Query, c: &Candidate, now: u64) -> Option<Value> {
    if q.exclude_root.as_deref().is_some_and(|r| r == c.root || r == c.session_id) {
        return None;
    }
    let active = c.updated_at.max(c.files.iter().map(|f| f.at).max().unwrap_or(0));
    let live = matches!(c.status.as_str(), "running" | "waiting" | "ready" | "idle");
    if active < q.since && !matches!(c.status.as_str(), "running" | "waiting") {
        return None;
    }
    let mut common: Vec<&TouchedFile> = if q.files.len() > 32 && c.files.len() > 16 {
        let wanted: rustc_hash::FxHashSet<(&str, &str)> =
            q.files.iter().map(TouchedFile::key).collect();
        c.files.iter().filter(|f| f.at >= q.since && wanted.contains(&f.key())).collect()
    } else {
        c.files
            .iter()
            .filter(|f| f.at >= q.since && q.files.iter().any(|w| w.key() == f.key()))
            .collect()
    };
    let edit = |f: &TouchedFile| f.edited_since(q.since);
    common.sort_by_erased(|a, b| edit(b).cmp(&edit(a)).then(b.at.cmp(&a.at)));
    let same_worktree = q.worktree.is_some() && q.worktree == c.worktree;
    let same_branch = !same_worktree
        && q.repo.is_some()
        && q.repo == c.repo
        && q.branch.as_deref().is_some_and(|b| {
            c.branch.as_deref() == Some(b) && !shared_branch(b, c.default_branch.as_deref())
        });
    let topic: Vec<String> = match q.topic.as_deref() {
        Some(raw_topic) if !raw_topic.is_empty() => match_topic_words(
            raw_topic,
            [Some(c.name.as_str()), c.title.as_deref(), c.last_prompt.as_deref()],
        ),
        _ => vec![],
    };
    if common.is_empty() && !same_worktree && !same_branch && topic.is_empty() {
        return None;
    }
    let edited = common.iter().filter(|f| edit(f)).count();
    // Edits in common first, then reads, then the same place, then topic words (`rank`).
    let score = edited
        .saturating_mul(100)
        .saturating_add(common.len().saturating_sub(edited).saturating_mul(10))
        .saturating_add(usize::from(same_worktree).saturating_mul(50))
        .saturating_add(usize::from(same_branch).saturating_mul(50))
        .saturating_add(topic.len().saturating_mul(5));
    let files: Vec<Value> = common
        .iter()
        .take(MAX_ROW_FILES)
        .map(|f| json!({"repo": f.repo, "path": f.path, "edited": edit(f), "at": f.at}))
        .collect();
    Some(json!({
        "sessionId": c.session_id,
        "name": c.name,
        "title": c.title,
        "harness": c.harness,
        "replyTo": c.reply_to,
        "status": c.status,
        "live": live,
        "cwd": c.cwd,
        "branch": c.branch,
        "pullRequests": c.pull_requests,
        "lastActiveAt": active,
        "agoMs": now.saturating_sub(active),
        "filesInCommon": common.len(),
        "editedInCommon": edited,
        "files": files,
        "sameWorktree": same_worktree,
        "sameBranch": same_branch,
        "topicWords": topic,
        "score": score,
    }))
}

/// Answer rows best first: edits in common, then reads, then the same worktree or branch, then
/// topic words, each level ahead of any count of the next (eleven reads never beat one edit);
/// then the most recently active. Read from each row's own counts, not its `score`, so a peer's
/// row ranks the same whatever version of the score its daemon sends.
pub fn rank(rows: &mut [Value]) {
    let n = |r: &Value, k: &str| r.get(k).and_then(Value::as_u64).unwrap_or(0);
    let yes = |r: &Value, k: &str| u64::from(r.get(k).and_then(Value::as_bool).unwrap_or(false));
    let key = |r: &Value| {
        let edited = n(r, "editedInCommon");
        let topic = r.get("topicWords").and_then(Value::as_array).map_or(0, Vec::len);
        std::cmp::Reverse((
            edited,
            n(r, "filesInCommon").saturating_sub(edited),
            yes(r, "sameWorktree").saturating_add(yes(r, "sameBranch")),
            topic,
            n(r, "lastActiveAt"),
        ))
    };
    rows.sort_by_cached_key(key);
}

/// The one-line text of an answer row: `lane-x (codex on my-vm, lane/x, #123): edited
/// src/a.rs, read src/b.rs; 12m ago`.
pub fn row_line(r: &Value) -> String {
    let s = |k: &str| r.get(k).and_then(Value::as_str).unwrap_or("");
    let mut about = vec![if s("host").is_empty() {
        s("harness").to_owned()
    } else {
        format!("{} on {}", s("harness"), s("host"))
    }];
    if !s("branch").is_empty() {
        about.push(s("branch").to_owned());
    }
    for pr in r.get("pullRequests").and_then(Value::as_array).into_iter().flatten() {
        if let Some(n) = pr.as_str().and_then(|u| u.rsplit('/').next()) {
            about.push(format!("#{n}"));
        }
    }
    let mut what = vec![];
    let files: Vec<&Value> =
        r.get("files").and_then(Value::as_array).into_iter().flatten().collect();
    let shown = |edited: bool| -> Vec<String> {
        files
            .iter()
            .filter(|f| f.get("edited").and_then(Value::as_bool) == Some(edited))
            .take(3)
            .filter_map(|f| f.get("path").and_then(Value::as_str).map(str::to_owned))
            .collect()
    };
    let edited = shown(true);
    let read = shown(false);
    let total = usize::try_from(r.get("filesInCommon").and_then(Value::as_u64).unwrap_or(0))
        .unwrap_or(usize::MAX);
    if !edited.is_empty() {
        what.push(format!("edited {}", edited.join(", ")));
    }
    if !read.is_empty() {
        what.push(format!("read {}", read.join(", ")));
    }
    let shown_count = edited.len().saturating_add(read.len());
    if total > shown_count {
        what.push(format!("+{} more", total.saturating_sub(shown_count)));
    }
    if r.get("sameWorktree").and_then(Value::as_bool) == Some(true) {
        what.push("in this worktree".to_owned());
    }
    if r.get("sameBranch").and_then(Value::as_bool) == Some(true) {
        what.push("on this branch".to_owned());
    }
    // A topic match says what the session works on, never the matched words (Leo, 2026-11-21, on
    // "topic: above, background, message, rows, summary, tasks, wait": "we cannot afford to have
    // this kind of formatting").
    if r.get("topicWords").and_then(Value::as_array).is_some_and(|w| !w.is_empty()) {
        let title = s("title").trim();
        what.push(if title.is_empty() {
            "working on something similar".to_owned()
        } else {
            format!("working on \"{title}\"")
        });
    }
    let ago = r.get("agoMs").and_then(Value::as_u64).unwrap_or(0);
    let name = match s("replyTo") {
        "" => s("name").to_owned(),
        answerer => format!("{} → {answerer}", s("name")),
    };
    format!("{name} ({}): {}; {}", about.join(", "), what.join("; "), ago_text(ago))
}

/// `now`, `12m ago`, `3h ago`, `2d ago`.
pub fn ago_text(ms: u64) -> String {
    let m = ms / 60_000;
    match m {
        0 => "now".to_owned(),
        1..=59 => format!("{m}m ago"),
        60..=2879 => format!("{}h ago", m / 60),
        _ => format!("{}d ago", m / 1440),
    }
}

#[cfg(test)]
#[path = "touched_files_tests.rs"]
mod tests;
