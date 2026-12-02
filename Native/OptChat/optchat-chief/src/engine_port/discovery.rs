//! How the Chief finds the cmux engine it drives (contract:
//! `.cmux-scratch/t3opus/handoffs/E-to-D.md`).
//!
//! The app's `EngineHost` starts one engine per app instance and writes an
//! endpoint file, mode 0600, that names where it listens and a bearer token
//! scoped `orchestration:read orchestration:operate`:
//!
//! ```json
//! {"version":1,"wsUrl":"ws://127.0.0.1:3773","token":"...","expiresAt":"2026-12-01T12:00:00Z","pid":123}
//! ```
//!
//! The Chief looks, in order, at:
//! 1. `CMUX_ENGINE_ENDPOINT_FILE` (the app sets it on the default Chief's host;
//!    tests and headless runs set it too);
//! 2. `$CMUX_CHIEF_HOME/state/engine-endpoint.json` (the per-build Chief home
//!    the daemon already gives every Chief it starts, beside `state/app.sock`);
//! 3. `CMUX_ENGINE_WS_URL` with `CMUX_ENGINE_TOKEN_FILE` (a file holding only
//!    the token): headless development and the end-to-end check.
//!
//! The token never travels in the environment, so a Chief turn (a child
//! process with the Chief's environment) cannot read it from there. The file
//! is read again at every connect: the app rewrites it with a fresh token
//! before the old one expires, and a restarted engine writes a new port.

use std::path::{Path, PathBuf};

use serde_json::Value;

use super::wire::Endpoint;

/// The env var naming the endpoint file.
pub const ENDPOINT_FILE_ENV: &str = "CMUX_ENGINE_ENDPOINT_FILE";
/// The endpoint file's name under `<chief home>/state`.
pub const ENDPOINT_FILE_NAME: &str = "engine-endpoint.json";
/// Headless: the engine's ws base URL.
pub const WS_URL_ENV: &str = "CMUX_ENGINE_WS_URL";
/// Headless: a file holding only the bearer token.
pub const TOKEN_FILE_ENV: &str = "CMUX_ENGINE_TOKEN_FILE";

/// Where the endpoint comes from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Source {
    File(PathBuf),
    Headless { ws_url: String, token_file: PathBuf },
}

impl Source {
    /// The source this process uses, if any is configured or present.
    pub fn from_env() -> Option<Source> {
        let var = |k: &str| std::env::var(k).ok().filter(|v| !v.trim().is_empty());
        if let Some(file) = var(ENDPOINT_FILE_ENV) {
            return Some(Source::File(PathBuf::from(file)));
        }
        if let Some(home) = var("CMUX_CHIEF_HOME") {
            let file = Path::new(&home).join("state").join(ENDPOINT_FILE_NAME);
            if file.is_file() {
                return Some(Source::File(file));
            }
        }
        match (var(WS_URL_ENV), var(TOKEN_FILE_ENV)) {
            (Some(ws_url), Some(token_file)) => Some(Source::Headless {
                ws_url,
                token_file: PathBuf::from(token_file),
            }),
            _ => None,
        }
    }

    /// The source a host of Chief home `home` waits on: the configured one
    /// ([`Source::from_env`]), else the endpoint file the app writes once its
    /// engine is ready: under `$CMUX_CHIEF_HOME` when set (a brain the daemon
    /// starts runs in a home below it, `<chief home>/c/<id>`), else `home`'s.
    pub fn for_home(home: &Path) -> Source {
        Source::from_env().unwrap_or_else(|| {
            let root = std::env::var_os("CMUX_CHIEF_HOME")
                .filter(|v| !v.is_empty())
                .map_or_else(|| home.to_owned(), PathBuf::from);
            Source::File(root.join("state").join(ENDPOINT_FILE_NAME))
        })
    }

    /// The endpoint file this source names when it is missing (None: present,
    /// or not a file source).
    pub fn file_missing(&self) -> Option<&Path> {
        match self {
            Source::File(path) if !path.is_file() => Some(path),
            _ => None,
        }
    }

    /// Reads the endpoint now.
    pub fn read(&self) -> Result<Endpoint, String> {
        match self {
            Source::File(path) => read_file(path),
            Source::Headless { ws_url, token_file } => {
                let token = std::fs::read_to_string(token_file)
                    .map_err(|e| format!("reading {}: {e}", token_file.display()))?
                    .trim()
                    .to_owned();
                if token.is_empty() {
                    return Err(format!("{} holds no token", token_file.display()));
                }
                Ok(Endpoint {
                    ws_base: ws_base(ws_url)?,
                    token,
                })
            }
        }
    }

    pub fn describe(&self) -> String {
        match self {
            Source::File(path) => path.display().to_string(),
            Source::Headless { ws_url, .. } => ws_url.clone(),
        }
    }
}

fn read_file(path: &Path) -> Result<Endpoint, String> {
    let text = std::fs::read_to_string(path)
        .map_err(|e| format!("reading the engine endpoint {}: {e}", path.display()))?;
    let value: Value = serde_json::from_str(&text)
        .map_err(|e| format!("the engine endpoint {} is not JSON: {e}", path.display()))?;
    if value.get("version").and_then(Value::as_u64) != Some(1) {
        return Err(format!(
            "the engine endpoint {} has an unknown version",
            path.display()
        ));
    }
    let url = value
        .get("wsUrl")
        .and_then(Value::as_str)
        .ok_or_else(|| format!("the engine endpoint {} names no wsUrl", path.display()))?;
    let token = value
        .get("token")
        .and_then(Value::as_str)
        .filter(|t| !t.is_empty())
        .ok_or_else(|| format!("the engine endpoint {} holds no token", path.display()))?;
    Ok(Endpoint {
        ws_base: ws_base(url)?,
        token: token.to_owned(),
    })
}

/// `http(s)://` or `ws(s)://` host and port, without a path.
fn ws_base(url: &str) -> Result<String, String> {
    let url = url.trim().trim_end_matches('/');
    let base = if let Some(rest) = url.strip_prefix("http://") {
        format!("ws://{rest}")
    } else if let Some(rest) = url.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if url.starts_with("ws://") || url.starts_with("wss://") {
        url.to_owned()
    } else {
        return Err(format!("the engine URL {url:?} is not ws:// or http://"));
    };
    // A full RPC URL is accepted too.
    Ok(base
        .split_once("/ws")
        .map_or(base.clone(), |(b, _)| b.to_owned()))
}
