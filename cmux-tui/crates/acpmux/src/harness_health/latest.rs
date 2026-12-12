//! The newest version a channel offers: the npm registry for npm, bun and the
//! native installers that publish there, a vendor installer's own release
//! manifest (Antigravity's), the Homebrew API for formulae and casks. A
//! standalone binary has no source to ask.

use super::channel::{Channel, Install};
use serde_json::Value;

/// Where to ask. The daemon uses [`Sources::public`]; tests point both at a
/// loopback server (a debug build only, see [`fetch_json`]).
#[derive(Clone, Debug)]
pub struct Sources {
    /// The npm registry's base URL (`https://registry.npmjs.org`).
    pub npm: String,
    /// The Homebrew API's base URL (`https://formulae.brew.sh/api`).
    pub brew: String,
    /// The Antigravity CLI's release server, which its installer reads
    /// (`<base>/manifests/<platform>.json`, `{"version", "url", "sha512"}`).
    pub antigravity: String,
    /// Claude Code's native installer's release bucket (`<base>/latest`, `<base>/stable`: a plain
    /// version), which `claude update` reads. npm's `latest` is another channel: comparing a
    /// native install with it called a current Claude Code outdated (Leo 2026-12-08: "it's telling
    /// me to update for some reason").
    pub claude: String,
    /// OpenAI's Codex standalone installer release channel (`<base>/channels/latest`,
    /// `{"tag_name": "rust-v0.177.3"}`), which `codex update` and `chatgpt.com/codex/install.sh`
    /// read.
    pub codex: String,
}

impl Sources {
    pub fn public() -> Self {
        Self {
            npm: "https://registry.npmjs.org".into(),
            brew: "https://formulae.brew.sh/api".into(),
            antigravity: ANTIGRAVITY_RELEASES.into(),
            claude: CLAUDE_RELEASES.into(),
            codex: CODEX_RELEASES.into(),
        }
    }
}

/// The bucket Claude Code's native installer and `claude update` read (`claude.ai/install.sh`).
const CLAUDE_RELEASES: &str = "https://storage.googleapis.com/claude-code-dist-86c565f3-f756-42ad-8dfa-d59b1c096819/claude-code-releases";

/// The release server Codex's native standalone installer and `codex update` read
/// (`https://chatgpt.com/codex/install.sh`).
const CODEX_RELEASES: &str = "https://releases.openai.com/codex";

/// The native channel this Mac's Claude Code updates from: `autoUpdatesChannel` in its
/// settings (`CLAUDE_CONFIG_DIR` or `~/.claude`), `latest` unless it says `stable`.
pub fn claude_channel() -> &'static str {
    let dir = std::env::var_os("CLAUDE_CONFIG_DIR")
        .map(std::path::PathBuf::from)
        .or_else(|| dirs::home_dir().map(|h| h.join(".claude")));
    let stable = dir
        .and_then(|d| std::fs::read(d.join("settings.json")).ok())
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .is_some_and(|v| v.get("autoUpdatesChannel").and_then(Value::as_str) == Some("stable"));
    if stable { "stable" } else { "latest" }
}

/// The release server `https://antigravity.google/cli/install.sh` reads (2026-12-04).
const ANTIGRAVITY_RELEASES: &str =
    "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app";

/// This machine's platform in the Antigravity installer's manifest names (`darwin_arm64`,
/// `linux_amd64`, `linux_amd64_musl`), None where it publishes no build.
pub fn antigravity_platform() -> Option<String> {
    let os = match std::env::consts::OS {
        "macos" => "darwin",
        "linux" => "linux",
        _ => return None,
    };
    let arch = match std::env::consts::ARCH {
        "aarch64" => "arm64",
        "x86_64" => "amd64",
        _ => return None,
    };
    let musl = if cfg!(target_env = "musl") { "_musl" } else { "" };
    Some(format!("{os}_{arch}{musl}"))
}

const MAX_BODY_BYTES: usize = 2 << 20;
// timeout: a registry lookup is optional update metadata; a slow public registry leaves the
// cached version in place instead of holding an agent wake.
const FETCH_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(15);

/// The install channel queried for `row`'s newest upstream version. A standalone Codex CLI
/// (for example a wrapper script such as `codex-wrapper` or a hand-placed binary) still checks
/// OpenAI's official Codex channel so version mismatches and newer models surface in the picker,
/// while keeping `row.channel == Standalone` and `row.update == None` so cmux never auto-updates
/// an unknown install.
pub(super) fn lookup(row: &super::HarnessHealth, codex_cli: bool) -> Install {
    if row.channel == Channel::Standalone
        && row.package.is_none()
        && row.version.is_some()
        && codex_cli
    {
        return Install {
            channel: Channel::Native,
            package: Some(super::channel::CODEX_PACKAGE.into()),
            writes: None,
        };
    }
    Install { channel: row.channel, package: row.package.clone(), writes: None }
}

/// The URL that answers `install`'s newest version, if its channel has one.
pub fn url(install: &Install, sources: &Sources) -> Option<String> {
    let package = install.package.as_deref()?;
    match install.channel {
        Channel::Native if package == super::channel::ANTIGRAVITY_PACKAGE => {
            Some(format!("{}/manifests/{}.json", sources.antigravity, antigravity_platform()?))
        }
        Channel::Native if package == super::channel::CLAUDE_PACKAGE => {
            Some(format!("{}/{}", sources.claude, claude_channel()))
        }
        Channel::Native if package == super::channel::CODEX_PACKAGE => {
            Some(format!("{}/channels/latest", sources.codex))
        }
        Channel::Npm | Channel::Bun | Channel::Native => {
            Some(format!("{}/{}/latest", sources.npm, package.replace('/', "%2F")))
        }
        Channel::Brew => Some(format!("{}/formula/{package}.json", sources.brew)),
        Channel::BrewCask => Some(format!("{}/cask/{package}.json", sources.brew)),
        _ => None,
    }
}

/// The version in a source's answer for `channel`.
pub fn parse(channel: Channel, body: &Value) -> Option<String> {
    let text = match channel {
        Channel::Brew => body.pointer("/versions/stable").and_then(Value::as_str),
        // A cask's version may carry a build after a comma (`1.2.3,4567`).
        Channel::BrewCask => body.get("version").and_then(Value::as_str),
        // Codex's native channel answers `{"tag_name": "rust-v0.177.3"}`;
        // Claude's native bucket answers the bare version (see `fetch_json`).
        _ => body
            .get("version")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .or_else(|| body.get("tag_name").and_then(Value::as_str))
            .or_else(|| body.as_str()),
    }?;
    let text = text.split(',').next()?.trim();
    let text = text.strip_prefix("rust-v").unwrap_or(text);
    (!text.is_empty()).then(|| text.to_owned())
}

/// GETs `url` as JSON. HTTPS only, no redirects, a short timeout and a body
/// cap. A debug build also takes a loopback `http://127.0.0.1` URL (tests).
pub async fn fetch_json(url: &str) -> Result<Value, String> {
    let loopback = cfg!(debug_assertions) && url.starts_with("http://127.0.0.1:");
    let _ = rustls::crypto::ring::default_provider().install_default();
    let client = crate::happy_dial::http_client()
        .https_only(!loopback)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(FETCH_TIMEOUT)
        .user_agent(concat!("acpmux/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| e.to_string())?;
    let mut response = client
        .get(url)
        .header("Accept", "application/json")
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !response.status().is_success() {
        return Err(format!("{url} answered {}", response.status()));
    }
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|e| e.to_string())? {
        crate::catalog::fetch::push_capped(&mut body, &chunk, MAX_BODY_BYTES)?;
    }
    serde_json::from_slice(&body).or_else(|e| plain_version(&body).ok_or_else(|| e.to_string()))
}

/// A body that is only a version (`2.1.339\n`, Claude's native bucket), as a JSON string.
pub fn plain_version(body: &[u8]) -> Option<Value> {
    let text = std::str::from_utf8(body).ok()?.trim();
    let ok = !text.is_empty()
        && text.len() <= 64
        && text.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '+'))
        && super::probe::parse_version(text).is_some();
    ok.then(|| Value::String(text.to_owned()))
}
