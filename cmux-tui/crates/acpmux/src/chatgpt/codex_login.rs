//! Sign in with ChatGPT for Codex itself: the browser OAuth login `codex login` runs, done by
//! acpmux, ending in Codex's own `$CODEX_HOME/auth.json`. It is how cmux signs Codex in, on this
//! Mac and on a Cloud machine (`agent_login`'s Codex start runs it as `acpmux` [`ARG`]).
//!
//! Ported from OpenAI Codex's login crate (https://github.com/openai/codex, `codex-rs/login`:
//! `server.rs` `run_login_server`, `bind_server`, `send_cancel_request`, `process_request`,
//! `persist_tokens_async`; `pkce.rs`; at commit 0192da5b9ba0973d6582a93de1a396e46d449cc4),
//! Copyright 2025 OpenAI, licensed under the Apache License, Version 2.0 (`LICENSE-codex` beside
//! this file; NOTICE in THIRD_PARTY_LICENSES.md, "OpenAI Codex (Sign in with ChatGPT)").
//! Changed for cmux: tokio in place of tiny_http; the authorize request, code exchange and ID
//! token validation are [`super::oauth`]'s (the JWKS-checked exchange the daemon's own Sign in
//! with ChatGPT uses); no API key is minted; the redirect is `http://localhost:<port>/auth/callback`
//! (a Cloud machine's listener is reached through the Mac's browser tab whose localhost is that
//! machine, which routes `localhost` only); the callback answers cmux's branded page in place of
//! Codex's `/success` redirect (that tab may load only the callback itself).
//!
//! The flow: bind 127.0.0.1 (and ::1, best effort) on Codex's registered port 1455, asking an
//! earlier login server there to stop (`GET /cancel`, as `codex login` does) and falling back to
//! 1457; print the authorize URL and hand it to `$BROWSER` (agent_login's shim keeps it as the
//! card's automatic page); on this sign-in's callback (its `state`), exchange the code with PKCE,
//! require a ChatGPT account, write `auth.json` owner-only, answer the page and exit 0. A
//! `GET /cancel` from a later `codex login` ends it, freeing the port. No token is printed.
//!
//! TODO(cmux): the device-code login (`codex login --device-auth`) is off for now. It stays behind
//! [`DEVICE_AUTH_ENV`] (`agent_login`) until it gets its own place in the UI again.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use tokio::io::AsyncWriteExt as _;
use tokio::net::TcpListener;

use super::oauth::{self, Page, Pending};
use super::{ATTEMPT_TTL, CALLBACK_FALLBACK_PORT, Endpoints, Failure};

/// The hidden `acpmux` argument that runs this sign-in (`cli/entry.rs`).
pub const ARG: &str = "__codex-chatgpt-login";
/// The daemon environment switch that brings back Codex's device-code login (`codex login
/// --device-auth`) in place of this browser sign-in; any value but `1` leaves it off.
pub const DEVICE_AUTH_ENV: &str = "CMUX_CODEX_DEVICE_AUTH";
/// Tests only: a stand-in program `agent_login` runs in place of `acpmux` [`ARG`].
#[cfg(test)]
pub(crate) const TEST_PROGRAM_ENV: &str = "ACPMUX_TEST_CODEX_LOGIN_PROGRAM";
/// How long one callback connection may take to send its request.
const REQUEST_WAIT: Duration = Duration::from_secs(10);
/// How often, and how long apart, an earlier login server on the port is asked to stop
/// (codex-rs/login `bind_server`).
const CANCEL_TRIES: usize = 10;
const CANCEL_PAUSE: Duration = Duration::from_millis(200);

/// Whether the device-code login is back on ([`DEVICE_AUTH_ENV`] is `1` in this daemon's env).
pub fn device_auth_enabled() -> bool {
    device_auth_enabled_by(std::env::var(DEVICE_AUTH_ENV).ok().as_deref())
}

/// [`device_auth_enabled`] for a value as read (`agent_login` reads it as the CLI would see it).
pub fn device_auth_enabled_by(value: Option<&str>) -> bool {
    value.is_some_and(|v| v.trim() == "1")
}

/// Whether `agent_login` signs `agent` in with this browser login: Codex, unless the CLI's
/// environment turns the device code back on ([`DEVICE_AUTH_ENV`]).
pub(crate) fn runs_for(agent: crate::agent_login::Agent, cli: &crate::agent_login::Cli) -> bool {
    agent == crate::agent_login::Agent::Codex
        && !device_auth_enabled_by(cli.var(DEVICE_AUTH_ENV).as_deref())
}

/// What `agent_login` runs with [`ARG`]: this binary (tests: the stand-in `cli.env` names), with
/// `CODEX_HOME` at `store`, where its `finish` reads the login.
pub(crate) fn cli(
    cli: &crate::agent_login::Cli,
    store: &Path,
) -> Result<crate::agent_login::Cli, String> {
    #[cfg(test)]
    let stand_in = cli.env.get(TEST_PROGRAM_ENV).cloned();
    #[cfg(not(test))]
    let stand_in: Option<String> = None;
    let program = match stand_in {
        Some(program) => program,
        None => std::env::current_exe()
            .map_err(|e| format!("find acpmux for the ChatGPT sign-in: {e}"))?
            .display()
            .to_string(),
    };
    let mut env = cli.env.clone();
    env.insert("CODEX_HOME".into(), store.display().to_string());
    Ok(crate::agent_login::Cli { program, globals: Vec::new(), env })
}

/// `chatgpt.device.begin`'s answer while the device code is off (TODO(cmux): it comes back with
/// [`DEVICE_AUTH_ENV`]); None when it is on.
pub(crate) fn device_refusal() -> Option<Failure> {
    (!device_auth_enabled()).then(|| {
        Failure::new(
            "device_auth_disabled",
            "ChatGPT device code sign-in is off: sign in with ChatGPT in the browser",
        )
    })
}

/// Where Codex keeps its login: `$CODEX_HOME`, else `~/.codex`.
fn codex_home() -> Option<PathBuf> {
    std::env::var_os("CODEX_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| dirs::home_dir().map(|h| h.join(".codex")))
}

/// `acpmux` [`ARG`]: the sign-in as a process of its own, so `agent_login` runs, waits on, expires
/// and stops it as it does an agent CLI's. Exit 0 once `auth.json` holds the sign-in.
pub fn main() -> anyhow::Result<()> {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    let Some(home) = codex_home() else {
        anyhow::bail!("ChatGPT sign-in failed: no home folder for Codex's login");
    };
    let outcome = runtime.block_on(async {
        let flow = Flow::bind(super::Endpoints::openai()).await?;
        println!("Sign in with ChatGPT to use Codex in cmux. Open this link:\n\n{}\n", flow.url);
        use std::io::Write as _;
        let _ = std::io::stdout().flush();
        open_in_browser(&flow.url).await;
        match tokio::time::timeout(ATTEMPT_TTL, flow.finish(&home)).await {
            Ok(result) => result,
            Err(_) => Err(Failure::new("timeout", "the sign-in was not approved in time")),
        }
    });
    match outcome {
        Ok(()) => {
            println!("Signed in with ChatGPT.");
            Ok(())
        }
        // agent_login reads the exit status (1) and this line.
        Err(failure) => anyhow::bail!("ChatGPT sign-in failed: {}", failure.code),
    }
}

/// Hands `url` to `$BROWSER` (agent_login's shim saves it and opens nothing). None set, or `true`
/// (agent_login's default for a CLI), opens nothing.
async fn open_in_browser(url: &str) {
    let Some(browser) = std::env::var_os("BROWSER").filter(|b| !b.is_empty() && b != "true") else {
        return;
    };
    let _ = tokio::process::Command::new(browser)
        .arg(url)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .await;
}

/// One bound sign-in: its listeners, secrets and authorize URL.
pub(crate) struct Flow {
    client: oauth::Client,
    v4: TcpListener,
    v6: Option<TcpListener>,
    pending: Pending,
    pub url: String,
}

/// Binds `127.0.0.1:port` (codex-rs/login `bind_server`): a port in use is first asked to stop
/// (an earlier `codex login` or this sign-in's last run answers `/cancel`), then given up for
/// Codex's registered fallback port. Port 0 (tests) takes any free one.
async fn bind(port: u16) -> Result<TcpListener, Failure> {
    if port == 0 {
        return TcpListener::bind(("127.0.0.1", 0))
            .await
            .map_err(|e| Failure::new("listener", e.to_string()));
    }
    let mut cancelled = false;
    for _ in 0..CANCEL_TRIES {
        match TcpListener::bind(("127.0.0.1", port)).await {
            Ok(listener) => return Ok(listener),
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                if !cancelled {
                    send_cancel(port).await;
                    cancelled = true;
                }
                tokio::time::sleep(CANCEL_PAUSE).await;
            }
            Err(e) => return Err(Failure::new("listener", e.to_string())),
        }
    }
    TcpListener::bind(("127.0.0.1", CALLBACK_FALLBACK_PORT)).await.map_err(|e| {
        Failure::new("port_busy", format!("another program holds both ChatGPT callback ports: {e}"))
    })
}

/// `GET /cancel` to a login server on `port` (codex-rs/login `send_cancel_request`).
async fn send_cancel(port: u16) {
    let send = async {
        let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port)).await?;
        stream
            .write_all(
                format!(
                    "GET /cancel HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
                )
                .as_bytes(),
            )
            .await?;
        let mut sink = [0u8; 256];
        let _ = tokio::io::AsyncReadExt::read(&mut stream, &mut sink).await;
        Ok::<(), std::io::Error>(())
    };
    let _ = tokio::time::timeout(Duration::from_secs(2), send).await;
}

impl Flow {
    pub(crate) async fn bind(endpoints: Endpoints) -> Result<Self, Failure> {
        let v4 = bind(endpoints.callback_port).await?;
        let port = v4.local_addr().map_err(|e| Failure::new("listener", e.to_string()))?.port();
        // `localhost` may resolve to ::1 first; a machine without IPv6 keeps 127.0.0.1 alone.
        let v6 = TcpListener::bind(("::1", port)).await.ok();
        let mut pending = Pending::new(port, None, None)?;
        pending.redirect_uri = format!("http://localhost:{port}/auth/callback");
        let client = oauth::Client::new(endpoints);
        let url = client.authorize_url(&pending)?;
        Ok(Self { client, v4, v6, pending, url })
    }

    async fn accept(&self) -> std::io::Result<tokio::net::TcpStream> {
        match &self.v6 {
            Some(v6) => tokio::select! {
                r = self.v4.accept() => r.map(|(s, _)| s),
                r = v6.accept() => r.map(|(s, _)| s),
            },
            None => self.v4.accept().await.map(|(s, _)| s),
        }
    }

    /// Serves the listener until this sign-in's callback (or a `/cancel`), writing Codex's
    /// `auth.json` under `codex_home` on success. Stray requests are answered and ignored.
    pub(crate) async fn finish(self, codex_home: &Path) -> Result<(), Failure> {
        loop {
            let mut stream =
                self.accept().await.map_err(|e| Failure::new("listener", e.to_string()))?;
            let Ok(Some(target)) =
                tokio::time::timeout(REQUEST_WAIT, oauth::read_target(&mut stream)).await
            else {
                let _ = oauth::respond(&mut stream, "400 Bad Request", "Bad request.").await;
                continue;
            };
            let Ok(url) = reqwest::Url::parse(&format!("http://localhost{target}")) else {
                let _ = oauth::respond(&mut stream, "400 Bad Request", "Bad request.").await;
                continue;
            };
            match url.path() {
                "/cancel" => {
                    let _ = oauth::respond(&mut stream, "200 OK", "Login cancelled.").await;
                    return Err(Failure::new("cancelled", "another ChatGPT sign-in took the port"));
                }
                "/auth/callback" => {}
                _ => {
                    let _ = oauth::respond(&mut stream, "404 Not Found", "Not found.").await;
                    continue;
                }
            }
            let query: HashMap<String, String> = url.query_pairs().into_owned().collect();
            if query.get("state").map(String::as_str) != Some(self.pending.state.as_str()) {
                let _ = oauth::respond(&mut stream, "400 Bad Request", "Not this sign-in.").await;
                continue;
            }
            let result = self.complete(&query, codex_home).await;
            let page = match &result {
                Ok(()) => Page::codex_signed_in(),
                Err(f) => Page::failed(&f.code),
            };
            let _ = oauth::respond_page(&mut stream, "200 OK", &page).await;
            return result;
        }
    }

    async fn complete(
        &self,
        query: &HashMap<String, String>,
        codex_home: &Path,
    ) -> Result<(), Failure> {
        if let Some(error) = query.get("error") {
            let code = if error == "access_denied" { "access_denied" } else { "authorize_failed" };
            return Err(Failure::new(code, "the authorization was not granted"));
        }
        let code = query
            .get("code")
            .filter(|c| !c.is_empty())
            .ok_or_else(|| Failure::new("no_code", "the callback carried no code"))?;
        let sign_in = self
            .client
            .exchange(
                code,
                &self.pending.verifier,
                &self.pending.redirect_uri,
                Some(&self.pending.nonce),
            )
            .await?;
        let owner = oauth::random_token(24)?;
        let auth = sign_in.codex_auth_json(&self.client.endpoints, &owner, chrono::Utc::now());
        let bytes = zeroize::Zeroizing::new(
            serde_json::to_vec_pretty(&auth)
                .map_err(|e| Failure::new("internal", e.to_string()))?,
        );
        let home = codex_home.to_owned();
        tokio::task::spawn_blocking(move || write_auth(&home, &bytes))
            .await
            .map_err(|e| Failure::new("internal", e.to_string()))?
    }
}

/// `auth.json` under `home`, owner-only and written whole (Codex's own file mode).
pub(crate) fn write_auth(home: &Path, bytes: &[u8]) -> Result<(), Failure> {
    let failed = |e: std::io::Error| Failure::new("persist_failed", e.kind().to_string());
    if !home.is_dir() {
        std::fs::create_dir_all(home).map_err(failed)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;
            std::fs::set_permissions(home, std::fs::Permissions::from_mode(0o700))
                .map_err(failed)?;
        }
    }
    crate::agent_login::write_private(&home.join("auth.json"), bytes).map_err(failed)
}
