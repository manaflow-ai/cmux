//! The GitHub REST calls a no-checkout chat makes: one branch read, one tree read, blob reads,
//! and the git data writes (blob, tree, commit, ref) plus the pull request.
//!
//! - The token is for one repository (the App installation token `cmux github` mints); it lives
//!   in this process's memory only and goes only to [`GitHub::api`]. No token reads a public
//!   repository anonymously.
//! - Every call has a deadline ([`CALL_TIMEOUT`]); a reply is read up to [`MAX_REPLY_BYTES`] and
//!   refused past it, by name.
//! - [`Meter`] counts calls and body bytes each way, so a chat (and the bench) can say what moved.

use std::borrow::Cow;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use anyhow::{Context as _, bail};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use zeroize::Zeroizing;

pub const GITHUB_API: &str = "https://api.github.com";
/// One call, connect to last byte.
pub const CALL_TIMEOUT: Duration = Duration::from_secs(60);
// timeout: the TCP and TLS connect only; the call itself has CALL_TIMEOUT
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// GitHub's blob API serves blobs up to 100 MB; a reply past this is refused, not truncated.
pub const MAX_REPLY_BYTES: u64 = 128 << 20;
const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";

/// A repository-scoped GitHub token, held in memory only.
pub type Token = Option<Zeroizing<String>>;

/// Calls and body bytes each way.
#[derive(Debug, Default)]
pub struct Meter {
    calls: AtomicU64,
    up: AtomicU64,
    down: AtomicU64,
}

impl Meter {
    #[must_use]
    pub fn calls(&self) -> u64 {
        self.calls.load(Ordering::Relaxed)
    }
    #[must_use]
    pub fn bytes_up(&self) -> u64 {
        self.up.load(Ordering::Relaxed)
    }
    #[must_use]
    pub fn bytes_down(&self) -> u64 {
        self.down.load(Ordering::Relaxed)
    }
}

/// GitHub answered a call with an error status.
#[derive(Debug)]
pub struct ApiError {
    pub what: String,
    pub status: u16,
    pub message: String,
}

impl std::fmt::Display for ApiError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: GitHub answered {} {}", self.what, self.status, self.message)
    }
}

impl std::error::Error for ApiError {}

/// A commit and its tree.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Head {
    pub commit: String,
    pub tree: String,
}

/// One entry of a recursive tree read.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub struct Entry {
    pub path: String,
    pub mode: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub sha: String,
    #[serde(default)]
    pub size: Option<u64>,
}

impl Entry {
    #[must_use]
    pub fn is_file(&self) -> bool {
        self.kind == "blob"
    }
}

/// A change to one path of a tree: its new blob (with its mode), or `None` to delete it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TreeChange {
    pub path: String,
    pub blob: Option<(String, String)>,
}

/// An opened pull request.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pull {
    pub number: u64,
    pub url: String,
}

#[derive(Deserialize)]
struct TreeResponse {
    #[serde(default)]
    truncated: bool,
    tree: Option<Vec<Entry>>,
}

#[derive(Serialize)]
struct CreateTreeEntry<'a> {
    path: &'a str,
    mode: &'a str,
    #[serde(rename = "type")]
    kind: &'static str,
    sha: Option<&'a str>,
}

#[derive(Serialize)]
struct CreateTreeBody<'a> {
    base_tree: &'a str,
    tree: Vec<CreateTreeEntry<'a>>,
}

#[derive(Deserialize)]
struct ShaResponse {
    sha: Option<String>,
}

/// The REST client for one repository.
#[derive(Clone)]
pub struct GitHub {
    http: reqwest::Client,
    api: String,
    repo: String,
    token: Arc<Token>,
    meter: Arc<Meter>,
}

fn check_repo(repo: &str) -> anyhow::Result<()> {
    let ok = |part: &str| {
        !part.is_empty()
            && part != "."
            && part != ".."
            && part.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    };
    match repo.split_once('/') {
        Some((owner, name)) if ok(owner) && ok(name) => Ok(()),
        _ => bail!("{repo:?} is not an OWNER/NAME GitHub repository"),
    }
}

#[inline]
fn is_unreserved_segment_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_' | b'.' | b'~')
}

/// A path segment of a URL: a branch name or a tree path, each part escaped.
/// Zero-allocation fast path when every byte is already URL-safe.
fn escape(path: &str) -> Cow<'_, str> {
    if path.bytes().all(is_unreserved_segment_byte) {
        return Cow::Borrowed(path);
    }
    let mut out = String::with_capacity(path.len().saturating_add(12));
    for b in path.bytes() {
        if is_unreserved_segment_byte(b) {
            out.push(char::from(b));
        } else {
            out.push('%');
            out.push(char::from(HEX_UPPER.get(usize::from(b >> 4)).copied().unwrap_or(b'0')));
            out.push(char::from(HEX_UPPER.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0')));
        }
    }
    Cow::Owned(out)
}

impl GitHub {
    /// A client for `repo` (`OWNER/NAME`) at `api` (GitHub's, or a loopback stand-in in tests).
    /// `proxy` sends every call through an HTTP CONNECT proxy (the bench's byte counter).
    pub fn new(api: &str, repo: &str, token: Token, proxy: Option<&str>) -> anyhow::Result<Self> {
        check_repo(repo)?;
        let url = reqwest::Url::parse(api).context("the API is not a URL")?;
        let loopback = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"));
        if !(url.scheme() == "https" || loopback) {
            bail!("{api} is not an https API; the token goes only to one");
        }
        if api != GITHUB_API && !loopback {
            // A GitHub Enterprise API the caller named is theirs to reach.
            cmux_egress::allow_named(api);
        }
        let mut builder = cmux_egress::client_builder("cmux_no_checkout::github")
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(CONNECT_TIMEOUT)
            .timeout(CALL_TIMEOUT)
            .user_agent(concat!("cmux-no-checkout/", env!("CARGO_PKG_VERSION")));
        builder = match proxy {
            Some(proxy) => builder.proxy(reqwest::Proxy::all(proxy)?),
            None => builder.no_proxy(),
        };
        Ok(Self {
            http: builder.build().context("could not start an HTTP client")?,
            api: api.trim_end_matches('/').to_owned(),
            repo: repo.to_owned(),
            token: Arc::new(token),
            meter: Arc::default(),
        })
    }

    #[must_use]
    pub fn repo(&self) -> &str {
        &self.repo
    }

    #[must_use]
    pub fn api(&self) -> &str {
        &self.api
    }

    #[must_use]
    pub fn meter(&self) -> &Meter {
        &self.meter
    }

    async fn call_bytes(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Vec<u8>>,
        raw: bool,
    ) -> anyhow::Result<Vec<u8>> {
        let mut url = String::with_capacity(
            self.api
                .len()
                .saturating_add(self.repo.len())
                .saturating_add(path.len())
                .saturating_add(7),
        );
        url.push_str(&self.api);
        url.push_str("/repos/");
        url.push_str(&self.repo);
        url.push_str(path);
        let accept = if raw { "application/vnd.github.raw" } else { "application/vnd.github+json" };
        let mut request = self
            .http
            .request(method.clone(), &url)
            .header("accept", accept)
            .header("x-github-api-version", "2022-11-28");
        if let Some(token) = self.token.as_ref() {
            request = request.bearer_auth(token.as_str());
        }
        if let Some(bytes) = body {
            self.meter.up.fetch_add(bytes.len() as u64, Ordering::Relaxed);
            request = request.header("content-type", "application/json").body(bytes);
        }
        self.meter.calls.fetch_add(1, Ordering::Relaxed);
        let mut response = request
            .send()
            .await
            .with_context(|| format!("{method} {path}: GitHub did not answer"))?;
        let status = response.status();
        if let Some(len) = response.content_length()
            && len > MAX_REPLY_BYTES
        {
            bail!("{method} {path}: GitHub's answer is past {MAX_REPLY_BYTES} bytes");
        }
        let hint = response
            .content_length()
            .and_then(|len| usize::try_from(len.min(MAX_REPLY_BYTES)).ok())
            .unwrap_or(0);
        let mut bytes = Vec::with_capacity(hint);
        while let Some(chunk) =
            response.chunk().await.with_context(|| format!("{method} {path}"))?
        {
            bytes.extend_from_slice(&chunk);
            if bytes.len() as u64 > MAX_REPLY_BYTES {
                bail!("{method} {path}: GitHub's answer is past {MAX_REPLY_BYTES} bytes");
            }
        }
        self.meter.down.fetch_add(bytes.len() as u64, Ordering::Relaxed);
        if !status.is_success() {
            let message = serde_json::from_slice::<Value>(&bytes)
                .ok()
                .and_then(|v| v.get("message").and_then(Value::as_str).map(str::to_owned))
                .unwrap_or_default();
            return Err(ApiError {
                what: format!("{method} {path}"),
                status: status.as_u16(),
                message,
            }
            .into());
        }
        Ok(bytes)
    }

    async fn json(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<&Value>,
    ) -> anyhow::Result<Value> {
        let body = body.map(serde_json::to_vec).transpose()?;
        let bytes = self.call_bytes(method.clone(), path, body, false).await?;
        serde_json::from_slice(&bytes).with_context(|| format!("{method} {path}: not JSON"))
    }

    /// The default branch's name.
    pub async fn default_branch(&self) -> anyhow::Result<String> {
        let repo = self.json(reqwest::Method::GET, "", None).await?;
        repo.get("default_branch")
            .and_then(Value::as_str)
            .map(str::to_owned)
            .context("no default branch")
    }

    /// The commit `branch` points at, and its tree.
    pub async fn branch_head(&self, branch: &str) -> anyhow::Result<Head> {
        let v =
            self.json(reqwest::Method::GET, &format!("/branches/{}", escape(branch)), None).await?;
        let commit = v
            .pointer("/commit/sha")
            .and_then(Value::as_str)
            .context("the branch names no commit")?;
        let tree = v
            .pointer("/commit/commit/tree/sha")
            .and_then(Value::as_str)
            .context("the commit has no tree")?;
        Ok(Head { commit: commit.to_owned(), tree: tree.to_owned() })
    }

    /// Every entry of `tree`, recursively; refused by name when GitHub truncates it (past 100,000
    /// entries or 7 MB), which Auto sends to a checkout.
    pub async fn tree(&self, tree: &str) -> anyhow::Result<Vec<Entry>> {
        let path = format!("/git/trees/{}?recursive=1", escape(tree));
        let bytes = self.call_bytes(reqwest::Method::GET, &path, None, false).await?;
        let parsed: TreeResponse =
            serde_json::from_slice(&bytes).with_context(|| format!("GET {path}: not JSON"))?;
        if parsed.truncated {
            bail!("the tree is too big to list in one read (GitHub truncated it): use a checkout");
        }
        parsed.tree.context("no tree entries")
    }

    /// A blob's bytes: every read of a file's bytes goes through here.
    // TODO(lane/projected-fleet-checkouts): ask cmux-projection's machine-wide blob cache
    // (`blob_cache::BlobSource`) first once that branch lands, so a blob read once on the machine
    // is never fetched again.
    pub async fn blob(&self, sha: &str) -> anyhow::Result<Vec<u8>> {
        self.call_bytes(reqwest::Method::GET, &format!("/git/blobs/{}", escape(sha)), None, true)
            .await
    }

    /// Stores `bytes` as a blob and answers its sha.
    pub async fn create_blob(&self, bytes: &[u8]) -> anyhow::Result<String> {
        let content = base64::engine::general_purpose::STANDARD.encode(bytes);
        let body = json!({"content": content, "encoding": "base64"});
        let v = self.json(reqwest::Method::POST, "/git/blobs", Some(&body)).await?;
        v.get("sha").and_then(Value::as_str).map(str::to_owned).context("no blob sha")
    }

    /// A tree that is `base` with `changes`.
    pub async fn create_tree(&self, base: &str, changes: &[TreeChange]) -> anyhow::Result<String> {
        let mut entries = Vec::with_capacity(changes.len());
        for c in changes {
            match &c.blob {
                Some((sha, mode)) => entries.push(CreateTreeEntry {
                    path: &c.path,
                    mode,
                    kind: "blob",
                    sha: Some(sha),
                }),
                None => entries.push(CreateTreeEntry {
                    path: &c.path,
                    mode: "100644",
                    kind: "blob",
                    sha: None,
                }),
            }
        }
        let body = serde_json::to_vec(&CreateTreeBody { base_tree: base, tree: entries })?;
        let bytes = self.call_bytes(reqwest::Method::POST, "/git/trees", Some(body), false).await?;
        let parsed: ShaResponse =
            serde_json::from_slice(&bytes).context("POST /git/trees: not JSON")?;
        parsed.sha.context("no tree sha")
    }

    /// A commit of `tree` on `parent`.
    pub async fn create_commit(
        &self,
        message: &str,
        tree: &str,
        parent: &str,
    ) -> anyhow::Result<String> {
        let body = json!({"message": message, "tree": tree, "parents": [parent]});
        let v = self.json(reqwest::Method::POST, "/git/commits", Some(&body)).await?;
        v.get("sha").and_then(Value::as_str).map(str::to_owned).context("no commit sha")
    }

    /// Sets `branch` to `commit`: creates it, or fast-forwards it (never forced).
    pub async fn set_branch(&self, branch: &str, commit: &str) -> anyhow::Result<()> {
        let create = json!({"ref": format!("refs/heads/{branch}"), "sha": commit});
        match self.json(reqwest::Method::POST, "/git/refs", Some(&create)).await {
            Ok(_) => Ok(()),
            // 422: the ref exists already.
            Err(e) if e.downcast_ref::<ApiError>().is_some_and(|a| a.status == 422) => {
                let update = json!({"sha": commit, "force": false});
                let path = format!("/git/refs/heads/{}", escape(branch));
                self.json(reqwest::Method::PATCH, &path, Some(&update)).await.map(drop)
            }
            Err(e) => Err(e),
        }
    }

    /// Opens a pull request of `head` into `base`.
    pub async fn open_pull(
        &self,
        title: &str,
        body: &str,
        head: &str,
        base: &str,
        draft: bool,
    ) -> anyhow::Result<Pull> {
        let req = json!({"title": title, "body": body, "head": head, "base": base, "draft": draft});
        let v = self.json(reqwest::Method::POST, "/pulls", Some(&req)).await?;
        Ok(Pull {
            number: v.get("number").and_then(Value::as_u64).context("no pull request number")?,
            url: v.get("html_url").and_then(Value::as_str).unwrap_or_default().to_owned(),
        })
    }

    /// Closes pull request `number` unmerged.
    pub async fn close_pull(&self, number: u64) -> anyhow::Result<()> {
        let body = json!({"state": "closed"});
        self.json(reqwest::Method::PATCH, &format!("/pulls/{number}"), Some(&body)).await.map(drop)
    }

    /// Deletes `branch`.
    pub async fn delete_branch(&self, branch: &str) -> anyhow::Result<()> {
        let path = format!("/git/refs/heads/{}", escape(branch));
        self.call_bytes(reqwest::Method::DELETE, &path, None, false).await.map(drop)
    }
}

/// The git data writes a commit needs, and the pull request after it: the one seam where a writer
/// other than this REST client stands in (on a lane VM with no token, a broker that makes these
/// calls for it). [`GitHub`] is the REST one.
#[async_trait::async_trait]
pub trait GitWriter: Send + Sync {
    /// Stores `bytes` as a blob; answers its sha.
    async fn create_blob(&self, bytes: &[u8]) -> anyhow::Result<String>;
    /// A tree that is `base` with `changes`; answers its sha.
    async fn create_tree(&self, base: &str, changes: &[TreeChange]) -> anyhow::Result<String>;
    /// A commit of `tree` on `parent`; answers its sha.
    async fn create_commit(
        &self,
        message: &str,
        tree: &str,
        parent: &str,
    ) -> anyhow::Result<String>;
    /// `branch` at `commit`: created, or fast-forwarded (never forced).
    async fn set_branch(&self, branch: &str, commit: &str) -> anyhow::Result<()>;
    /// A pull request of `head` into `base`.
    async fn open_pull(
        &self,
        title: &str,
        body: &str,
        head: &str,
        base: &str,
        draft: bool,
    ) -> anyhow::Result<Pull>;
}

#[async_trait::async_trait]
impl GitWriter for GitHub {
    async fn create_blob(&self, bytes: &[u8]) -> anyhow::Result<String> {
        Self::create_blob(self, bytes).await
    }
    async fn create_tree(&self, base: &str, changes: &[TreeChange]) -> anyhow::Result<String> {
        Self::create_tree(self, base, changes).await
    }
    async fn create_commit(
        &self,
        message: &str,
        tree: &str,
        parent: &str,
    ) -> anyhow::Result<String> {
        Self::create_commit(self, message, tree, parent).await
    }
    async fn set_branch(&self, branch: &str, commit: &str) -> anyhow::Result<()> {
        Self::set_branch(self, branch, commit).await
    }
    async fn open_pull(
        &self,
        title: &str,
        body: &str,
        head: &str,
        base: &str,
        draft: bool,
    ) -> anyhow::Result<Pull> {
        Self::open_pull(self, title, body, head, base, draft).await
    }
}

#[cfg(test)]
#[path = "github_seeded_tests.rs"]
mod seeded_tests;

#[cfg(test)]
#[path = "github_tests.rs"]
mod tests;
