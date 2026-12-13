//! A model gateway this machine's deployment names: the launcher programs that reach it, the
//! hosts and ports it answers on, the header that carries a chat's priority class, and the
//! few launcher details acpmux reads around it. acpmux ships no gateway of its own: with no
//! deployment file every check here is false, and a launch sends nothing extra.
//!
//! A deployment writes `model-gateway.json` in acpmux's home ([`crate::config::home`]), or
//! names another file in [`FILE_ENV`]. It is read once per process. Every field is optional:
//!
//! ```json
//! {
//!   "name": "Team gateway",
//!   "launchers": ["gw", "claude-gw"],
//!   "launcherPrefixes": ["claude-gw-"],
//!   "hostLabels": ["model-gateway"],
//!   "ports": ["4016"],
//!   "loopbackPorts": ["4026"],
//!   "priorityHeader": "X-Gateway-Priority",
//!   "labelsOffEnv": "GATEWAY_LABELS",
//!   "routeEnv": "GATEWAY_BASE_URL",
//!   "routeToken": "gateway",
//!   "routeBanner": "gw route:",
//!   "hookSocketEnv": "GW_HOOK_SOCKET",
//!   "poolCache": "~/.cache/gateway-pool/health.json",
//!   "poolCacheEnv": "GATEWAY_POOL_CACHE",
//!   "cappedHarness": "claude-gw"
//! }
//! ```

use std::path::PathBuf;
use std::sync::OnceLock;

use serde::Deserialize;

/// A file to read in place of `model-gateway.json` in acpmux's home.
pub const FILE_ENV: &str = "ACPMUX_MODEL_GATEWAY";
/// The file's name in acpmux's home.
pub const FILE_NAME: &str = "model-gateway.json";

/// One deployment's gateway ([module docs](self)).
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default, rename_all = "camelCase")]
pub struct Gateway {
    /// What the status card calls it; "Model gateway" when unset.
    pub name: Option<String>,
    /// Launcher programs by file name: the gateway's own launcher and wrappers that exec it.
    pub launchers: Vec<String>,
    /// Launcher file-name prefixes (a wrapper family such as `claude-gw-pipe`).
    pub launcher_prefixes: Vec<String>,
    /// Host names whose first DNS label names the gateway.
    pub host_labels: Vec<String>,
    /// Ports that only the gateway answers on, on any host.
    pub ports: Vec<String>,
    /// Loopback ports of a relay whose every route is the gateway.
    pub loopback_ports: Vec<String>,
    /// The request header a person's chat sends its priority class in.
    pub priority_header: Option<String>,
    /// An env name whose value `0` turns the cost labels off.
    pub labels_off_env: Option<String>,
    /// The env the launcher reads its gateway URL from, for a remote chain that runs Claude
    /// Code on that URL in its place.
    pub route_env: Option<String>,
    /// The placeholder token Claude Code gets on that route (the gateway ignores it).
    pub route_token: Option<String>,
    /// A stderr line prefix the launcher prints at every start, which never explains an exit.
    pub route_banner: Option<String>,
    /// The env the launcher names its hook socket in.
    pub hook_socket_env: Option<String>,
    /// The gateway's pool-health cache file (`~/` is the home folder).
    pub pool_cache: Option<String>,
    /// An env that names the pool-health cache in place of [`Gateway::pool_cache`].
    pub pool_cache_env: Option<String>,
    /// The harness profile whose compaction is capped, suggested to a chat without a cap.
    pub capped_harness: Option<String>,
}

impl Gateway {
    /// Whether `program` (a path or a file name) is one of the gateway's launchers.
    pub fn is_launcher(&self, program: &str) -> bool {
        let base = std::path::Path::new(program.trim()).file_name().and_then(|n| n.to_str());
        base.is_some_and(|b| {
            self.launchers.iter().any(|l| l == b)
                || self.launcher_prefixes.iter().any(|p| !p.is_empty() && b.starts_with(p.as_str()))
        })
    }

    /// Whether `url` names the gateway: a host label or port of its own, or a loopback relay port.
    pub fn is_url(&self, url: &str) -> bool {
        let rest = url.trim().split_once("://").map_or(url.trim(), |(_, r)| r);
        let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
        let host = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
        let (name, port) = host.rsplit_once(':').unwrap_or((host, ""));
        let loopback = matches!(name, "127.0.0.1" | "localhost" | "[::1]");
        let label = name.split('.').next().unwrap_or("");
        (!label.is_empty() && self.host_labels.iter().any(|l| l == label))
            || (!port.is_empty() && self.ports.iter().any(|p| p == port))
            || (loopback && !port.is_empty() && self.loopback_ports.iter().any(|p| p == port))
    }

    /// The name the status card shows.
    pub fn display_name(&self) -> &str {
        self.name.as_deref().filter(|n| !n.trim().is_empty()).unwrap_or("Model gateway")
    }

    /// The pool-health cache file, if the deployment names one.
    pub fn pool_cache_path(&self) -> Option<PathBuf> {
        if let Some(env) = self.pool_cache_env.as_deref()
            && let Some(p) = std::env::var_os(env).filter(|p| !p.is_empty())
        {
            return Some(PathBuf::from(p));
        }
        let path = self.pool_cache.as_deref()?.trim();
        match path.strip_prefix("~/") {
            Some(rest) => std::env::var_os("HOME")
                .filter(|h| !h.is_empty())
                .map(|h| PathBuf::from(h).join(rest)),
            None => (!path.is_empty()).then(|| PathBuf::from(path)),
        }
    }
}

/// The file this process reads.
fn file() -> PathBuf {
    std::env::var_os(FILE_ENV)
        .filter(|p| !p.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| crate::config::home().join(FILE_NAME))
}

/// The file's text, read through `home_fs` (`home_writers_by_path_tests.rs`): a home replaced
/// after this daemon locked its own is never the one read.
fn read(path: &std::path::Path) -> std::io::Result<String> {
    use std::io::Read;
    let mut text = String::new();
    crate::home_fs::OpenOptions::new().read(true).open(path)?.read_to_string(&mut text)?;
    Ok(text)
}

/// The deployment's gateway in `text`; none when it does not parse.
pub fn parse(text: &str) -> Gateway {
    serde_json::from_str(text).unwrap_or_default()
}

/// This process's gateway: the deployment file, read once; none when there is no file.
#[cfg(not(test))]
pub fn get() -> &'static Gateway {
    static GATEWAY: OnceLock<Gateway> = OnceLock::new();
    GATEWAY.get_or_init(|| read(&file()).map(|t| parse(&t)).unwrap_or_default())
}

/// Unit tests read one fixed gateway, never the machine's file.
#[cfg(test)]
pub fn get() -> &'static Gateway {
    static GATEWAY: OnceLock<Gateway> = OnceLock::new();
    let _ = (file, read);
    GATEWAY.get_or_init(fixture)
}

/// The gateway unit tests run against.
#[cfg(test)]
pub fn fixture() -> Gateway {
    Gateway {
        name: Some("Team gateway".into()),
        launchers: vec!["gw".into(), "claude-gw".into()],
        launcher_prefixes: vec!["claude-gw-".into()],
        host_labels: vec!["model-gateway".into()],
        ports: vec!["4016".into()],
        loopback_ports: vec!["4026".into()],
        priority_header: Some("X-Subrouter-Priority".into()),
        labels_off_env: Some("GATEWAY_LABELS".into()),
        route_env: Some("GATEWAY_BASE_URL".into()),
        route_token: Some("gateway".into()),
        route_banner: Some("gw route:".into()),
        hook_socket_env: Some("GW_HOOK_SOCKET".into()),
        pool_cache: Some("~/.cache/gateway-pool/health.json".into()),
        pool_cache_env: Some("GATEWAY_POOL_CACHE".into()),
        capped_harness: Some("claude-gw".into()),
    }
}

/// Whether `program` is one of this process's gateway launchers ([`Gateway::is_launcher`]).
pub fn is_launcher(program: &str) -> bool {
    get().is_launcher(program)
}

/// Whether `url` names this process's gateway ([`Gateway::is_url`]).
pub fn is_gateway_url(url: &str) -> bool {
    get().is_url(url)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "model_gateway_tests.rs"]
mod tests;
