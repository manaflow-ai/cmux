//! The LocalApp origin: the app's own agent pane on this machine, which the
//! session pool serves. Every WebSocket connection is remote-origin
//! (`Origin::Web`) unless ALL of these hold:
//!
//! 1. the listener is bound to a loopback address only, and the peer
//!    address is loopback;
//! 2. the connection's first frame is `initialize` carrying this launch's
//!    LocalApp token in `_meta.acpmux.localAppToken`, compared in constant
//!    time. The token is 32 random bytes made at every daemon start, kept
//!    only in `ACPMUX_HOME/run/localapp.token` (mode 0600, created with
//!    `O_EXCL`), never returned by any RPC, never sent to or stored by a
//!    peer, a relay or `acpmux host setup`;
//! 3. the WebSocket `Origin` header is exactly the bundled page's origin
//!    (`cmux-agent://pane`) or an explicit `--allow-dev-origin` value, one
//!    header, never a wildcard;
//! 4. an absent `Origin` header is never local: local clients that are not
//!    browsers use the unix socket. Peer daemons, ssh tunnels and relays
//!    send none, so they stay remote-origin even with the token.
//!
//! The app's bundled pane is never left remote-origin for a connection's whole life because it
//! read no token or another launch's: its connection is closed, with this launch's token put
//! back in its file first, so the app connects again and reads it ([`LocalAppAuth::closes_unproved_pane`]).

use std::net::SocketAddr;
use std::path::{Path, PathBuf};

/// Where the LocalApp token of `home` lives.
pub fn token_path(home: &Path) -> PathBuf {
    home.join("run").join("localapp.token")
}

/// The `_meta.acpmux` field the first frame carries the token in.
pub const TOKEN_FIELD: &str = "localAppToken";

/// This launch's LocalApp token and the page origins it may come from.
pub struct LocalAppAuth {
    token: String,
    page_origins: Vec<String>,
    path: PathBuf,
    /// The bundled pane's hellos without this launch's token, since the last one with it.
    unproved: std::sync::Mutex<Unproved>,
}

/// A run of the bundled pane's hellos that did not carry this launch's token.
#[derive(Default)]
struct Unproved {
    count: u32,
    first: Option<std::time::Instant>,
    last: Option<std::time::Instant>,
}

/// An unproved pane is closed, to connect again, for at least this long and this many hellos
/// in one run; past both it is served as remote-origin, so an app that can never read the
/// token (no home, an unreadable file) still gets a connection instead of closes without end.
const UNPROVED_CLOSE_FOR: std::time::Duration = std::time::Duration::from_secs(10);
const UNPROVED_CLOSES: u32 = 5;
/// A run ends when no unproved hello came for this long (or one with the token did).
const UNPROVED_QUIET: std::time::Duration = std::time::Duration::from_secs(10);

/// What a hello from the page lacked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PaneFault {
    /// No first frame, or one with no token.
    NoToken,
    /// A token, but not this launch's.
    OtherLaunch,
}

impl std::fmt::Display for PaneFault {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::NoToken => "with no LocalApp token",
            Self::OtherLaunch => "with another launch's LocalApp token",
        })
    }
}

/// What [`LocalAppAuth::restore_file`] found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TokenFile {
    /// The file holds this launch's token.
    Intact,
    /// It was gone or held another token: this launch's is in it again.
    Restored,
    /// It could not be written.
    Failed(String),
}

impl std::fmt::Display for TokenFile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Intact => f.write_str("intact"),
            Self::Restored => f.write_str("was gone or another launch's: put back"),
            Self::Failed(e) => write!(f, "could not be put back: {e}"),
        }
    }
}

/// What one WebSocket connection presented.
pub struct Hello<'a> {
    /// The listener's bound address.
    pub listener: SocketAddr,
    pub peer: SocketAddr,
    /// Every `Origin` header value of the upgrade request.
    pub origins: &'a [String],
    /// The first text frame, if one arrived.
    pub first_frame: Option<&'a str>,
}

impl LocalAppAuth {
    /// Make this launch's token: remove any file a previous launch left
    /// (never following a link), then create it fresh with `O_EXCL` and mode
    /// 0600 in a private `run` directory. `page_origins` are the bundled
    /// page's origin and the explicit `--allow-dev-origin` values.
    pub fn create(home: &Path, page_origins: &[String]) -> anyhow::Result<Self> {
        let path = token_path(home);
        let token = create_secret(&path)?;
        let page_origins =
            page_origins.iter().filter_map(|o| cmux_local_auth::parse_origin(o)).collect();
        Ok(Self { token, page_origins, path, unproved: std::sync::Mutex::default() })
    }

    /// Whether `hello` is the app's bundled pane, the token aside: loopback and exactly
    /// [`super::AGENT_PANE_ORIGIN`], which only the app's own socket sends. A
    /// `--allow-dev-origin` page is not: a browser tab cannot read the token file.
    pub fn from_bundled_pane(&self, hello: &Hello<'_>) -> bool {
        let pane = cmux_local_auth::parse_origin(super::AGENT_PANE_ORIGIN);
        hello.listener.ip().is_loopback()
            && hello.peer.ip().is_loopback()
            && matches!(hello.origins, [one] if pane.is_some() && cmux_local_auth::parse_origin(one) == pane)
    }

    /// What a hello that is not the local app lacked.
    pub fn pane_fault(&self, hello: &Hello<'_>) -> PaneFault {
        let presented = hello
            .first_frame
            .and_then(|f| serde_json::from_str::<serde_json::Value>(f).ok())
            .is_some_and(|v| {
                v.pointer(&format!("/params/_meta/acpmux/{TOKEN_FIELD}"))
                    .and_then(serde_json::Value::as_str)
                    .is_some_and(|t| !t.is_empty())
            });
        if presented { PaneFault::OtherLaunch } else { PaneFault::NoToken }
    }

    /// This launch's token back in its file when the file is gone or holds another token, so
    /// the app's next read finds the one this daemon accepts.
    pub fn restore_file(&self) -> TokenFile {
        if read_secret(&self.path)
            .is_some_and(|t| cmux_local_auth::tokens_match(t.trim(), &self.token))
        {
            return TokenFile::Intact;
        }
        match write_secret(&self.path, &self.token) {
            Ok(()) => TokenFile::Restored,
            Err(e) => TokenFile::Failed(format!("{e:#}")),
        }
    }

    /// A hello carried this launch's token: the run of unproved ones is over.
    pub fn pane_proved(&self) {
        *self.unproved.lock().unwrap_or_else(|e| e.into_inner()) = Unproved::default();
    }

    /// Whether the bundled pane's hello without this launch's token is closed, so the app
    /// connects again and reads the token file anew (true), or served as remote-origin (false).
    /// Closed, unless the same run already had [`UNPROVED_CLOSES`] closes over
    /// [`UNPROVED_CLOSE_FOR`]: that app cannot read the token at all. A file just put back
    /// (`restored`) starts a new run: the app's next read differs.
    pub fn closes_unproved_pane(&self, restored: bool) -> bool {
        self.closes_unproved_pane_at(restored, std::time::Instant::now())
    }

    fn closes_unproved_pane_at(&self, restored: bool, now: std::time::Instant) -> bool {
        let mut run = self.unproved.lock().unwrap_or_else(|e| e.into_inner());
        let quiet =
            run.last.is_none_or(|last| now.saturating_duration_since(last) > UNPROVED_QUIET);
        if restored || quiet {
            *run = Unproved::default();
        }
        let first = *run.first.get_or_insert(now);
        run.last = Some(now);
        run.count += 1;
        !(run.count > UNPROVED_CLOSES && now.saturating_duration_since(first) >= UNPROVED_CLOSE_FOR)
    }

    /// Whether `hello` is the local app: every condition in the module docs.
    pub fn is_local_app(&self, hello: &Hello<'_>) -> bool {
        self.from_page(hello) && hello.first_frame.is_some_and(|f| self.frame_has_token(f))
    }

    /// Loopback and the page's own origin, the token aside: a hello that is the pane unless its
    /// token is missing or another launch's. Only for the log line that names such a pane.
    pub fn from_page(&self, hello: &Hello<'_>) -> bool {
        let loopback = hello.listener.ip().is_loopback() && hello.peer.ip().is_loopback();
        let origin = match hello.origins {
            [one] => cmux_local_auth::parse_origin(one)
                .is_some_and(|o| self.page_origins.iter().any(|p| p == &o)),
            _ => false,
        };
        loopback && origin
    }

    fn frame_has_token(&self, frame: &str) -> bool {
        let Ok(v) = serde_json::from_str::<serde_json::Value>(frame) else { return false };
        v.get("method").and_then(serde_json::Value::as_str) == Some(crate::rpc::method::INITIALIZE)
            && v.pointer(&format!("/params/_meta/acpmux/{TOKEN_FIELD}"))
                .and_then(serde_json::Value::as_str)
                .is_some_and(|t| cmux_local_auth::tokens_match(t, &self.token))
    }

    /// The file this launch's token is in (removed when the daemon stops).
    pub fn path(&self) -> &Path {
        &self.path
    }
}

/// Write a new 32-byte random token to `path` (in `home/run`, a private
/// directory): remove any file a previous launch left (never following a
/// link), then create it with `O_EXCL`, `O_NOFOLLOW` and mode 0600. Returns
/// the token as hex.
#[cfg(unix)]
pub(crate) fn create_secret(path: &Path) -> anyhow::Result<String> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes)
        .map_err(|e| anyhow::anyhow!("the OS random generator for {}: {e}", path.display()))?;
    let token: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    write_secret(path, &token)?;
    Ok(token)
}

/// `token` as the only content of `path`: any file there is removed (never following a link),
/// then it is created with `O_EXCL`, `O_NOFOLLOW` and mode 0600.
#[cfg(unix)]
fn write_secret(path: &Path, token: &str) -> anyhow::Result<()> {
    use std::io::Write;
    if let Some(dir) = path.parent() {
        crate::agent_host::ensure_private_dir(dir)?;
    }
    match crate::home_fs::remove_file(path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(anyhow::anyhow!("remove stale {}: {e}", path.display())),
    }
    let mut f = crate::home_fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
        .map_err(|e| anyhow::anyhow!("create {}: {e}", path.display()))?;
    // Not synced: a new token every launch, removed at stop, read only while this daemon runs;
    // after a power loss the next launch makes another. A sync here held the start's serve on a
    // slow disk (hundreds of ms each, for this and the peer token).
    f.write_all(token.as_bytes())?;
    Ok(())
}

/// The secret in `path`, never read through a link; None when there is none to read.
#[cfg(unix)]
fn read_secret(path: &Path) -> Option<String> {
    use std::io::Read;
    let mut f = crate::home_fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
        .ok()?;
    let mut text = String::new();
    // A token is 64 characters: anything much longer is not one.
    f.by_ref().take(4096).read_to_string(&mut text).ok()?;
    Some(text)
}

/// Windows: the secret in `path`; None when there is none to read.
#[cfg(windows)]
fn read_secret(path: &Path) -> Option<String> {
    std::fs::read_to_string(path).ok()
}

/// Windows: as on Unix, with an owner-only access list for the private
/// folder and the file (created new, never through a link).
#[cfg(windows)]
pub(crate) fn create_secret(path: &Path) -> anyhow::Result<String> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes)
        .map_err(|e| anyhow::anyhow!("the OS random generator for {}: {e}", path.display()))?;
    let token: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    write_secret(path, &token)?;
    Ok(token)
}

/// Windows: `token` as the only content of `path`, created new and owner-only.
#[cfg(windows)]
fn write_secret(path: &Path, token: &str) -> anyhow::Result<()> {
    use std::io::Write;
    if let Some(dir) = path.parent() {
        crate::agent_host::ensure_private_dir(dir)?;
    }
    match crate::home_fs::remove_file(path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(anyhow::anyhow!("remove stale {}: {e}", path.display())),
    }
    let mut f = crate::owner_only::create_new(path)
        .map_err(|e| anyhow::anyhow!("create {}: {e}", path.display()))?;
    // Not synced: a new token every launch, removed at stop, read only while this daemon runs;
    // after a power loss the next launch makes another. A sync here held the start's serve on a
    // slow disk (hundreds of ms each, for this and the peer token).
    f.write_all(token.as_bytes())?;
    Ok(())
}

/// `frame` without the token field, so the token never reaches the
/// protocol handler, a log or a reply.
pub fn strip_token(frame: &str) -> String {
    let Ok(mut v) = serde_json::from_str::<serde_json::Value>(frame) else {
        return frame.to_owned();
    };
    let removed = v
        .pointer_mut("/params/_meta/acpmux")
        .and_then(serde_json::Value::as_object_mut)
        .and_then(|m| m.remove(TOKEN_FIELD))
        .is_some();
    if removed { v.to_string() } else { frame.to_owned() }
}

/// Request fields that would shape a preset's harness command. The local
/// app names a preset by id only (`session/new {preset}`); with a preset,
/// any of these is refused, like a Web client's preset that shapes one.
const SHAPING_FIELDS: &[&str] = &[
    "args",
    "systemPrompt",
    "system_prompt",
    "env",
    "route",
    "argv",
    "command",
    "harness",
    "harnessCommand",
];

/// Whether a `session/new` names a preset.
pub(super) fn names_preset(params: &serde_json::Value, meta: Option<&serde_json::Value>) -> bool {
    meta.and_then(|m| m.get("preset")).is_some_and(|p| !p.is_null())
        || params.get("preset").is_some_and(|p| !p.is_null())
}

/// The cwd a LocalApp preset session runs in: the caller's path must be
/// absolute and resolve to an existing directory; the harness gets the
/// canonical path (symlinks resolved, no `..`), never the caller's string.
pub(super) async fn canonical_cwd(
    given: &std::path::Path,
) -> Result<std::path::PathBuf, crate::rpc::RpcError> {
    let refused = || {
        crate::rpc::RpcError::invalid_params(
            "the local app starts a preset by its id only; cwd is refused (not an existing directory)",
        )
    };
    if !given.is_absolute() {
        return Err(refused());
    }
    let canonical = tokio::fs::canonicalize(given).await.map_err(|_| refused())?;
    match tokio::fs::metadata(&canonical).await {
        Ok(m) if m.is_dir() => Ok(canonical),
        _ => Err(refused()),
    }
}

pub(super) fn preset_by_id_only(
    params: &serde_json::Value,
    meta: Option<&serde_json::Value>,
) -> Result<(), crate::rpc::RpcError> {
    if !names_preset(params, meta) {
        return Ok(());
    }
    for field in SHAPING_FIELDS {
        if params.get(*field).is_some() || meta.is_some_and(|m| m.get(*field).is_some()) {
            return Err(crate::rpc::RpcError::invalid_params(format!(
                "the local app starts a preset by its id only; {field} is refused"
            )));
        }
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::{names_preset, preset_by_id_only};
    use serde_json::json;

    #[test]
    fn null_meta_preset_does_not_mask_top_level_preset() {
        let null_meta = json!({"preset": null});
        let malformed_meta = json!({"preset": 123});
        let string_meta = json!({"preset": "review"});
        let meta_with_shaping = json!({"preset": null, "harness": "fake"});

        for (params, meta) in [
            (json!({"preset": "review", "args": ["--x"]}), Some(&null_meta)),
            (json!({"preset": 123, "args": ["--x"]}), Some(&null_meta)),
            (json!({"preset": "review", "args": ["--x"]}), Some(&malformed_meta)),
            (json!({"preset": "review"}), Some(&meta_with_shaping)),
            (json!({"preset": "review", "args": ["--x"]}), None),
            (json!({"args": ["--x"]}), Some(&string_meta)),
            (json!({"preset": null, "args": ["--x"]}), Some(&string_meta)),
        ] {
            assert!(
                names_preset(&params, meta),
                "expected names_preset=true for params={params} meta={meta:?}"
            );
            let res = preset_by_id_only(&params, meta);
            assert!(
                res.is_err(),
                "expected preset_by_id_only refusal for params={params} meta={meta:?}"
            );
            if let Err(err) = res {
                assert_eq!(err.code, -32602, "params={params} meta={meta:?}: {err:?}");
                assert!(
                    err.message.contains("by its id only"),
                    "params={params} meta={meta:?}: {err:?}"
                );
            }
        }

        for (params, meta) in [
            (json!({"preset": "review"}), Some(&null_meta)),
            (json!({"preset": "review"}), None),
            (json!({}), Some(&string_meta)),
        ] {
            assert!(names_preset(&params, meta));
            let res = preset_by_id_only(&params, meta);
            assert!(
                res.is_ok(),
                "unexpected refusal for clean preset params={params} meta={meta:?}: {res:?}"
            );
        }

        for (params, meta) in [
            (json!({"args": ["--x"]}), None),
            (json!({"preset": null, "args": ["--x"]}), None),
            (json!({"args": ["--x"]}), Some(&null_meta)),
            (json!({"preset": null, "args": ["--x"]}), Some(&null_meta)),
        ] {
            assert!(
                !names_preset(&params, meta),
                "expected names_preset=false for params={params} meta={meta:?}"
            );
            let res = preset_by_id_only(&params, meta);
            assert!(
                res.is_ok(),
                "unexpected refusal for non-preset params={params} meta={meta:?}: {res:?}"
            );
        }
    }
}
