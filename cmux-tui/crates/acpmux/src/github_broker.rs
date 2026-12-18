//! GitHub for the person's own machines, through the Mac's `gh` login.
//!
//! A machine the person added (the lane) asks the Mac that mirrors it as a peer (the owner) for
//! one GitHub action: an agent session there asks its daemon (`handle`), which sends the request,
//! never a credential, up the link the Mac opened to it (`server/client_request.rs`,
//! `hub/github_owner.rs`). The Mac checks it again, runs one fixed `gh` command with its own
//! login, and answers with bounded output (`peer.rs` takes the request).
//!
//! - The Mac serves only a peer whose saved config says `githubBroker`
//!   (`PeerConfig::github_broker`); any other peer is refused, as every request from a peer was.
//! - Only these actions exist: read a repository or a pull request, open an issue, comment on
//!   one, open a draft pull request, land one exact pull-request head, and `token`. There is no
//!   arbitrary merge, close, delete, edit, settings, secret or `gh api` passthrough.
//! - `token` (remote-integrations slice 2) is how git, `gh` and GitHub MCP on the machine push
//!   and open pull requests: the Mac mints a GitHub App installation token for one repository
//!   with the permissions asked (from `TOKEN_PERMISSIONS`, at most an hour), with the cmux
//!   sign-in the app lends it and never with its keyring login, and answers it to the agent
//!   session that asked. That is the exposure a Cloud machine's git already has: the token lives
//!   in the memory of the one git, gh or MCP process that asked (`cmux_host::github_cli`), never
//!   on disk, in a log, an event or argv, and the session's `github_broker_action` row names the
//!   repository and permissions only.
//! - On the lane only an agent session of that daemon may ask (its caller token, `hub/person.rs`),
//!   over the unix socket; the Web, the app's pages and peers are refused (`remote_guard.rs`).
//! - The token never leaves the Mac: `gh` reads it from the Mac's keyring, or, with no keyring
//!   login, from a token the cmux GitHub App mints for that one action (`github_app_token.rs`);
//!   the answer holds only `gh`'s output and which of the two ran. Each decision is a
//!   `github_broker_action` event on the lane session and a log line on the Mac, with no title,
//!   body, output or token in either.

use crate::rpc::RpcError;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::sync::Arc;
use tokio::process::Command;

const REPO_MAX: usize = 140;
pub(crate) const TEXT_MAX: usize = 64 * 1024;
const OUTPUT_MAX: usize = 64 * 1024;
/// How much of a stream is read before the rest is dropped, so a `gh` that will not stop
/// talking cannot grow the Mac's daemon for as long as `GH_TIMEOUT` allows.
const STREAM_READ_MAX: u64 = 2 * OUTPUT_MAX as u64;
/// A brokered `gh` is one bounded API call; it never waits for a person.
pub const GH_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(60);
/// How late after the machine sent it a request may still reach the Mac and run, by the Mac's
/// clock: the link's delay plus how far the Mac's clock runs ahead. The two clocks are taken to
/// differ by at most this much (both keep network time); past that, a Mac ahead refuses the
/// machine's requests as late, and one behind refuses a prompt one as too far ahead, so a clock
/// that is off shows as refusals. Past it the machine stopped waiting, so the action never runs.
pub const LINK_SLACK: std::time::Duration = std::time::Duration::from_secs(30);
/// How long the machine waits for the Mac's answer: an action the Mac starts runs at most
/// `GH_TIMEOUT` from a start at most `LINK_SLACK` after it was sent by the Mac's clock, which is
/// at most `LINK_SLACK` behind, so it ends before this, with a few seconds for the answer.
/// How long one lent action may run and still be waited for: its `gh` deadline and the link's
/// slack for the answer. A peer link does not move to a faster path while one runs, for at
/// most this long (`Peer::switch_due`).
pub const ACTION_BUDGET: std::time::Duration =
    std::time::Duration::from_secs(GH_TIMEOUT.as_secs() + LINK_SLACK.as_secs());
pub const LANE_WAIT: std::time::Duration =
    std::time::Duration::from_secs(GH_TIMEOUT.as_secs() + 2 * LINK_SLACK.as_secs() + 5);
/// How many actions one peer (by name, across reconnects) may have running on the Mac at once.
/// Measured: one `gh` process each on the Mac, 29.5 MB max RSS for `gh --version` alone (gh
/// 2.45), within the Mac client's WAITING_MAX of 8.
pub const OWNER_SLOTS: usize = 4;
/// How many of those `OWNER_SLOTS` reads may hold at once. The rest stay for the actions that
/// land work (`token`, issue, comment, draft pull request): a lane whose agents read in a loop
/// never keeps its own push from starting (the fleet's gh_quota.py kept a write lane for this).
pub const READ_SLOTS: usize = OWNER_SLOTS - 1;

/// A peer's action slots (`owner_slots`): every action takes one of `all`; a read also takes
/// one of `reads`, so at least `OWNER_SLOTS - READ_SLOTS` stay free of reads.
#[derive(Debug)]
pub struct OwnerSlots {
    all: Arc<tokio::sync::Semaphore>,
    reads: Arc<tokio::sync::Semaphore>,
}

impl OwnerSlots {
    pub fn new() -> Self {
        Self {
            all: Arc::new(tokio::sync::Semaphore::new(OWNER_SLOTS)),
            reads: Arc::new(tokio::sync::Semaphore::new(READ_SLOTS)),
        }
    }

    /// How many actions may still start (of `OWNER_SLOTS`).
    pub fn available_permits(&self) -> usize {
        self.all.available_permits()
    }
}

impl Default for OwnerSlots {
    fn default() -> Self {
        Self::new()
    }
}

/// One admitted action's hold on its peer's slots, released when it is dropped.
#[derive(Debug)]
pub struct OwnerPermit {
    _all: tokio::sync::OwnedSemaphorePermit,
    _read: Option<tokio::sync::OwnedSemaphorePermit>,
}

/// Whether a request (as the peer sent it) is a read, for its slot lane. Anything that does not
/// parse as one of the actions that land work counts as a read: the stricter lane.
pub fn is_read(params: &Value) -> bool {
    !matches!(
        params.get("action").and_then(Value::as_str),
        Some("token" | "issue" | "comment" | "draft_pr" | "pr_create" | "land")
    )
}

/// The slots of the actions of the peer named `peer`: one budget per name for the life of this
/// daemon, so a reconnect (a new peer while the old one's actions still run) starts none past
/// `OWNER_SLOTS`. A name's entry goes once nothing holds it.
pub fn owner_slots(peer: &str) -> Arc<OwnerSlots> {
    static SLOTS: std::sync::LazyLock<
        std::sync::Mutex<std::collections::HashMap<String, Arc<OwnerSlots>>>,
    > = std::sync::LazyLock::new(Default::default);
    let mut slots = SLOTS.lock().unwrap_or_else(|e| e.into_inner());
    slots.retain(|_, s| Arc::strong_count(s) > 1 || s.available_permits() < OWNER_SLOTS);
    slots.entry(peer.to_owned()).or_default().clone()
}
/// Whether a Mac lent this daemon GitHub since it started (`hub/github_owner.rs`): its agent
/// sessions then get git's credential helper, the `gh` shim and GitHub MCP through it
/// (`github_session_env.rs`, `agent_tools.rs`).
static LENT_HERE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// A Mac that lends GitHub opened a link to this daemon.
pub fn mark_lent_here() {
    LENT_HERE.store(true, std::sync::atomic::Ordering::SeqCst);
}

/// Whether a Mac lent this daemon GitHub since it started.
pub fn lent_here() -> bool {
    LENT_HERE.load(std::sync::atomic::Ordering::SeqCst)
}

/// The Mac's daemon sets this on the `gh` it runs, and the shim refuses to run with it set, so
/// the shim can never be the `gh` the Mac calls back into.
pub const SHIM_REFUSAL_ENV: &str = "ACPMUX_GITHUB_BROKER_OWNER";

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum GithubAction {
    Read,
    Issue,
    Comment,
    DraftPr,
    PrCreate,
    Land,
    Token,
}

impl GithubAction {
    pub fn name(self) -> &'static str {
        match self {
            Self::Read => "read",
            Self::Issue => "issue",
            Self::Comment => "comment",
            Self::DraftPr => "draft_pr",
            Self::PrCreate => "pr_create",
            Self::Land => "land",
            Self::Token => "token",
        }
    }
}

/// One action, as the shim sends it to the lane and the lane sends it to the Mac.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct GithubActionParams {
    /// The lane session that asked. The lane sets it from the caller it proved; whatever a
    /// caller put here is replaced.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub action: GithubAction,
    pub repo: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base: Option<String>,
    /// The issue or pull request number of a comment or a pull request read.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub issue: Option<u64>,
    /// The exact 40-character head commit a `land` action may merge.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub head: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub body: Option<String>,
    /// The permissions a `token` asks for, by GitHub's names (`TOKEN_PERMISSIONS`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permissions: Option<serde_json::Map<String, Value>>,
    /// Whether the repository may contain private fleet text. The Mac's configured repository
    /// list takes precedence when one is set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub private: Option<bool>,
    /// Private words that must not be posted to a public repository.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub leak_words: Option<Vec<String>>,
    /// Unix ms, by the machine's clock: when it stops waiting for the answer
    /// ([`deadline_from`]). The lane sets it; the Mac starts nothing that could finish later.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deadline_ms: Option<u64>,
}

/// The permissions a `token` may ask for, and the highest level of each: what git (`contents`,
/// `workflows` for a push that changes `.github/workflows`), `gh` and GitHub MCP ask
/// (`cmux_host::github_cli::{credential_asks, gh_ask}`). The team's policy in cmux Cloud is
/// still the limit; nothing here asks for administration, secrets or settings.
pub const TOKEN_PERMISSIONS: [(&str, &str); 8] = [
    ("contents", "write"),
    ("pull_requests", "write"),
    ("issues", "write"),
    ("workflows", "write"),
    ("checks", "read"),
    ("actions", "read"),
    ("statuses", "read"),
    ("metadata", "read"),
];

/// Whether `asked` is a non-empty set of `TOKEN_PERMISSIONS`, each read or write and no higher
/// than its limit.
fn valid_token_permissions(asked: &serde_json::Map<String, Value>) -> bool {
    !asked.is_empty()
        && asked.iter().all(|(name, level)| {
            let Some((_, max)) = TOKEN_PERMISSIONS.iter().find(|(n, _)| n == name) else {
                return false;
            };
            match level.as_str() {
                Some("read") => true,
                Some("write") => *max == "write",
                _ => false,
            }
        })
}

const LEAK_WORDS_MAX: usize = 64;
const LEAK_WORD_MAX: usize = 256;

fn valid_leak_words(words: &[String]) -> bool {
    !words.is_empty()
        && words.len() <= LEAK_WORDS_MAX
        && words
            .iter()
            .all(|word| !word.is_empty() && word.len() <= LEAK_WORD_MAX && !word.contains('\0'))
}

/// The deadline the lane gives an action it sends at `now_ms`.
pub fn deadline_from(now_ms: u64) -> u64 {
    now_ms + (GH_TIMEOUT + LINK_SLACK).as_millis() as u64
}

/// The Mac's check of a deadline at `now_ms`: refused when `gh` could still be running after it
/// (the request came late, after a stalled or sleeping link, or the clocks differ).
fn check_deadline(deadline: Option<u64>, now_ms: u64) -> Result<(), RpcError> {
    let deadline = deadline.ok_or_else(|| invalid("deadlineMs is required"))?;
    let run = GH_TIMEOUT.as_millis() as u64;
    if now_ms + run > deadline {
        let late = format!(
            "the request reached the Mac too late to run (over {}s after this machine sent it, \
             or the two clocks differ by that much); nothing was done",
            LINK_SLACK.as_secs()
        );
        return Err(RpcError::new(-32043, late).with_data(json!({"reason": "github.expired"})));
    }
    if deadline > now_ms + run + 2 * LINK_SLACK.as_millis() as u64 {
        return Err(invalid("deadlineMs is further ahead than an action waits"));
    }
    Ok(())
}

pub(crate) fn invalid(message: impl Into<String>) -> RpcError {
    RpcError::invalid_params(message.into())
}

pub(crate) fn denied(message: impl Into<String>) -> RpcError {
    RpcError::new(-32040, message.into()).with_data(json!({"reason": "github.denied"}))
}

fn bounded_text(field: &str, value: Option<&str>) -> Result<(), RpcError> {
    match value {
        Some(v) if v.is_empty() || v.len() > TEXT_MAX || v.contains('\0') => {
            Err(invalid(format!("{field} must be 1..{TEXT_MAX} bytes without NUL")))
        }
        _ => Ok(()),
    }
}

fn valid_repo(repo: &str) -> bool {
    let Some((owner, name)) = repo.split_once('/') else { return false };
    // `repo view` takes it as a positional: a leading `-` would read as a flag.
    !owner.is_empty()
        && !owner.starts_with('-')
        && !name.is_empty()
        && repo.len() <= REPO_MAX
        && owner.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
        && name.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b'.'))
        && name != "."
        && name != ".."
}

fn valid_branch(branch: &str) -> bool {
    !branch.is_empty()
        && branch.len() <= 256
        && !branch.starts_with('-')
        && !branch.starts_with('/')
        && !branch.ends_with('/')
        && !branch.ends_with(".lock")
        && !branch.contains("..")
        && !branch.contains("//")
        && !branch.contains("@{")
        // `gh pr create --head owner:branch` names a fork's branch.
        && !branch.contains(':')
        && branch.bytes().all(|c| c.is_ascii_graphic() && !b"\\~^?*[".contains(&c))
}

fn valid_commit(commit: &str) -> bool {
    commit.len() == 40 && commit.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Check one request completely, with no I/O. The lane runs it before anything is sent or
/// recorded (an event row holds only checked strings), and the Mac runs it again: the Mac
/// trusts nothing the lane sends.
pub fn validate(r: &GithubActionParams) -> Result<(), RpcError> {
    if let Some(id) = r.session_id.as_deref()
        && (id.is_empty() || id.len() > 256 || !id.bytes().all(|b| b.is_ascii_graphic()))
    {
        return Err(invalid("sessionId must be 1..256 printable ASCII characters"));
    }
    if !valid_repo(&r.repo) {
        return Err(invalid("repo must be an owner/name GitHub repository"));
    }
    for (field, value) in [("branch", &r.branch), ("base", &r.base)] {
        if value.as_deref().is_some_and(|b| !valid_branch(b)) {
            return Err(invalid(format!("{field} is not a valid branch name")));
        }
    }
    // Each action takes exactly its own fields, so nothing reaches `gh` that its command ignores.
    let (needs, allows): (&[&str], &[&str]) = match r.action {
        GithubAction::Read => (&[], &["issue"]),
        GithubAction::Issue => (&["title"], &["body", "private", "leakWords"]),
        GithubAction::Comment => (&["issue", "body"], &["private", "leakWords"]),
        GithubAction::DraftPr => (&["branch", "title"], &["base", "body", "private", "leakWords"]),
        GithubAction::PrCreate => (&["branch", "title"], &["base", "body", "private", "leakWords"]),
        GithubAction::Land => (&["issue", "head"], &[]),
        GithubAction::Token => (&["permissions"], &[]),
    };
    let given = [
        ("branch", r.branch.is_some()),
        ("base", r.base.is_some()),
        ("issue", r.issue.is_some()),
        ("head", r.head.is_some()),
        ("title", r.title.is_some()),
        ("body", r.body.is_some()),
        ("permissions", r.permissions.is_some()),
        ("private", r.private.is_some()),
        ("leakWords", r.leak_words.is_some()),
    ];
    for (field, present) in given {
        if present && !needs.contains(&field) && !allows.contains(&field) {
            return Err(invalid(format!("{field} is not used by {}", r.action.name())));
        }
        if !present && needs.contains(&field) {
            return Err(invalid(format!("{field} is required for {}", r.action.name())));
        }
    }
    if r.issue.is_some_and(|n| !(1..=1_000_000_000).contains(&n)) {
        return Err(invalid("issue must be a positive number"));
    }
    if r.head.as_deref().is_some_and(|head| !valid_commit(head)) {
        return Err(invalid("head must be the exact 40-character commit SHA"));
    }
    if r.permissions.as_ref().is_some_and(|p| !valid_token_permissions(p)) {
        return Err(invalid(
            "permissions must be read or write of contents, pull_requests, issues or workflows, \
             or read of checks, actions, statuses or metadata",
        ));
    }
    if r.leak_words.as_deref().is_some_and(|words| !valid_leak_words(words)) {
        return Err(invalid(format!(
            "leakWords must contain 1..{LEAK_WORDS_MAX} non-empty words of at most {LEAK_WORD_MAX} bytes without NUL"
        )));
    }
    bounded_text("title", r.title.as_deref())?;
    bounded_text("body", r.body.as_deref())
}

/// The fixed `gh` command for a request `validate` accepted. Every caller value goes as
/// `--flag=value`, so none can read as a flag of its own whatever it starts with.
pub fn gh_args(r: &GithubActionParams) -> Vec<String> {
    let opt = |flag: &str, v: &Option<String>| format!("{flag}={}", v.as_deref().unwrap_or(""));
    let n = r.issue.unwrap_or_default().to_string();
    let repo = format!("--repo={}", r.repo);
    let mut a: Vec<String> = match (r.action, r.issue) {
        (GithubAction::Read, None) => {
            let fields = "--json=nameWithOwner,url,defaultBranchRef,visibility";
            ["repo", "view", &r.repo, fields].map(String::from).to_vec()
        }
        (GithubAction::Read, Some(_)) => {
            let fields = "--json=number,title,state,isDraft,url,headRefName,baseRefName";
            ["pr", "view", &n, fields, &repo].map(String::from).to_vec()
        }
        (GithubAction::Issue, _) => {
            vec!["issue".into(), "create".into(), opt("--title", &r.title), opt("--body", &r.body)]
        }
        (GithubAction::Comment, _) => {
            vec!["issue".into(), "comment".into(), n, opt("--body", &r.body)]
        }
        (GithubAction::Land, _) => vec![
            "pr".into(),
            "merge".into(),
            n,
            "--squash".into(),
            opt("--match-head-commit", &r.head),
        ],
        // A token runs no `gh` (`serve_owner` mints it instead).
        (GithubAction::Token, _) => Vec::new(),
        (GithubAction::DraftPr, _) => vec![
            "pr".into(),
            "create".into(),
            "--draft".into(),
            opt("--head", &r.branch),
            opt("--title", &r.title),
            opt("--body", &r.body),
        ],
        (GithubAction::PrCreate, _) => vec![
            "pr".into(),
            "create".into(),
            opt("--head", &r.branch),
            opt("--title", &r.title),
            opt("--body", &r.body),
        ],
    };
    if matches!(r.action, GithubAction::DraftPr | GithubAction::PrCreate) && r.base.is_some() {
        a.push(opt("--base", &r.base));
    }
    if matches!(
        r.action,
        GithubAction::Issue
            | GithubAction::Comment
            | GithubAction::DraftPr
            | GithubAction::PrCreate
            | GithubAction::Land
    ) {
        a.push(repo);
    }
    a
}

/// The REST form of a `read` (`gh api`, the core pool) that prints the same JSON fields as its
/// `gh_args` (`--json` views spend the GraphQL pool): what `serve_owner` runs when the Mac's
/// GraphQL pool is down to its reserve and core is not, so a read never waits on one pool while
/// the other has calls. `None` for any other action.
pub fn rest_read_args(r: &GithubActionParams) -> Option<Vec<String>> {
    if r.action != GithubAction::Read {
        return None;
    }
    let (path, jq) = match r.issue {
        None => (
            format!("repos/{}", r.repo),
            "{nameWithOwner: .full_name, url: .html_url, defaultBranchRef: {name: .default_branch}, \
             visibility: (.visibility | ascii_upcase)}",
        ),
        Some(n) => (
            format!("repos/{}/pulls/{n}", r.repo),
            "{number, title, state: (if .merged_at then \"MERGED\" else (.state | ascii_upcase) end), \
             isDraft: .draft, url: .html_url, headRefName: .head.ref, baseRefName: .base.ref}",
        ),
    };
    Some(vec!["api".into(), path, format!("--jq={jq}")])
}

/// Whether `e` is the read budget's refusal of a whole pool (`github_pool.rs` `over=pool` or
/// `over=floor`), the one refusal another pool may answer.
fn pool_refusal(e: &RpcError) -> bool {
    e.data
        .as_ref()
        .and_then(|d| d.get("reason"))
        .and_then(Value::as_str)
        .is_some_and(|r| r == "github.budget.pool" || r == "github.budget.floor")
}

/// `gh`'s output as text: every GitHub token cut out (`redact_github_tokens`), then at most
/// `OUTPUT_MAX` bytes.
fn clean_output(bytes: &[u8]) -> String {
    // Cut out tokens first: `[redacted]` is longer than the shortest token, so cutting to the
    // limit before would let the output grow past it.
    let mut out = redact_github_tokens(&String::from_utf8_lossy(bytes));
    if out.len() > OUTPUT_MAX {
        let mut end = OUTPUT_MAX;
        while !out.is_char_boundary(end) {
            end -= 1;
        }
        out.truncate(end);
        out.push('…');
    }
    out
}

/// GitHub token prefixes: classic and fine-grained personal, OAuth, user-to-server,
/// server-to-server (App installation) and refresh tokens.
const TOKEN_PREFIXES: [&str; 6] = ["github_pat_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_"];

/// `text` with every GitHub token in it (one of `TOKEN_PREFIXES` at the start of a word, whole
/// or cut off) replaced by `[redacted]`: whatever `gh` prints (a debug setting, a wrapper), no
/// token goes back to the machine. A token runs over `-` and `.` too: GitHub's newer
/// installation tokens (about 390 bytes) carry both (cmux#66109), and a cut at the first one
/// sent the rest of the token back. A `-` or `.` that ends the run (a sentence's full stop) is
/// left in the text.
pub(crate) fn redact_github_tokens(text: &str) -> String {
    let word = |c: char| c.is_ascii_alphanumeric() || c == '_';
    let token = |c: char| word(c) || c == '-' || c == '.';
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    let mut after_word = false;
    while let Some(c) = rest.chars().next() {
        let prefix = TOKEN_PREFIXES.iter().find(|p| !after_word && rest.starts_with(**p));
        if let Some(prefix) = prefix {
            let tail = rest.get(prefix.len()..).unwrap_or("");
            let run = tail.find(|c: char| !token(c)).unwrap_or(tail.len());
            let end = tail[..run].trim_end_matches(['-', '.']).len();
            out.push_str("[redacted]");
            rest = tail.get(end..).unwrap_or("");
            after_word = true;
            continue;
        }
        out.push(c);
        after_word = word(c);
        rest = rest.get(c.len_utf8()..).unwrap_or("");
    }
    out
}

/// What one decision records: never the title, body, output or a token. `source` is the login
/// the Mac ran it with (`keyring` or `app`, `github_app_token.rs`), when it got that far.
pub fn audit_payload(
    r: &GithubActionParams,
    status: &str,
    error: Option<&RpcError>,
    source: Option<&str>,
) -> Value {
    json!({
        "action": r.action.name(),
        "repo": r.repo,
        "branch": r.branch,
        "issue": r.issue,
        "permissions": r.permissions,
        "status": status,
        "source": source,
        "error": error.map(|e| json!({"code": e.code})),
    })
}

/// The login an answer from the Mac says it ran with.
pub(crate) fn source_of(reply: &Result<Value, RpcError>) -> Option<&str> {
    match reply {
        Ok(v) => v.get("source"),
        Err(e) => e.data.as_ref().and_then(|d| d.get("source")),
    }
    .and_then(Value::as_str)
    .filter(|s| matches!(*s, "keyring" | "app"))
}

/// Read at most `STREAM_READ_MAX` of one pipe, then drain the rest so the child never blocks.
async fn read_bounded<R: tokio::io::AsyncRead + Unpin>(pipe: Option<R>) -> Vec<u8> {
    use tokio::io::AsyncReadExt;
    let Some(mut pipe) = pipe else { return Vec::new() };
    let mut kept = Vec::new();
    if (&mut pipe).take(STREAM_READ_MAX).read_to_end(&mut kept).await.is_ok() {
        let _ = tokio::io::copy(&mut pipe, &mut tokio::io::sink()).await;
    }
    kept
}

/// Run the fixed `gh` command for a checked request on this machine with `login`: its own
/// keyring login, or an App token for this one action and no other, which starts only while the
/// sign-in it was minted with is still lent (`while_lent`).
async fn execute(
    args: Vec<String>,
    login: &crate::github_app_token::Source,
    app: Option<&crate::github_app_token::AppLease>,
) -> Result<String, RpcError> {
    let mut gh = Command::new("gh");
    gh.args(args);
    login_env(gh.as_std_mut(), login.token());
    gh.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let mut child = crate::github_app_token::while_lent(login, app, || {
        gh.spawn().map_err(|e| RpcError::internal(format!("could not start gh on the Mac: {e}")))
    })?;
    let (stdout, stderr) = (child.stdout.take(), child.stderr.take());
    let run = async {
        let (out, err, status) =
            tokio::join!(read_bounded(stdout), read_bounded(stderr), child.wait());
        status.map(|status| (status, out, err))
    };
    let (status, stdout, stderr) = tokio::time::timeout(GH_TIMEOUT, run)
        .await
        .map_err(|_| {
            RpcError::internal(format!("gh did not finish within {}s", GH_TIMEOUT.as_secs()))
        })?
        .map_err(|e| RpcError::internal(format!("lost gh: {e}")))?;
    if !status.success() {
        return Err(RpcError::new(
            -32041,
            format!("GitHub refused the action: {}", clean_output(&stderr)),
        )
        .with_data(json!({"reason": "github.command_failed"})));
    }
    Ok(clean_output(&stdout))
}

/// The env every `gh` the broker runs gets: only the Mac's keyring login (`token` None: every
/// GitHub token in this daemon's env removed, so `keyring` means the keyring), or only `token`;
/// github.com whatever `GH_HOST` the daemon has.
pub(crate) fn login_env(gh: &mut std::process::Command, token: Option<&str>) {
    gh.envs(LOGIN_SET);
    for name in LOGIN_REMOVED {
        gh.env_remove(name);
    }
    if let Some(token) = token {
        gh.env("GH_TOKEN", token);
    }
}

/// What [`login_env`] sets: no prompt, no update notice, github.com, and the shim's refusal.
pub(crate) const LOGIN_SET: [(&str, &str); 4] = [
    (SHIM_REFUSAL_ENV, "1"),
    ("GH_PROMPT_DISABLED", "1"),
    ("GH_NO_UPDATE_NOTIFIER", "1"),
    ("GH_HOST", "github.com"),
];

/// What [`login_env`] removes: every GitHub token in this daemon's env, and `gh`'s HTTP tracing
/// (it has no business printing its traffic here).
pub(crate) const LOGIN_REMOVED: [&str; 6] = [
    "GH_DEBUG",
    "DEBUG",
    "GH_TOKEN",
    "GITHUB_TOKEN",
    "GH_ENTERPRISE_TOKEN",
    "GITHUB_ENTERPRISE_TOKEN",
];

/// The Mac's gate for `peer`'s request, before anything is spawned: `enabled` is that peer's
/// saved `githubBroker`, and `slots` bound how many of its actions run at once; `params` (the
/// request as sent) says its lane: a read waits behind `READ_SLOTS` other reads, an action that
/// lands work only behind `OWNER_SLOTS` actions of any kind.
pub fn admit_owner(
    peer: &str,
    enabled: bool,
    slots: &Arc<OwnerSlots>,
    params: &Value,
) -> Result<OwnerPermit, RpcError> {
    if !enabled {
        tracing::warn!(peer, "github broker: refused a request from a peer it is off for");
        return Err(denied("this Mac does not lend its GitHub login to this machine"));
    }
    let busy = |lane: &str| {
        RpcError::new(-32000, format!("too many GitHub {lane} from this machine at once"))
            .with_data(json!({"reason": "github.busy", "retryable": true}))
    };
    let read = if is_read(params) {
        Some(slots.reads.clone().try_acquire_owned().map_err(|_| busy("reads"))?)
    } else {
        None
    };
    let all = slots.all.clone().try_acquire_owned().map_err(|_| busy("actions"))?;
    Ok(OwnerPermit { _all: all, _read: read })
}

/// The Mac's side, once `admit_owner` let `peer`'s request in: check it again (the Mac trusts
/// nothing the lane sends) and run it with the login `github_app_token::choose` picks; `app` is
/// the cmux sign-in the app lent this daemon, if any.
pub async fn serve_owner(
    peer: &str,
    params: Value,
    app: Option<&crate::github_app_token::AppLease>,
) -> Result<Value, RpcError> {
    let request: GithubActionParams = serde_json::from_value(params)
        .map_err(|e| invalid(format!("invalid GitHub action: {e}")))?;
    validate(&request)?;
    check_deadline(request.deadline_ms, crate::store::now_ms())?;
    if request.action == GithubAction::Token {
        return serve_token(peer, &request, app).await;
    }
    let owner_args = if matches!(
        request.action,
        GithubAction::Issue
            | GithubAction::Comment
            | GithubAction::DraftPr
            | GithubAction::PrCreate
            | GithubAction::Land
    ) {
        let args = gh_args(&request);
        let mut guard = crate::server::github_write_leaks::Guard {
            private: request.private.unwrap_or(false),
            words: request.leak_words.clone().unwrap_or_default(),
        };
        if let Some(list) = crate::server::github_write_leaks::private_list() {
            let repo = crate::server::github_write_leaks::named_repo(&args);
            guard.private = crate::server::github_write_leaks::is_private(
                guard.private,
                repo.as_deref(),
                Some(&list),
            );
        }
        let mut sessions = vec![peer.to_owned()];
        if let Some(session) = request.session_id.as_deref() {
            sessions.push(session.to_owned());
        }
        crate::server::github_write_leaks::check(&args, None, &guard, &sessions)?;
        let target = if crate::server::github_write_pr_target::enabled() {
            crate::server::github_write_pr_target::check(&args, None).await?
        } else {
            crate::server::github_write_pr_target::Target { args, warning: None }
        };
        if request.action == GithubAction::Land {
            crate::server::github_write::check_remote_judge(&target.args).await?;
        }
        let caller = format!("{peer}/{}", request.session_id.as_deref().unwrap_or("-"));
        crate::github_pool::admit_write(&caller, crate::github_pool::write_class_of(&target.args))?;
        Some(target.args)
    } else {
        None
    };
    let (source, chosen) = crate::github_app_token::choose(&request, app).await;
    let result = match &chosen {
        // Again once the login is chosen (`gh auth status` and a mint take time): `gh` still
        // starts only if it would end before the machine stops waiting, and an App token only
        // while the sign-in it was minted with is still lent.
        // A read is charged to its caller's budget first (`github_pool.rs`): the lane peer and
        // the session that asked, against the pool its `gh` command spends (`pool_of`: the
        // `--json` views are GraphQL).
        Ok(login) => match check_deadline(request.deadline_ms, crate::store::now_ms()) {
            Ok(()) if request.action == GithubAction::Read => {
                let caller = format!("{peer}/{}", request.session_id.as_deref().unwrap_or("-"));
                let args = gh_args(&request);
                let pool = crate::github_pool::pool_of(&args);
                // A single `gh pr view N` (a landing's read before it merges) runs under the
                // floor; every other read stops there (`github_pool::Class`).
                let class = crate::github_pool::class_of(&args);
                match crate::github_pool::admit(&caller, pool, class, login).await {
                    Ok(()) => execute(args, login, app).await,
                    // GraphQL is down to its floor or reserve: the same fields over REST, if core
                    // has calls. Core's own refusal is the answer then.
                    Err(e) if pool_refusal(&e) => match rest_read_args(&request) {
                        Some(rest) if crate::github_pool::pool_of(&rest) != pool => {
                            let core = crate::github_pool::pool_of(&rest);
                            match crate::github_pool::admit(&caller, core, class, login).await {
                                Ok(()) => execute(rest, login, app).await,
                                Err(e) => Err(e),
                            }
                        }
                        _ => Err(e),
                    },
                    Err(e) => Err(e),
                }
            }
            Ok(()) => execute(owner_args.unwrap_or_else(|| gh_args(&request)), login, app).await,
            Err(e) => Err(e),
        },
        Err(e) => Err(e.clone()),
    };
    drop(chosen);
    let session = request.session_id.as_deref().unwrap_or("-");
    let status = if result.is_ok() { "allowed" } else { "failed" };
    let row = audit_payload(&request, status, result.as_ref().err(), source);
    tracing::info!(peer, session, "github broker: {row}");
    let output = result.map_err(|e| with_source(e, source))?;
    Ok(json!({"action": request.action, "repo": request.repo, "output": output, "source": source}))
}

/// The Mac's side of `token`: an App installation token for the one repository and the asked
/// permissions, minted with the lent cmux sign-in (never the keyring login: that one is long
/// lived and covers every repository the person can reach), answered only while that sign-in
/// is still lent and the machine still waits.
async fn serve_token(
    peer: &str,
    request: &GithubActionParams,
    app: Option<&crate::github_app_token::AppLease>,
) -> Result<Value, RpcError> {
    let minted = crate::github_app_token::mint_for_peer(request, app).await;
    let result = match &minted {
        Ok(source) => crate::github_app_token::while_lent(source, app, || {
            check_deadline(request.deadline_ms, crate::store::now_ms())
        }),
        Err(e) => Err(e.clone()),
    };
    let session = request.session_id.as_deref().unwrap_or("-");
    let status = if result.is_ok() { "allowed" } else { "failed" };
    let row = audit_payload(request, status, result.as_ref().err(), Some("app"));
    tracing::info!(peer, session, "github broker: {row}");
    result.map_err(|e| with_source(e, Some("app")))?;
    let token = minted.ok().and_then(|s| s.token().map(str::to_owned)).unwrap_or_default();
    Ok(json!({"action": request.action, "repo": request.repo, "token": token, "source": "app"}))
}

/// Whether `token` has the shape of a GitHub App installation token (`ghs_`), the only kind a
/// `token` answer may carry.
/// The rule is cmux-host's (`cloud::github::installation_token`, cmux#66109: GitHub's newer tokens
/// are ~390 bytes with `-` and `.`).
pub fn installation_token(token: &str) -> bool {
    cmux_host::cloud::github::installation_token(token)
}

/// `e` says which login it ran with, whatever data it had (none, for a `gh` that failed to
/// start or ran out of time).
fn with_source(mut e: RpcError, source: Option<&str>) -> RpcError {
    let Some(source) = source else { return e };
    let data = e.data.get_or_insert_with(|| json!({}));
    if let Value::Object(data) = data {
        data.insert("source".into(), source.into());
    }
    e
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "github_broker_tests.rs"]
mod tests;
