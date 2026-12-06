//! The person's GitHub sign-in for `cmux customize use OWNER/REPO@REF`: a
//! private fork's release is readable only signed in. The token comes from
//! `GH_TOKEN` or `GITHUB_TOKEN`, else `gh auth token` (asked once, with a
//! short limit; no `gh` means no token). It goes only to github.com and
//! api.github.com, is never printed and never stored (not in the library
//! entry, not in layer.json).

use std::io::Read as _;
use std::time::Duration;

/// How long `gh auth token` may take before the fetch goes on without it.
const GH_LIMIT: Duration = Duration::from_secs(3);

/// Where GitHub is: the two origins a token may go to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct GitHub {
    /// The site (`https://github.com`): release download links.
    pub web: String,
    /// The REST API (`https://api.github.com`).
    pub api: String,
}

impl Default for GitHub {
    fn default() -> GitHub {
        GitHub { web: "https://github.com".to_owned(), api: "https://api.github.com".to_owned() }
    }
}

impl GitHub {
    /// Whether `url` is on one of GitHub's two origins (and so may carry the
    /// token). A prefix match on the origin and its `/`, so
    /// `https://github.com.example` or `https://api.github.com@x` never is.
    pub(super) fn owns(&self, url: &str) -> bool {
        [&self.web, &self.api].iter().any(|origin| {
            url.strip_prefix(origin.as_str()).is_some_and(|rest| rest.starts_with('/'))
        })
    }
}

/// The token: `GH_TOKEN`, else `GITHUB_TOKEN`, else what `gh` says.
pub(super) fn token() -> Option<String> {
    token_from(|name| std::env::var(name).ok(), gh_token)
}

pub(super) fn token_from(
    env: impl Fn(&str) -> Option<String>,
    gh: impl FnOnce() -> Option<String>,
) -> Option<String> {
    ["GH_TOKEN", "GITHUB_TOKEN"]
        .iter()
        .find_map(|name| env(name).map(|value| value.trim().to_owned()).filter(valid))
        .or_else(|| gh().map(|value| value.trim().to_owned()).filter(valid))
}

/// A token goes into a header: one line of printable ASCII.
fn valid(token: &String) -> bool {
    !token.is_empty() && token.len() <= 1024 && token.bytes().all(|b| b.is_ascii_graphic())
}

/// `gh auth token --hostname github.com`, given [`GH_LIMIT`] to answer.
fn gh_token() -> Option<String> {
    let mut child = cmux_process::Command::new("gh")
        .args(["auth", "token", "--hostname", "github.com"])
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null())
        .spawn()
        .ok()?;
    // A token is far smaller than a pipe's buffer, so `gh` never waits on
    // this read; one that runs past the limit is ended when `child` drops.
    let status = child.wait_timeout(GH_LIMIT).ok()??;
    if !status.success() {
        return None;
    }
    let mut out = String::new();
    child.stdout.take()?.take(4096).read_to_string(&mut out).ok()?;
    Some(out)
}

/// A private release's asset reads through the API, not its download link.
/// `release` is `/repos/{repo}/releases/tags/{tag}`'s answer: the API URL of
/// the asset called `name`, when it is on GitHub's API origin.
pub(super) fn asset_url(
    github: &GitHub,
    release: &serde_json::Value,
    name: &str,
) -> Option<String> {
    release
        .get("assets")?
        .as_array()?
        .iter()
        .find(|asset| asset.get("name").and_then(serde_json::Value::as_str) == Some(name))?
        .get("url")?
        .as_str()
        .filter(|url| url.starts_with(&format!("{}/", github.api)))
        .map(str::to_owned)
}

#[cfg(test)]
#[path = "github_tests.rs"]
pub(super) mod tests;
