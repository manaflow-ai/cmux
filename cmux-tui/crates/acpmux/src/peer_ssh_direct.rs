//! A peer's ssh rides one in-process connection per host: no ssh process per peer.
//!
//! Before, every ssh host a daemon reached cost an OpenSSH master (`peer_ssh_master.rs`), a
//! process that lives `CONTROL_PERSIST_SECS` past its last channel, and a host whose stream could
//! not ride the master's forward cost an `ssh -W` client as well. Leo's Mac at 22:05Z 11-29 held
//! 161 ssh processes: the process count grew with the number of peers.
//!
//! Now the daemon speaks ssh itself (russh): one TCP connection per host, held in this process,
//! and every stream to the host (the link's tunnel, a path probe) is a `direct-tcpip` channel of
//! it, every remote read (the token read, the listener read) an `exec` channel of it. 200 peers
//! are 200 sockets of one process, not 200 processes.
//!
//! What the person's ssh config says still decides the route: `ssh -G DESTINATION` (a read that
//! exits at once) names the host, port, user, identity files, agent and known_hosts files. A host
//! is checked against those known_hosts files and refused when it is not there: this never learns
//! a key and never trusts a host OpenSSH would not. Anything this does not do itself falls back
//! to OpenSSH as before, for that host: a ProxyCommand or ProxyJump route (a carrier pipe, a
//! bastion), a host key it does not find (or a host certificate), a login neither the agent nor an
//! unencrypted identity file completes, an option it does not read (BindAddress, canonical
//! names). A failed in-process attempt runs OpenSSH for that attempt, so the person sees OpenSSH's
//! own error, and a host that needs OpenSSH keeps it for `OPENSSH_FOR`.

use super::Peer;
use crate::peer::{READ_CONFIG_COMMAND, read_config_argv, ssh_errors};
use russh::client;
use russh::keys::{HashAlg, PrivateKeyWithHashAlg, PublicKeyOrCertificate};
use std::collections::HashMap;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

/// How long a host whose route this cannot take (or whose login it could not complete) stays on
/// OpenSSH before the next in-process try.
const OPENSSH_FOR: Duration = Duration::from_secs(600);

/// How long an in-process connection with no open channel stays up: as long as a master would
/// (`CONTROL_PERSIST_SECS`), so a link that drops and redials finds it.
const IDLE_FOR: Duration = Duration::from_secs(super::CONTROL_PERSIST_SECS);

/// How long one `ssh -G` read may take (it reads files; a `Match exec` may run a command).
const RESOLVE_WITHIN: Duration = Duration::from_secs(10);

/// One host's route, from `ssh -G`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Route {
    pub(crate) hostname: String,
    pub(crate) port: u16,
    pub(crate) user: String,
    /// The name known_hosts records the host under (`HostKeyAlias`, else `hostname`).
    pub(crate) key_name: String,
    pub(crate) identity_files: Vec<PathBuf>,
    pub(crate) certificate_files: Vec<PathBuf>,
    pub(crate) identities_only: bool,
    /// The agent's socket; None: no agent.
    pub(crate) agent: Option<PathBuf>,
    pub(crate) known_hosts: Vec<PathBuf>,
}

/// `ssh -G`'s answer as a route this can take; None when it names anything this does not do.
pub(crate) fn parse_route(text: &str, home: &Path, auth_sock: Option<&Path>) -> Option<Route> {
    let mut one: HashMap<&str, &str> = HashMap::new();
    let mut identity_files = Vec::new();
    let mut certificate_files = Vec::new();
    for line in text.lines() {
        let (key, value) = line.split_once(' ')?;
        let value = value.trim();
        match key {
            "identityfile" => identity_files.push(expand(value, home)),
            "certificatefile" => certificate_files.push(expand(value, home)),
            _ => {
                one.entry(key).or_insert(value);
            }
        }
    }
    // Routes OpenSSH alone takes: a proxy, a bastion, a bound source address, canonical names,
    // and any login method this does not run.
    let unsupported = [
        ("proxycommand", None),
        ("proxyjump", None),
        ("bindaddress", None),
        ("bindinterface", None),
        ("canonicalizehostname", Some("false")),
        ("pubkeyauthentication", Some("true")),
        ("hostbasedauthentication", Some("no")),
        ("addressfamily", Some("any")),
    ];
    for (key, allowed) in unsupported {
        match (one.get(key), allowed) {
            (None, _) => {}
            (Some(&"none"), None) => {}
            (Some(_), None) => return None,
            (Some(value), Some(allowed)) if *value != allowed => return None,
            _ => {}
        }
    }
    let hostname = one.get("hostname")?.to_string();
    let port = one.get("port")?.parse().ok()?;
    let user = one.get("user")?.to_string();
    let key_name = one
        .get("hostkeyalias")
        .filter(|alias| **alias != "none")
        .map_or_else(|| hostname.clone(), |alias| alias.to_string());
    let agent = match one.get("identityagent") {
        None | Some(&"SSH_AUTH_SOCK") => auth_sock.map(Path::to_path_buf),
        Some(&"none") => None,
        Some(path) => Some(expand(path, home)),
    };
    let mut known_hosts = Vec::new();
    for key in ["userknownhostsfile", "globalknownhostsfile"] {
        if let Some(files) = one.get(key) {
            known_hosts.extend(files.split_whitespace().map(|f| expand(f, home)));
        }
    }
    Some(Route {
        hostname,
        port,
        user,
        key_name,
        identity_files,
        certificate_files,
        identities_only: one.get("identitiesonly") == Some(&"yes"),
        agent,
        known_hosts,
    })
}

fn expand(path: &str, home: &Path) -> PathBuf {
    match path.strip_prefix("~/") {
        Some(rest) => home.join(rest),
        None => PathBuf::from(path),
    }
}

/// Whether `key` is the host's key in one of `files`: Some(true) known, Some(false) refused
/// (another key of the same kind is recorded, or the key is `@revoked`), None not found.
pub(crate) fn host_known(
    files: &[PathBuf],
    name: &str,
    port: u16,
    key: &russh::keys::PublicKey,
) -> Option<bool> {
    let mut known = None;
    for file in files {
        if revoked(file, key) {
            return Some(false);
        }
        match russh::keys::check_known_hosts_path(name, port, key, file) {
            Ok(true) => known = Some(true),
            Ok(false) => {}
            // KeyChanged (or an unreadable line): OpenSSH says which, and refuses.
            Err(_) => return Some(false),
        }
    }
    known
}

/// An `@revoked` line in `file` names `key`.
fn revoked(file: &Path, key: &russh::keys::PublicKey) -> bool {
    let Ok(text) = std::fs::read_to_string(file) else { return false };
    text.lines().filter_map(|line| line.trim_start().strip_prefix("@revoked")).any(|rest| {
        let mut fields = rest.split_whitespace().skip(1);
        let (Some(_), Some(base64)) = (fields.next(), fields.next()) else { return false };
        russh::keys::parse_public_key_base64(base64).is_ok_and(|recorded| recorded == *key)
    })
}

/// The handler of one connection: it trusts the host key that known_hosts records.
struct Checked {
    files: Vec<PathBuf>,
    name: String,
    port: u16,
}

impl client::Handler for Checked {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        // A host certificate (`@cert-authority`) is OpenSSH's to check.
        let PublicKeyOrCertificate::PublicKey { key, .. } = server_public_key else {
            return Ok(false);
        };
        Ok(host_known(&self.files, &self.name, self.port, key) == Some(true))
    }
}

/// Why an in-process attempt gave the host back to OpenSSH.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Miss {
    /// The route or login is one this does not take: OpenSSH for `OPENSSH_FOR`.
    Unsupported,
    /// The host was not reached (no network, a host that is down): OpenSSH for this attempt.
    Unreached,
}

/// One host's connection, shared by every peer and stream to it.
struct Conn {
    handle: client::Handle<Checked>,
    /// One per open channel (a stream or a read); the idle reaper counts them.
    open: Arc<()>,
}

#[derive(Default)]
struct Slot {
    conn: tokio::sync::Mutex<Option<Arc<Conn>>>,
}

/// The daemon's connections, by ssh program and destination.
struct Pool {
    slots: Mutex<HashMap<(OsString, String), Arc<Slot>>>,
    openssh_until: Mutex<HashMap<(OsString, String), Instant>>,
    routes: Mutex<HashMap<(OsString, String), (Instant, Option<Route>)>>,
    /// Owns each connection's idle reaper.
    scope: cmux_scope::Scope,
}

static POOL: LazyLock<Pool> = LazyLock::new(|| Pool {
    slots: Mutex::default(),
    openssh_until: Mutex::default(),
    routes: Mutex::default(),
    scope: cmux_scope::Scope::new("acpmux in-process ssh"),
});

/// Connections the pool holds now (tests and the measurement count them).
#[cfg(test)]
pub(crate) fn live_connections() -> usize {
    let slots: Vec<Arc<Slot>> =
        POOL.slots.lock().unwrap_or_else(|e| e.into_inner()).values().cloned().collect();
    slots
        .iter()
        .filter(|slot| {
            slot.conn
                .try_lock()
                .is_ok_and(|conn| conn.as_ref().is_some_and(|c| !c.handle.is_closed()))
        })
        .count()
}

/// What a remote command printed and whether it exited 0.
pub(crate) struct Output {
    pub(crate) stdout: Vec<u8>,
    pub(crate) success: bool,
}

/// A stream of a host's connection, with what keeps its channel counted as open.
pub(crate) struct DirectStream {
    pub(crate) stream: russh::ChannelStream<client::Msg>,
    pub(crate) lease: Arc<()>,
}

impl Peer {
    fn direct_key(&self) -> Option<(OsString, String)> {
        let mux = self.ssh_mux();
        if !mux.direct {
            return None;
        }
        let (destination, _) = self.ssh_parts()?;
        Some((mux.program, destination))
    }

    fn openssh_now(key: &(OsString, String)) -> bool {
        let mut until = POOL.openssh_until.lock().unwrap_or_else(|e| e.into_inner());
        match until.get(key) {
            Some(at) if *at > Instant::now() => true,
            Some(_) => {
                until.remove(key);
                false
            }
            None => false,
        }
    }

    fn keep_openssh(key: &(OsString, String)) {
        POOL.openssh_until
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(key.clone(), Instant::now() + OPENSSH_FOR);
    }

    /// The host's route from `ssh -G`, read once per `OPENSSH_FOR`.
    async fn direct_route(&self, key: &(OsString, String)) -> Option<Route> {
        if let Some((at, route)) = POOL.routes.lock().unwrap_or_else(|e| e.into_inner()).get(key)
            && at.elapsed() < OPENSSH_FOR
        {
            return route.clone();
        }
        let mut command = self.ssh_command();
        command
            .args(["-G", "--", key.1.as_str()])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        let out = tokio::time::timeout(RESOLVE_WITHIN, command.output()).await.ok()?.ok()?;
        let home = dirs::home_dir()?;
        let sock = std::env::var_os("SSH_AUTH_SOCK").map(PathBuf::from);
        let route = out
            .status
            .success()
            .then(|| parse_route(&String::from_utf8_lossy(&out.stdout), &home, sock.as_deref()))
            .flatten();
        POOL.routes
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(key.clone(), (Instant::now(), route.clone()));
        route
    }

    /// The host's connection: the one up, else a new login. Err when this takes no route to it.
    async fn direct_conn(&self) -> Result<Arc<Conn>, Miss> {
        let key = self.direct_key().ok_or(Miss::Unsupported)?;
        if Self::openssh_now(&key) {
            return Err(Miss::Unsupported);
        }
        let slot = POOL
            .slots
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry(key.clone())
            .or_default()
            .clone();
        // One login per host: streams that open at once wait for the first's.
        let mut held = slot.conn.lock().await;
        if let Some(conn) = held.as_ref().filter(|c| !c.handle.is_closed()) {
            return Ok(conn.clone());
        }
        *held = None;
        let Some(route) = self.direct_route(&key).await else {
            Self::keep_openssh(&key);
            return Err(Miss::Unsupported);
        };
        let within = Duration::from_secs(self.ssh_connect_secs());
        let conn = match tokio::time::timeout(within, log_in(&route)).await {
            Ok(Ok(handle)) => Arc::new(Conn { handle, open: Arc::new(()) }),
            Ok(Err(miss)) => {
                if miss == Miss::Unsupported {
                    Self::keep_openssh(&key);
                }
                tracing::info!(peer = %self.name, ?miss, "in-process ssh: OpenSSH takes this host");
                return Err(miss);
            }
            Err(_) => return Err(Miss::Unreached),
        };
        *held = Some(conn.clone());
        drop(held);
        reap_when_idle(slot, Arc::downgrade(&conn));
        Ok(conn)
    }

    /// A stream to `to` on the machine over the host's in-process connection; None: OpenSSH.
    pub(in crate::peer) async fn ssh_direct_stream(
        &self,
        to: std::net::SocketAddr,
    ) -> Option<DirectStream> {
        let conn = self.direct_conn().await.ok()?;
        let channel = conn
            .handle
            .channel_open_direct_tcpip(to.ip().to_string(), u32::from(to.port()), "127.0.0.1", 0)
            .await
            .ok()?;
        Some(DirectStream { stream: channel.into_stream(), lease: conn.open.clone() })
    }

    /// Run `command` on the machine over the host's in-process connection within `within`;
    /// None: OpenSSH (or a stop while it ran, which the caller sees as its own stop).
    pub(in crate::peer) async fn ssh_direct_exec(
        &self,
        command: &str,
        within: Duration,
    ) -> Option<Output> {
        let conn = self.direct_conn().await.ok()?;
        let _lease = conn.open.clone();
        let mut channel = conn.handle.channel_open_session().await.ok()?;
        channel.exec(true, command).await.ok()?;
        let read = async {
            let mut stdout = Vec::new();
            let mut status = None;
            while let Some(msg) = channel.wait().await {
                match msg {
                    russh::ChannelMsg::Data { data } => stdout.extend_from_slice(&data),
                    russh::ChannelMsg::ExitStatus { exit_status } => status = Some(exit_status),
                    russh::ChannelMsg::ExitSignal { .. } => status = Some(255),
                    _ => {}
                }
            }
            Output { stdout, success: status == Some(0) }
        };
        tokio::time::timeout(within, read).await.ok()
    }
}

impl Peer {
    /// `remote_tokens`' read of the machine's config and tokens: over the host's in-process
    /// connection, else an OpenSSH process. A stop ends it.
    pub(in crate::peer) async fn remote_read_config(&self, host: &str) -> Result<Output, String> {
        let direct = tokio::select! {
            out = self.ssh_direct_exec(READ_CONFIG_COMMAND, self.timings.connect) => out,
            _ = self.stop_signal.notified() => {
                // Put the permit back for `run` and `serve`, which wait on it too.
                self.stop_signal.notify_one();
                return Err("peer stopped".to_owned());
            }
        };
        match direct {
            // The read ends with the token `cat`, which fails when there is no token: only an
            // empty answer is a failed read.
            Some(out) if out.stdout.is_empty() && !out.success => {
                Err(format!("ssh to {host} failed (the remote read exited non-zero)"))
            }
            Some(out) => Ok(out),
            None => self.remote_read_openssh(host).await,
        }
    }

    /// `remote_read_config` over an OpenSSH process: its output, or the failure it names.
    async fn remote_read_openssh(&self, host: &str) -> Result<Output, String> {
        let mut command = self.ssh_command();
        command
            .args(read_config_argv(host, self.ssh_connect_secs()))
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true);
        let login =
            self.begin_ssh_login(&command).await.map_err(|e| format!("read remote config: {e}"))?;
        let mut child = command.spawn().map_err(|e| format!("read remote config: {e}"))?;
        let errors = ssh_errors::Capture::start(child.stderr.take());
        if let Some(login) = login {
            login.wait(self, &mut child).await.map_err(|e| format!("read remote config: {e}"))?;
        }
        let read = tokio::time::timeout(self.timings.connect, child.wait_with_output());
        // A stop ends the read (its ssh is killed on drop), so no tunnel follows it.
        let out = tokio::select! {
            out = read => out,
            _ = self.stop_signal.notified() => {
                // Put the permit back for `run` and `serve`, which wait on it too.
                self.stop_signal.notify_one();
                return Err("peer stopped".to_owned());
            }
        };
        let out = out
            .map_err(|_| {
                format!(
                    "reading the remote config timed out after {}s",
                    self.timings.connect.as_secs()
                )
            })?
            .map_err(|e| format!("read remote config: {e}"))?;
        // The read ends with the token `cat`, which fails when there is no
        // token: only an empty answer is a failed ssh.
        if out.stdout.is_empty() && !out.status.success() {
            let reason = errors.finish().await;
            self.note_ssh_failure(reason);
            return Err(ssh_errors::describe(
                format!("ssh to {host} failed ({})", out.status),
                reason,
            ));
        }
        Ok(Output { stdout: out.stdout, success: out.status.success() })
    }
}

/// Close the host's connection once no channel has used it for `IDLE_FOR`.
fn reap_when_idle(slot: Arc<Slot>, conn: std::sync::Weak<Conn>) {
    // Owned by the pool's scope, which lives as long as the daemon (check-spawn-owner).
    POOL.scope.spawn(async move {
        let mut idle_since: Option<Instant> = None;
        loop {
            tokio::time::sleep(IDLE_FOR.min(Duration::from_secs(30))).await;
            let Some(live) = conn.upgrade() else { return };
            if live.handle.is_closed() {
                return;
            }
            // The pool's own reference and this one.
            if Arc::strong_count(&live.open) > 1 {
                idle_since = None;
                continue;
            }
            let since = *idle_since.get_or_insert_with(Instant::now);
            if since.elapsed() < IDLE_FOR {
                continue;
            }
            let mut held = slot.conn.lock().await;
            if held.as_ref().is_some_and(|c| Arc::ptr_eq(c, &live)) {
                *held = None;
            }
            drop(held);
            let _ = live.handle.disconnect(russh::Disconnect::ByApplication, "", "").await;
            return;
        }
    });
}

/// Connect and log in on `route`: the agent's keys, then the identity files OpenSSH would offer.
async fn log_in(route: &Route) -> Result<client::Handle<Checked>, Miss> {
    let config = Arc::new(client::Config {
        keepalive_interval: Some(Duration::from_secs(crate::peer::SSH_ALIVE_INTERVAL_SECS)),
        keepalive_max: crate::peer::SSH_ALIVE_COUNT_MAX as usize,
        nodelay: true,
        ..Default::default()
    });
    let checked = Checked {
        files: route.known_hosts.clone(),
        name: route.key_name.clone(),
        port: route.port,
    };
    let socket = tokio::net::TcpStream::connect((route.hostname.as_str(), route.port))
        .await
        .map_err(|_| Miss::Unreached)?;
    let _ = socket.set_nodelay(true);
    let mut handle = match client::connect_stream(config, socket, checked).await {
        Ok(handle) => handle,
        // A refused host key (unknown, changed, a certificate) is OpenSSH's to explain.
        Err(russh::Error::UnknownKey) => return Err(Miss::Unsupported),
        Err(_) => return Err(Miss::Unreached),
    };
    let rsa = handle.best_supported_rsa_hash().await.ok().flatten().flatten();
    if authenticate(&mut handle, route, rsa).await {
        Ok(handle)
    } else {
        let _ = handle.disconnect(russh::Disconnect::ByApplication, "", "").await;
        Err(Miss::Unsupported)
    }
}

async fn authenticate(
    handle: &mut client::Handle<Checked>,
    route: &Route,
    rsa: Option<HashAlg>,
) -> bool {
    let user = route.user.as_str();
    // The public halves OpenSSH would offer from files, for IdentitiesOnly.
    let file_keys: Vec<russh::keys::PublicKey> = route
        .identity_files
        .iter()
        .filter_map(|f| russh::keys::load_public_key(pub_path(f)).ok())
        .collect();
    #[cfg(unix)]
    if let Some(sock) = &route.agent
        && let Ok(mut agent) = russh::keys::agent::client::AgentClient::connect_uds(sock).await
        && let Ok(identities) = agent.request_identities().await
    {
        for identity in identities {
            use russh::keys::agent::AgentIdentity;
            let ok = match identity {
                AgentIdentity::PublicKey { key, .. } => {
                    if route.identities_only && !file_keys.contains(&key) {
                        continue;
                    }
                    let hash = key.algorithm().is_rsa().then_some(rsa).flatten();
                    handle.authenticate_publickey_with(user, key, hash, &mut agent).await
                }
                AgentIdentity::Certificate { certificate, .. } => {
                    if route.identities_only {
                        continue;
                    }
                    handle.authenticate_certificate_with(user, certificate, rsa, &mut agent).await
                }
            };
            if ok.is_ok_and(|r| r.success()) {
                return true;
            }
        }
    }
    for file in &route.identity_files {
        // An encrypted key needs its passphrase, which only OpenSSH (with BatchMode off) asks.
        let Ok(key) = russh::keys::load_secret_key(file, None) else { continue };
        let key = Arc::new(key);
        let mut cert_path = file.as_os_str().to_owned();
        cert_path.push("-cert.pub");
        let certs = route.certificate_files.iter().cloned().chain([PathBuf::from(cert_path)]);
        for cert in certs.filter_map(|c| russh::keys::load_openssh_certificate(c).ok()) {
            if cert.public_key() == key.public_key().key_data()
                && handle
                    .authenticate_openssh_cert(user, key.clone(), cert)
                    .await
                    .is_ok_and(|r| r.success())
            {
                return true;
            }
        }
        let with_hash = PrivateKeyWithHashAlg::new(key, rsa);
        if handle.authenticate_publickey(user, with_hash).await.is_ok_and(|r| r.success()) {
            return true;
        }
    }
    false
}

fn pub_path(file: &Path) -> PathBuf {
    let mut path = file.as_os_str().to_owned();
    path.push(".pub");
    PathBuf::from(path)
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "peer_ssh_direct_tests.rs"]
mod tests;
