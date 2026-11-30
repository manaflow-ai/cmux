//! Which content write a `gh ARGS` call is, and whether the one gh ran made anything: the Rust
//! home of leo-workspace `tools/gh_quota.py`'s `content_kind` and `empty_write`, so the PATH
//! shim (`tools/gh-quota-shim`) asks `acpmux gh-content` (`cli/gh_content.rs`) instead of
//! starting a Python interpreter for each (gh_quota removal series).
//!
//! - [`content_kind`]: the content gate's class of a landing write (`pr-create`, `receipt`,
//!   `merge`, `status`, `comment`, or `census` for a `PUT repos/O/R/contents/...`), or None for
//!   anything else (a read, a write that is not a landing one).
//! - [`empty_write`]: why a content write gh ran and exited 0 for made nothing (GitHub's answer
//!   under its secondary content limit is a null object and exit 0), or None when it made
//!   something or it cannot tell.
//!
//! Both are pure, read no state and start nothing, beyond an `--input FILE` whose GraphQL
//! document is read as gh would read it. A word-for-word port: gh_quota.py's own tests'
//! cases are in `github_content_tests.rs`.

use regex::Regex;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

/// gh's long flags that take a value (gh_quota.py VALUE_LONG). Any other is a switch.
const VALUE_LONG: [&str; 41] = [
    "--method",
    "--repo",
    "--field",
    "--raw-field",
    "--input",
    "--jq",
    "--template",
    "--header",
    "--hostname",
    "--cache",
    "--preview",
    "--json",
    "--limit",
    "--search",
    "--state",
    "--title",
    "--body",
    "--body-file",
    "--base",
    "--head",
    "--label",
    "--assignee",
    "--author",
    "--branch",
    "--workflow",
    "--event",
    "--user",
    "--commit",
    "--status",
    "--job",
    "--attempt",
    "--interval",
    "--subject",
    "--match-head-commit",
    "--needs-newer-base",
    "--author-email",
    "--reviewer",
    "--milestone",
    "--project",
    "--add-label",
    "--remove-label",
];
/// gh's short flags that take a value (VALUE_SHORT).
const VALUE_SHORT: &str = "XRFfHqtpLSsbBaj";
/// `gh pr merge`'s own: -s/-m/-r/-d are switches there (MERGE_VALUE_SHORT).
const MERGE_VALUE_SHORT: &str = "tbFAR";
/// The flags that make `gh api` send a POST with no -X (INPUT_FLAGS).
const INPUT_FLAGS: [&str; 5] = ["--field", "--raw-field", "--input", "-F", "-f"];
/// Landing commands (LANDING_COMMANDS).
const LANDING_PR: [&str; 7] =
    ["create", "ready", "merge", "comment", "review", "review-post", "update-branch"];
const LANDING_ISSUE: [&str; 2] = ["create", "comment"];
/// GraphQL mutations that are landing writes (LANDING_MUTATIONS).
const LANDING_MUTATIONS: [&str; 11] = [
    "addComment",
    "createPullRequest",
    "mergePullRequest",
    "updatePullRequestBranch",
    "enablePullRequestAutoMerge",
    "enqueuePullRequest",
    "addPullRequestReview",
    "submitPullRequestReview",
    "addPullRequestReviewComment",
    "addPullRequestReviewThread",
    "createIssue",
];
/// The receipt mutations content_kind names (a review, a comment).
const GRAPHQL_RECEIPTS: [&str; 5] = [
    "addPullRequestReview",
    "submitPullRequestReview",
    "addComment",
    "addPullRequestReviewComment",
    "addPullRequestReviewThread",
];
/// GraphQL writes that merge a PR now or later (GRAPHQL_MERGE_WRITES).
const GRAPHQL_MERGE_WRITES: [&str; 4] = [
    "mergePullRequest",
    "updatePullRequestBranch",
    "enablePullRequestAutoMerge",
    "enqueuePullRequest",
];

/// A constant pattern; one that does not compile matches nothing (no panic: the crash ratchet),
/// and `every_pattern_compiles` fails the tests instead.
pub(crate) struct Re(Option<Regex>);

impl Re {
    fn is_match(&self, haystack: &str) -> bool {
        self.0.as_ref().is_some_and(|r| r.is_match(haystack))
    }
    fn replace<'h>(&self, haystack: &'h str, with: &str) -> std::borrow::Cow<'h, str> {
        match &self.0 {
            Some(r) => r.replace(haystack, with),
            None => std::borrow::Cow::Borrowed(haystack),
        }
    }
    fn replace_all<'h>(&self, haystack: &'h str, with: &str) -> std::borrow::Cow<'h, str> {
        match &self.0 {
            Some(r) => r.replace_all(haystack, with),
            None => std::borrow::Cow::Borrowed(haystack),
        }
    }
    fn captures_iter<'h>(&self, haystack: &'h str) -> impl Iterator<Item = regex::Captures<'h>> {
        self.0.iter().flat_map(move |r| r.captures_iter(haystack))
    }
}

fn re(pattern: &str) -> Re {
    Re(Regex::new(pattern).ok())
}

/// Every pattern this module matches with, for `every_pattern_compiles`.
#[cfg(test)]
pub(crate) fn patterns() -> Vec<&'static Re> {
    let mut all = vec![
        &*API_HOST,
        &*GRAPHQL_HOST,
        &*SLASHES,
        &*CONTENTS,
        &*PULLS,
        &*RECEIPT_PATH,
        &*STATUS_PATH,
        &*MERGE_PATH,
        &*ISSUE_PATH,
        &*MUTATION,
        &*MUTATION_FIELD,
        &*MADE_URL,
    ];
    all.extend(LANDING_API.iter().map(|(_, r)| r));
    all
}

#[cfg(test)]
impl Re {
    pub(crate) fn compiled(&self) -> bool {
        self.0.is_some()
    }
}

static API_HOST: LazyLock<Re> = LazyLock::new(|| re(r"^https?://[^/]+/(api/v3/)?"));
static GRAPHQL_HOST: LazyLock<Re> = LazyLock::new(|| re(r"^https?://[^/]+/(api/)?(v3/)?"));
static SLASHES: LazyLock<Re> = LazyLock::new(|| re(r"/+"));
/// (method, path) pairs of the landing REST writes (LANDING_API).
static LANDING_API: LazyLock<[(&str, Re); 5]> = LazyLock::new(|| {
    [
        ("POST", re(r"^repos/[^/]+/[^/]+/(pulls|issues)$")),
        ("POST", re(r"^repos/[^/]+/[^/]+/issues/\d+/comments$")),
        ("POST", re(r"^repos/[^/]+/[^/]+/pulls/\d+/(reviews|comments)(/\d+/(events|replies))?$")),
        ("POST", re(r"^repos/[^/]+/[^/]+/statuses/[0-9a-fA-F]{7,40}$")),
        ("PUT", re(r"^repos/[^/]+/[^/]+/pulls/\d+/(merge|update-branch)$")),
    ]
});
static CONTENTS: LazyLock<Re> = LazyLock::new(|| re(r"^repos/[^/]+/[^/]+/contents(?:/.*)?$"));
static PULLS: LazyLock<Re> = LazyLock::new(|| re(r"^repos/[^/]+/[^/]+/pulls$"));
static RECEIPT_PATH: LazyLock<Re> =
    LazyLock::new(|| re(r"^repos/[^/]+/[^/]+/pulls/\d+/(reviews|comments)(/.*)?$"));
static STATUS_PATH: LazyLock<Re> =
    LazyLock::new(|| re(r"^repos/[^/]+/[^/]+/statuses/[0-9a-fA-F]{7,40}$"));
static MERGE_PATH: LazyLock<Re> =
    LazyLock::new(|| re(r"^repos/[^/]+/[^/]+/pulls/\d+/(merge|update-branch)$"));
static ISSUE_PATH: LazyLock<Re> =
    LazyLock::new(|| re(r"^repos/[^/]+/[^/]+/issues(?:/\d+/comments)?$"));
static MUTATION: LazyLock<Re> = LazyLock::new(|| re(r"\bmutation\b"));
static MUTATION_FIELD: LazyLock<Re> = LazyLock::new(|| re(r"\b([a-z]\w*)\s*\(\s*input\s*:"));
static MADE_URL: LazyLock<Re> = LazyLock::new(|| re(r"https://\S+/(issues|pull)/\d+"));

/// One gh call as gh_quota.py's `parse` reads it, as far as these two need.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Call {
    /// The positional words, query strings cut.
    pub words: Vec<String>,
    /// (flag, value): long flags as `--name`, short ones as `-x`; a switch has no value.
    pub flags: Vec<(String, Option<String>)>,
    pub method: String,
    /// `gh api`'s path, without its host or query, slashes collapsed.
    pub path: String,
    /// The GraphQL document an inline `query=` field or an `--input FILE` carries.
    pub graphql_query: String,
}

impl Call {
    fn head_is(&self, want: &[&str]) -> bool {
        self.words.len() >= want.len() && self.words.iter().zip(want).all(|(w, x)| w == x)
    }

    fn word(&self, i: usize) -> Option<&str> {
        self.words.get(i).map(String::as_str)
    }

    fn has_flag(&self, names: &[&str]) -> bool {
        self.flags.iter().any(|(f, _)| names.contains(&f.as_str()))
    }
}

fn cut_query(word: &str) -> String {
    word.split('?').next().unwrap_or(word).to_owned()
}

/// gh's words read as gh_quota.py's `parse` reads them. `cwd` is where a relative `--input`
/// file is read from (None: this process's own directory).
pub fn parse(args: &[String], cwd: Option<&Path>) -> Call {
    let mut call = Call::default();
    let mut rest = args.iter();
    while let Some(arg) = rest.next() {
        if arg == "--" {
            call.words.extend(rest.by_ref().map(|a| cut_query(a)));
            break;
        }
        if arg.starts_with("--") {
            let (name, value) = match arg.split_once('=') {
                Some((name, value)) => (name.to_owned(), Some(value.to_owned())),
                None if VALUE_LONG.contains(&arg.as_str()) => {
                    (arg.clone(), Some(rest.next().cloned().unwrap_or_default()))
                }
                None => (arg.clone(), None),
            };
            call.flags.push((name, value));
        } else if arg.len() > 1 && arg.starts_with('-') {
            // A group of short flags: -iXPOST is -i -X POST; a value flag takes the rest of the
            // group (`=` after it is gh's own spelling) or the next word.
            let value_short =
                if call.head_is(&["pr", "merge"]) { MERGE_VALUE_SHORT } else { VALUE_SHORT };
            for (at, ch) in arg.char_indices().skip(1) {
                if value_short.contains(ch) {
                    let tail = arg.get(at + ch.len_utf8()..).unwrap_or("");
                    let value = if tail.is_empty() {
                        rest.next().cloned().unwrap_or_default()
                    } else {
                        tail.strip_prefix('=').unwrap_or(tail).to_owned()
                    };
                    call.flags.push((format!("-{ch}"), Some(value)));
                    break;
                }
                call.flags.push((format!("-{ch}"), None));
            }
        } else {
            call.words.push(cut_query(arg));
        }
    }
    let last = |names: &[&str]| {
        call.flags
            .iter()
            .rev()
            .filter(|(f, _)| names.contains(&f.as_str()))
            .find_map(|(_, v)| v.clone().filter(|v| !v.is_empty()))
    };
    call.method = match last(&["-X", "--method"]) {
        Some(m) => m.to_uppercase(),
        None if call.has_flag(&INPUT_FLAGS) => "POST".to_owned(),
        None => "GET".to_owned(),
    };
    let input = last(&["--input"]);
    call.graphql_query = call
        .flags
        .iter()
        .filter(|(f, _)| ["-f", "-F", "--field", "--raw-field"].contains(&f.as_str()))
        .find_map(|(_, v)| v.as_deref().and_then(|v| v.strip_prefix("query=")).map(str::to_owned))
        .unwrap_or_default();
    let target = if call.word(0) == Some("api") { call.word(1).map(str::to_owned) } else { None };
    if let Some(target) = target {
        if call.graphql_query.is_empty()
            && GRAPHQL_HOST.replace(&target, "").trim_matches('/') == "graphql"
        {
            call.graphql_query = input.as_deref().map(|f| input_query(f, cwd)).unwrap_or_default();
        }
        let path = API_HOST.replace(&target, "");
        call.path = SLASHES.replace_all(&path, "/").trim_matches('/').to_owned();
    }
    call
}

/// The GraphQL query an `--input FILE` document carries (never stdin, `-`), or "" when there
/// is none or it cannot be read (gh_quota.py `input_query`).
fn input_query(src: &str, cwd: Option<&Path>) -> String {
    if src.is_empty() || src == "-" {
        return String::new();
    }
    let mut path = match src.strip_prefix("~/") {
        Some(rest) => dirs::home_dir().map(|h| h.join(rest)).unwrap_or_else(|| PathBuf::from(src)),
        None => PathBuf::from(src),
    };
    if path.is_relative()
        && let Some(cwd) = cwd
    {
        path = cwd.join(path);
    }
    std::fs::read_to_string(path)
        .ok()
        .and_then(|text| serde_json::from_str::<Value>(&text).ok())
        .and_then(|doc| doc.get("query").and_then(Value::as_str).map(str::to_owned))
        .unwrap_or_default()
}

/// Whether CALL is a landing write: a PR's creation, its receipts, its merge, a commit status,
/// an issue or its comment (gh_quota.py `is_landing_write`).
pub fn is_landing_write(call: &Call, args: &[String]) -> bool {
    if call.word(0) != Some("api") {
        if call.head_is(&["pr", "close"]) {
            return call.has_flag(&["--comment", "-c"]);
        }
        let sub = call.word(1);
        return match (call.word(0), sub) {
            (Some("pr"), Some(s)) => LANDING_PR.contains(&s),
            (Some("issue"), Some(s)) => LANDING_ISSUE.contains(&s),
            _ => false,
        };
    }
    if call.path == "graphql" {
        // Only a mutation every field of which is a landing write; a query, or a mutation read
        // from a file that can't be judged here, is not one.
        let read_input = !call.graphql_query.is_empty() && call.has_flag(&["--input"]);
        let joined;
        let text = if read_input {
            call.graphql_query.as_str()
        } else {
            joined = args.join(" ");
            joined.as_str()
        };
        if !MUTATION.is_match(text)
            || args.iter().any(|a| a.contains("=@"))
            || (!read_input && args.iter().any(|a| a.starts_with("--input")))
        {
            return false;
        }
        let mut fields = MUTATION_FIELD
            .captures_iter(text)
            .filter_map(|c| c.get(1).map(|m| m.as_str()))
            .peekable();
        return fields.peek().is_some() && fields.all(|f| LANDING_MUTATIONS.contains(&f));
    }
    LANDING_API.iter().any(|(method, path)| call.method == *method && path.is_match(&call.path))
}

/// The content gate's class of `gh ARGS`, or None for a read or a write that is not a landing
/// one (gh_quota.py `content_kind`).
pub fn content_kind(args: &[String], cwd: Option<&Path>) -> Option<&'static str> {
    let call = parse(args, cwd);
    // Census/heartbeat contents writes are not landing writes, but share the gate.
    if call.method == "PUT" && CONTENTS.is_match(&call.path) {
        return Some("census");
    }
    if !is_landing_write(&call, args) {
        return None;
    }
    let path = call.path.as_str();
    if call.head_is(&["pr", "create"]) || PULLS.is_match(path) {
        return Some("pr-create");
    }
    if call.head_is(&["pr", "review"]) || call.head_is(&["pr", "comment"]) {
        return Some("receipt");
    }
    if call.head_is(&["pr", "merge"]) || call.head_is(&["pr", "update-branch"]) {
        return Some("merge");
    }
    if RECEIPT_PATH.is_match(path) {
        return Some("receipt");
    }
    if STATUS_PATH.is_match(path) {
        return Some("status");
    }
    if MERGE_PATH.is_match(path) {
        return Some("merge");
    }
    if call.word(0) == Some("issue") || ISSUE_PATH.is_match(path) {
        return Some("comment");
    }
    if path == "graphql" {
        let query = call.graphql_query.as_str();
        if query.contains("createPullRequest") {
            return Some("pr-create");
        }
        if GRAPHQL_RECEIPTS.iter().any(|m| query.contains(m)) {
            return Some("receipt");
        }
        if GRAPHQL_MERGE_WRITES.iter().any(|m| query.contains(m)) {
            return Some("merge");
        }
    }
    Some("comment")
}

/// Why a content write gh ran and exited 0 for made nothing, from gh's stdout OUT, or None
/// (gh_quota.py `empty_write`): a GraphQL mutation whose every payload is null
/// (clientMutationId aside), its --jq or --template output `null`, or a `gh issue create` /
/// `gh pr create` that printed no URL.
pub fn empty_write(args: &[String], out: &str, cwd: Option<&Path>) -> Option<String> {
    let call = parse(args, cwd);
    let filters: Vec<&str> = args
        .iter()
        .enumerate()
        .filter(|(_, a)| {
            ["--jq", "-q", "--template", "-t"].contains(&a.as_str())
                || a.starts_with("--jq=")
                || a.starts_with("--template=")
        })
        .map(|(i, a)| match args.get(i + 1) {
            Some(next) if !a.contains('=') => next.as_str(),
            _ => a.split_once('=').map_or(a.as_str(), |(_, v)| v),
        })
        .collect();
    let text = out.trim();
    if call.word(0) == Some("api") && call.path == "graphql" {
        if !filters.is_empty() {
            // Only a `null` from a filter that reads more than clientMutationId: an empty output
            // can be a select() or `empty`, and a clientMutationId-only selection is null on
            // success.
            if text == "null" && !filters.iter().any(|f| f.contains("clientMutationId")) {
                return Some("its --jq/--template output is null".to_owned());
            }
            return None;
        }
        let doc: Value = serde_json::from_str(text).ok()?;
        let doc = doc.as_object()?;
        let data = match doc.get("data").and_then(Value::as_object) {
            Some(d) if !d.is_empty() => d,
            _ => {
                return doc.contains_key("data").then(|| "GitHub's answer has no data".to_owned());
            }
        };
        // A payload that selected only clientMutationId says nothing either way: unknown. Only
        // a write where no payload made anything is empty; one that made something must never
        // be sent again.
        let judged: Vec<(&String, &Value)> = data
            .iter()
            .filter(|(_, v)| {
                !v.as_object()
                    .is_some_and(|o| !o.is_empty() && o.keys().all(|k| k == "clientMutationId"))
            })
            .collect();
        if judged.is_empty() || judged.iter().any(|(_, v)| made(v)) {
            return None;
        }
        let names: Vec<&str> = judged.iter().map(|(k, _)| k.as_str()).collect();
        return Some(format!("GitHub returned no object for {}", names.join(", ")));
    }
    let interactive = args.iter().filter(|a| a.starts_with('-')).any(|f| {
        ["--web", "-w", "--dry-run"].contains(&f.as_str())
            || f.starts_with("--web=")
            || f.starts_with("--dry-run=")
    });
    if (call.head_is(&["issue", "create"]) || call.head_is(&["pr", "create"])) && !interactive {
        return (!MADE_URL.is_match(out)).then(|| "gh printed no URL for what it made".to_owned());
    }
    None
}

fn made(v: &Value) -> bool {
    match v {
        Value::Object(o) => o.iter().any(|(k, x)| k != "clientMutationId" && made(x)),
        Value::Null => false,
        _ => true,
    }
}

#[cfg(test)]
#[path = "github_content_tests.rs"]
mod tests;
