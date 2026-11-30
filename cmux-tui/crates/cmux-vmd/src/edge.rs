//! Edge rules: a VM's HTTPS calls to a few named domains go through this daemon, which adds
//! headers the guest never holds (a gateway token, a machine credential) and forwards them.
//!
//! This is the shape the managed provider gives AutoCloud machines today, so the platform's rules
//! (cmux-platform `EdgeTlsRule`: domain, destination, header transform) need no change:
//!
//! - The guest resolves each rule's domain to its gateway, `172.16.0.1`, through an `/etc/hosts`
//!   block written over vsock (`cmux-vmd-guest`), and trusts this host's edge CA (the system
//!   store, plus `NODE_EXTRA_CA_CERTS` for node).
//! - In the VM's namespace, TCP to `172.16.0.1:443` from `tap0` is sent (DNAT) to the slot's
//!   host-side veth address on [`EDGE_PORT`], where one listener per VM accepts. The host's input
//!   chain admits that port only from the slot's own namespace address on the slot's own veth,
//!   and the listener checks both ends of the connection again: a VM is known by the veth its
//!   connection arrived on, never by anything it sends. Egress stays as the VM's policy says.
//! - The proxy ends TLS with a leaf for the SNI name, only when that name is one of this VM's
//!   rule domains, signed by the host's edge CA (key 0600 under `<root>/edge`, made on first
//!   start). Per request it drops every copy of the rule's header names the guest sent, adds the
//!   rule's values, and sends the request over TLS (verified against the OS roots) to the rule's
//!   destination. Bodies stream both ways (SSE, chunked), and an upgrade (websocket) is joined
//!   end to end.
//!
//! A rule's header values are credentials: they are kept 0600, never logged, and `Debug` hides them.

use std::collections::{BTreeMap, HashMap};
use std::convert::Infallible;
use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result};
use bytes::Bytes;
use http::{HeaderMap, HeaderName, HeaderValue, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Full, combinators::BoxBody};
use hyper::body::Incoming;
use hyper::client::conn::http1::SendRequest;
use hyper::service::service_fn;
use hyper_util::rt::{TokioIo, TokioTimer};
use serde::{Deserialize, Serialize};
use tokio::net::{TcpListener, TcpStream};
use tokio_rustls::{LazyConfigAcceptor, TlsConnector};

use cmux_vault_egress::Authority;

use crate::net::{GATEWAY_IP, Slot};

/// Whether VM `vm` still holds slot `n`: a listener stops serving once it does not.
pub type Alive = Arc<dyn Fn(&str, u16) -> bool + Send + Sync>;

/// One guest connection's kept upstream: the authority it dials and its sender.
type Upstream = Arc<tokio::sync::Mutex<Option<(String, SendRequest<Incoming>)>>>;

/// The host-side port each VM's edge listener takes on its slot's veth address.
pub const EDGE_PORT: u16 = 15443;
/// The guest port that reaches the proxy (on the gateway address).
pub const GUEST_PORT: u16 = 443;
pub const MAX_RULES: usize = 8;
pub const MAX_HEADERS: usize = 32;
pub const MAX_HEADER_VALUE: usize = 4096;
/// The edge CA's subject: not the vault egress CA, and a kept certificate with another is not ours.
const CA_NAME: &str = "cmux-vmd edge (this host's VMs only)";
const CA_DAYS: i64 = 397;
/// Where the guest keeps the CA (Debian's `update-ca-certificates` reads this directory).
pub const GUEST_CA_PATH: &str = "/usr/local/share/ca-certificates/cmux-vmd-edge.crt";
const HOSTS_BEGIN: &str = "# cmux-vmd edge rules begin";
const HOSTS_END: &str = "# cmux-vmd edge rules end";

const TLS_TIMEOUT: Duration = Duration::from_secs(15);
const DIAL_TIMEOUT: Duration = Duration::from_secs(10);
const HEADER_TIMEOUT: Duration = Duration::from_secs(30);
/// Connections one VM may hold open through its proxy.
const MAX_CONNECTIONS: usize = 256;

/// Headers a rule may not set: they frame the connection or the request, not the call.
const RESERVED: &[&str] = &[
    "host",
    "connection",
    "content-length",
    "transfer-encoding",
    "te",
    "trailer",
    "upgrade",
    "keep-alive",
    "proxy-connection",
    "proxy-authorization",
    "proxy-authenticate",
];

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Destination {
    pub host: String,
    /// `u32` so an out-of-range port is refused by validation, not as unreadable JSON.
    pub port: u32,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EdgeRule {
    pub domain: String,
    pub destination: Destination,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
}

impl std::fmt::Debug for EdgeRule {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let names: Vec<&str> = self.headers.keys().map(String::as_str).collect();
        f.debug_struct("EdgeRule")
            .field("domain", &self.domain)
            .field(
                "destination",
                &format_args!("{}:{}", self.destination.host, self.destination.port),
            )
            .field("headers", &names)
            .finish()
    }
}

/// A lowercase DNS name of two or more labels (`[a-z0-9-]`, no label starting or ending in `-`).
pub fn valid_domain(s: &str) -> bool {
    s.len() <= 253
        && s.split('.').count() >= 2
        && s.split('.').all(|l| {
            !l.is_empty()
                && l.len() <= 63
                && !l.starts_with('-')
                && !l.ends_with('-')
                && l.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        })
}

/// A destination host: a DNS name (any case, one label allowed) or an IP literal.
fn valid_destination_host(s: &str) -> bool {
    if s.parse::<IpAddr>().is_ok() {
        return true;
    }
    s.len() <= 253
        && s.split('.').all(|l| {
            !l.is_empty()
                && l.len() <= 63
                && !l.starts_with('-')
                && !l.ends_with('-')
                && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

/// RFC 9110 token characters, lowercase only.
fn valid_header_name(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 256
        && s.bytes().all(|b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || b"!#$%&'*+-.^_`|~".contains(&b)
        })
}

fn valid_header_value(s: &str) -> bool {
    s.len() <= MAX_HEADER_VALUE && !s.contains(['\r', '\n']) && HeaderValue::from_str(s).is_ok()
}

impl EdgeRule {
    /// Why this rule is refused, if it is. Never quotes a header value.
    pub fn validate(&self) -> Result<(), String> {
        if !valid_domain(&self.domain) {
            return Err(format!("edge rule domain {:?} is not a lowercase DNS name", self.domain));
        }
        if !valid_destination_host(&self.destination.host) {
            return Err(format!("edge rule {} destination host is not a host name", self.domain));
        }
        if !(1..=65535).contains(&self.destination.port) {
            return Err(format!("edge rule {} destination port is not 1-65535", self.domain));
        }
        if self.headers.len() > MAX_HEADERS {
            return Err(format!("edge rule {} has more than {MAX_HEADERS} headers", self.domain));
        }
        for (name, value) in &self.headers {
            if !valid_header_name(name) {
                return Err(format!(
                    "edge rule {} header name {name:?} is not a lowercase token",
                    self.domain
                ));
            }
            if RESERVED.contains(&name.as_str()) || name.starts_with("proxy-") {
                return Err(format!("edge rule {} may not set header {name}", self.domain));
            }
            if !valid_header_value(value) {
                return Err(format!(
                    "edge rule {} header {name} value has CR/LF or a control character, or is over {MAX_HEADER_VALUE} bytes",
                    self.domain
                ));
            }
        }
        Ok(())
    }

    /// The `Host` an upstream sees: the destination, with its port unless 443.
    fn upstream_authority(&self) -> String {
        let host = &self.destination.host;
        let host = if host.contains(':') { format!("[{host}]") } else { host.clone() };
        if self.destination.port == 443 {
            host
        } else {
            format!("{host}:{}", self.destination.port)
        }
    }
}

/// A create's rules: each valid, at most [`MAX_RULES`], no domain twice.
pub fn validate_rules(rules: &[EdgeRule]) -> Result<(), String> {
    if rules.len() > MAX_RULES {
        return Err(format!("at most {MAX_RULES} edge rules"));
    }
    let mut seen = std::collections::BTreeSet::new();
    for r in rules {
        r.validate()?;
        if !seen.insert(r.domain.as_str()) {
            return Err(format!("edge rule domain {} appears twice", r.domain));
        }
    }
    Ok(())
}

/// Replace the rule for `rule.domain` in `rules`: `Ok(false)`, changing nothing, when there is
/// none. A PUT never adds a domain: a VM's domains are the ones its create named, which are the
/// ones its guest resolves to the proxy.
pub fn put_rule(rules: &mut [EdgeRule], rule: EdgeRule) -> Result<bool, String> {
    rule.validate()?;
    let Some(slot) = rules.iter_mut().find(|r| r.domain == rule.domain) else {
        return Ok(false);
    };
    *slot = rule;
    Ok(true)
}

/// The guest's request as the destination gets it: every copy of the rule's header names the
/// guest sent is gone, the rule's values are in, and `Host` names the destination.
pub fn rewrite_headers(headers: &mut HeaderMap, rule: &EdgeRule) {
    for (name, value) in &rule.headers {
        let (Ok(name), Ok(value)) =
            (HeaderName::from_bytes(name.as_bytes()), HeaderValue::from_str(value))
        else {
            continue;
        };
        headers.remove(&name);
        let mut value = value;
        value.set_sensitive(true);
        headers.insert(name, value);
    }
    if let Ok(host) = HeaderValue::from_str(&rule.upstream_authority()) {
        headers.insert(header::HOST, host);
    }
}

/// Whether a connection that `local` accepted from `peer` is `slot`'s own: from the slot's
/// namespace address, to the slot's host-side address on the edge port.
pub fn from_slot(slot: &Slot, peer: SocketAddr, local: SocketAddr) -> bool {
    let (Ok(ns), Ok(host)) = (slot.ns_ip().parse::<Ipv4Addr>(), slot.host_ip().parse::<Ipv4Addr>())
    else {
        return false;
    };
    peer.ip() == IpAddr::V4(ns) && local.ip() == IpAddr::V4(host) && local.port() == EDGE_PORT
}

/// The guest's `Host` (or URI authority) names `sni`, on the default port or none.
fn same_authority(req: &Request<Incoming>, sni: &str) -> bool {
    let given = req
        .headers()
        .get(header::HOST)
        .and_then(|h| h.to_str().ok())
        .map(str::to_owned)
        .or_else(|| req.uri().authority().map(|a| a.as_str().to_owned()));
    let Some(given) = given else { return true };
    let given = given.to_ascii_lowercase();
    let host = given.strip_suffix(":443").unwrap_or(&given);
    host == sni
}

/// Write `data` at `path` mode 0600 (through a temporary file and a rename).
fn write_private(path: &Path, data: &[u8]) -> io::Result<()> {
    use std::io::Write as _;
    use std::os::unix::fs::OpenOptionsExt as _;
    let tmp = path.with_extension("tmp");
    let _ = std::fs::remove_file(&tmp);
    let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
    f.write_all(data)?;
    f.sync_all()?;
    std::fs::rename(&tmp, path)
}

/// The host's edge CA under `dir`: the kept one, or a new one (kept 0600) when there is none or
/// it is not ours or near its end.
pub fn load_or_make_ca(dir: &Path) -> Result<Authority> {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::create_dir_all(dir).with_context(|| format!("create {}", dir.display()))?;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    let (key_path, cert_path) = (dir.join("ca.key"), dir.join("ca.pem"));
    if let (Ok(key), Ok(cert)) =
        (std::fs::read_to_string(&key_path), std::fs::read_to_string(&cert_path))
    {
        let key = zeroize::Zeroizing::new(key);
        match Authority::from_kept_named(CA_NAME, &key, &cert) {
            Ok(ca) => return Ok(ca),
            Err(why) => {
                eprintln!("cmux-vmd: edge CA not reused ({}); making a new one", why.code());
            }
        }
    }
    let ca = Authority::generate_named(CA_NAME, CA_DAYS).context("make the edge CA")?;
    write_private(&key_path, ca.key_pem().as_bytes()).context("keep the edge CA key")?;
    write_private(&cert_path, ca.pem().as_bytes()).context("keep the edge CA certificate")?;
    Ok(ca)
}

/// The script (run by `/bin/sh -s` in the guest, root) that points `domains` at the gateway in
/// `/etc/hosts` (one marked block, replaced each time), installs the CA written at
/// [`GUEST_CA_PATH`] into the system store, and offers it to node. A user's own
/// `NODE_EXTRA_CA_CERTS` wins.
pub fn guest_script(domains: &[&str]) -> String {
    // Domains are validated lowercase DNS names: nothing in them a shell or awk reads specially.
    let lines: String = domains.iter().map(|d| format!("{GATEWAY_IP} {d}\n")).collect();
    format!(
        r#"set -eu
tmp=$(mktemp /etc/.hosts.cmux-vmd.XXXXXX)
{{ awk '$0=="{HOSTS_BEGIN}"{{skip=1;next}} $0=="{HOSTS_END}"{{skip=0;next}} !skip' /etc/hosts 2>/dev/null || true
printf '%s\n' '{HOSTS_BEGIN}'
printf '%s' '{lines}'
printf '%s\n' '{HOSTS_END}'; }} > "$tmp"
chmod 0644 "$tmp"
mv "$tmp" /etc/hosts
if command -v update-ca-certificates >/dev/null 2>&1; then
  update-ca-certificates >/dev/null 2>&1
elif command -v trust >/dev/null 2>&1; then
  trust anchor --store {GUEST_CA_PATH}
else
  echo "no CA store tool (update-ca-certificates or trust)" >&2
  exit 3
fi
mkdir -p /etc/profile.d
printf '%s\n' 'export NODE_EXTRA_CA_CERTS="${{NODE_EXTRA_CA_CERTS:-{GUEST_CA_PATH}}}"' > /etc/profile.d/cmux-vmd-edge.sh
grep -q '^NODE_EXTRA_CA_CERTS=' /etc/environment 2>/dev/null || echo 'NODE_EXTRA_CA_CERTS={GUEST_CA_PATH}' >> /etc/environment
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  systemctl show-environment 2>/dev/null | grep -q '^NODE_EXTRA_CA_CERTS=' || systemctl set-environment NODE_EXTRA_CA_CERTS={GUEST_CA_PATH} || true
fi
"#
    )
}

type Body = BoxBody<Bytes, hyper::Error>;

fn status(code: StatusCode, reason: &'static str) -> Response<Body> {
    let mut r = Response::new(
        Full::new(Bytes::from_static(reason.as_bytes())).map_err(|never| match never {}).boxed(),
    );
    *r.status_mut() = code;
    r.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("text/plain"));
    r
}

fn is_upgrade(headers: &HeaderMap) -> bool {
    headers
        .get(header::CONNECTION)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.split(',').any(|t| t.trim().eq_ignore_ascii_case("upgrade")))
        && headers.contains_key(header::UPGRADE)
}

/// The host's edge proxy: every VM's rules, the CA, and one listener per VM with rules.
pub struct Edge {
    dir: PathBuf,
    ca: Authority,
    upstream: Arc<rustls::ClientConfig>,
    rules: Mutex<HashMap<String, Vec<EdgeRule>>>,
    /// Slot -> (VM id, its listener).
    listeners: Mutex<HashMap<u16, (String, tokio::task::AbortHandle)>>,
    scope: cmux_scope::Scope,
}

impl std::fmt::Debug for Edge {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Edge(..)")
    }
}

impl Edge {
    /// Open `<root>/edge`: the CA (made on first start) and the kept rules.
    pub fn open(root: &Path) -> Result<Arc<Self>> {
        let upstream =
            cmux_vault_egress::upstream_tls_from_os().context("load the OS trust roots")?;
        Self::open_with(root, upstream)
    }

    pub fn open_with(root: &Path, upstream: Arc<rustls::ClientConfig>) -> Result<Arc<Self>> {
        let dir = root.join("edge");
        let ca = load_or_make_ca(&dir)?;
        std::fs::create_dir_all(dir.join("rules"))?;
        let mut rules = HashMap::new();
        for e in std::fs::read_dir(dir.join("rules"))?.flatten() {
            let path = e.path();
            let Some(vm) = path.file_stem().and_then(|s| s.to_str()).map(str::to_owned) else {
                continue;
            };
            if path.extension().is_none_or(|x| x != "json") {
                continue;
            }
            match std::fs::read(&path).map(|b| serde_json::from_slice::<Vec<EdgeRule>>(&b)) {
                Ok(Ok(list)) => {
                    rules.insert(vm, list);
                }
                _ => eprintln!("cmux-vmd: edge rules for {vm} unreadable; skipped"),
            }
        }
        Ok(Arc::new(Self {
            dir,
            ca,
            upstream,
            rules: Mutex::new(rules),
            listeners: Mutex::new(HashMap::new()),
            scope: cmux_scope::Scope::new("cmux-vmd edge"),
        }))
    }

    fn lock_rules(&self) -> std::sync::MutexGuard<'_, HashMap<String, Vec<EdgeRule>>> {
        self.rules.lock().unwrap_or_else(|p| p.into_inner())
    }

    pub fn ca_pem(&self) -> &str {
        self.ca.pem()
    }

    pub fn vms(&self) -> Vec<String> {
        self.lock_rules().keys().cloned().collect()
    }

    pub fn rules(&self, vm: &str) -> Vec<EdgeRule> {
        self.lock_rules().get(vm).cloned().unwrap_or_default()
    }

    fn rule_for(&self, vm: &str, domain: &str) -> Option<EdgeRule> {
        self.lock_rules().get(vm)?.iter().find(|r| r.domain == domain).cloned()
    }

    fn keep(&self, vm: &str, rules: &[EdgeRule]) -> io::Result<()> {
        let data = serde_json::to_vec(rules).map_err(io::Error::other)?;
        write_private(&self.dir.join("rules").join(format!("{vm}.json")), &data)
    }

    /// Keep `rules` as `vm`'s whole set (validated by the caller).
    pub fn set_rules(&self, vm: &str, rules: Vec<EdgeRule>) -> io::Result<()> {
        self.keep(vm, &rules)?;
        self.lock_rules().insert(vm.to_owned(), rules);
        Ok(())
    }

    /// Replace `vm`'s rule for `rule.domain`: `Ok(false)`, changing nothing, when it has none.
    pub fn put(&self, vm: &str, rule: EdgeRule) -> Result<bool, String> {
        let mut all = self.lock_rules();
        let Some(mut list) = all.get(vm).cloned() else {
            rule.validate()?;
            return Ok(false);
        };
        if !put_rule(&mut list, rule)? {
            return Ok(false);
        }
        self.keep(vm, &list).map_err(|e| format!("keep the edge rules: {e}"))?;
        all.insert(vm.to_owned(), list);
        Ok(true)
    }

    /// Drop `vm`'s rules and listener (its VM is gone).
    pub fn forget(&self, vm: &str) {
        self.lock_rules().remove(vm);
        let _ = std::fs::remove_file(self.dir.join("rules").join(format!("{vm}.json")));
        let mut l = self.listeners.lock().unwrap_or_else(|p| p.into_inner());
        l.retain(|_, (owner, task)| {
            if owner == vm {
                task.abort();
                false
            } else {
                true
            }
        });
    }

    /// Start `vm`'s listener on `slot` (replacing any listener the slot had). `alive` says whether
    /// the VM still holds the slot; once it does not, the listener ends.
    pub async fn listen(self: &Arc<Self>, vm: &str, slot: &Slot, alive: Alive) -> Result<()> {
        let addr: Ipv4Addr = slot.host_ip().parse()?;
        if let Some((_, old)) =
            self.listeners.lock().unwrap_or_else(|p| p.into_inner()).remove(&slot.n)
        {
            old.abort();
        }
        let listener = bind_retry(SocketAddr::from((addr, EDGE_PORT))).await?;
        let task = self.scope.spawn_named(
            "edge-listener",
            Arc::clone(self).accept(vm.to_owned(), slot.clone(), listener, alive),
        );
        self.listeners
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .insert(slot.n, (vm.to_owned(), task.abort_handle()));
        Ok(())
    }

    async fn accept(self: Arc<Self>, vm: String, slot: Slot, listener: TcpListener, alive: Alive) {
        let permits = Arc::new(tokio::sync::Semaphore::new(MAX_CONNECTIONS));
        loop {
            let (tcp, peer) = match listener.accept().await {
                Ok(x) => x,
                Err(e) if e.raw_os_error() == Some(24) || e.raw_os_error() == Some(23) => {
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    continue;
                }
                Err(_) => continue,
            };
            if !alive(&vm, slot.n) {
                return;
            }
            let Ok(local) = tcp.local_addr() else { continue };
            if !from_slot(&slot, peer, local) {
                continue;
            }
            let Ok(permit) = Arc::clone(&permits).try_acquire_owned() else { continue };
            let edge = Arc::clone(&self);
            let vm = vm.clone();
            let _conn = self.scope.spawn_named("edge-connection", async move {
                let _permit = permit;
                edge.connection(vm, tcp).await;
            });
        }
    }

    /// One guest connection: TLS for a rule domain of `vm`'s, then its requests.
    pub async fn connection<S>(self: Arc<Self>, vm: String, tcp: S)
    where
        S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    {
        let acceptor = LazyConfigAcceptor::new(rustls::server::Acceptor::default(), tcp);
        let Ok(Ok(start)) = tokio::time::timeout(TLS_TIMEOUT, acceptor).await else { return };
        let Some(sni) = start.client_hello().server_name().map(str::to_ascii_lowercase) else {
            return;
        };
        if self.rule_for(&vm, &sni).is_none() {
            return;
        }
        let Ok(config) = self.ca.server_config(&sni) else { return };
        let Ok(Ok(tls)) = tokio::time::timeout(TLS_TIMEOUT, start.into_stream(config)).await else {
            return;
        };
        let upstream: Upstream = Arc::default();
        let edge = Arc::clone(&self);
        let service = service_fn(move |req| {
            let (edge, vm, sni, upstream) =
                (Arc::clone(&edge), vm.clone(), sni.clone(), Arc::clone(&upstream));
            async move { Ok::<_, Infallible>(edge.forward(&vm, &sni, req, &upstream).await) }
        });
        let _ = hyper::server::conn::http1::Builder::new()
            .timer(TokioTimer::new())
            .header_read_timeout(HEADER_TIMEOUT)
            .serve_connection(TokioIo::new(tls), service)
            .with_upgrades()
            .await;
    }

    async fn dial(&self, rule: &EdgeRule) -> io::Result<SendRequest<Incoming>> {
        let port = u16::try_from(rule.destination.port).map_err(io::Error::other)?;
        let host = rule.destination.host.as_str();
        let tcp = tokio::time::timeout(DIAL_TIMEOUT, TcpStream::connect((host, port)))
            .await
            .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))??;
        let _ = tcp.set_nodelay(true);
        let name =
            rustls::pki_types::ServerName::try_from(host.to_owned()).map_err(io::Error::other)?;
        let tls = tokio::time::timeout(
            TLS_TIMEOUT,
            TlsConnector::from(Arc::clone(&self.upstream)).connect(name, tcp),
        )
        .await
        .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))??;
        let (sender, conn) = hyper::client::conn::http1::handshake(TokioIo::new(tls))
            .await
            .map_err(io::Error::other)?;
        let _conn = self.scope.spawn_named("edge-upstream", async move {
            let _ = conn.with_upgrades().await;
        });
        Ok(sender)
    }

    async fn forward(
        &self,
        vm: &str,
        sni: &str,
        mut req: Request<Incoming>,
        upstream: &tokio::sync::Mutex<Option<(String, SendRequest<Incoming>)>>,
    ) -> Response<Body> {
        // The rule as it is now: a PUT (a token refresh) applies to the next request.
        let Some(rule) = self.rule_for(vm, sni) else {
            return status(StatusCode::MISDIRECTED_REQUEST, "no edge rule for this host\n");
        };
        if !same_authority(&req, sni) {
            return status(StatusCode::MISDIRECTED_REQUEST, "Host is not the TLS name\n");
        }
        rewrite_headers(req.headers_mut(), &rule);
        let upgrade = is_upgrade(req.headers());
        // Origin form: hyper's server gives origin form already, but an absolute URI is the guest's.
        if let Some(pq) = req.uri().path_and_query().cloned()
            && let Ok(uri) = http::Uri::builder().path_and_query(pq).build()
        {
            *req.uri_mut() = uri;
        }
        let key = rule.upstream_authority();
        let mut sender = {
            let mut held = upstream.lock().await;
            match held.take() {
                Some((k, s)) if !upgrade && k == key && s.is_ready() => s,
                _ => match self.dial(&rule).await {
                    Ok(s) => s,
                    Err(_) => {
                        return status(StatusCode::BAD_GATEWAY, "edge destination unreachable\n");
                    }
                },
            }
        };
        let client_upgrade = upgrade.then(|| hyper::upgrade::on(&mut req));
        let mut resp = match sender.send_request(req).await {
            Ok(r) => r,
            Err(_) => return status(StatusCode::BAD_GATEWAY, "edge destination failed\n"),
        };
        if resp.status() == StatusCode::SWITCHING_PROTOCOLS {
            if let Some(client) = client_upgrade {
                let server = hyper::upgrade::on(&mut resp);
                let _pipe = self.scope.spawn_named("edge-upgrade", async move {
                    let (Ok(client), Ok(server)) = tokio::join!(client, server) else { return };
                    let (mut a, mut b) = (TokioIo::new(client), TokioIo::new(server));
                    let _ = tokio::io::copy_bidirectional(&mut a, &mut b).await;
                });
            }
        } else if !upgrade {
            *upstream.lock().await = Some((key, sender));
        }
        resp.map(BodyExt::boxed)
    }
}

/// Bind `addr`, retrying briefly: a slot's veth address appears as the slot is built.
async fn bind_retry(addr: SocketAddr) -> io::Result<TcpListener> {
    let mut last = None;
    for _ in 0..20 {
        match TcpListener::bind(addr).await {
            Ok(l) => return Ok(l),
            Err(e) => last = Some(e),
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Err(last.unwrap_or_else(|| io::Error::other("bind failed")))
}

#[cfg(test)]
#[path = "edge_tests.rs"]
mod tests;
