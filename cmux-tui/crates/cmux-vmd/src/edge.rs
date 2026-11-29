//! Per-VM TLS edge rules (cmux-platform `Contract.ts` `EdgeTlsRule`): the host answers each rule's
//! domain for its guest, adds the rule's headers and forwards the request upstream, so a token the
//! platform hands the host (a model or platform route's bearer) never enters the guest.
//!
//! ```text
//! guest  https://<domain>/path  ->  /etc/hosts: <domain> = 172.16.0.1 (the VM's gateway)
//!   netns  dnat 172.16.0.1:443 -> <slot host_ip>:EDGE_PORT  (net.rs)
//!   host   this edge: TLS with a leaf for <domain> from the host's CA, the VM from the peer address
//!          (the slot's veth), the rule from the TLS server name, + the rule's headers
//!   -> https://<destination.host>:443/path   (Host as the guest sent it)
//! ```
//!
//! The guest learns the domains and the host CA (written over the guest agent before the create
//! answers), never a header value: [`guest_setup`] takes only the domains and the CA, and the
//! seeded-secret test (`tests/edge_seeded.rs`) checks both the guest side and the forwarded request.
//! Rules live in `<root>/edge/<vm_id>.json` (0600, beside the CA), outside the machine's own
//! directory, so a snapshot or fork never carries them: a fork of a VM with rules gets none.

use std::collections::{BTreeMap, HashMap};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited, combinators::UnsyncBoxBody};
use hyper::body::Incoming;
use hyper::{Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use rcgen::{
    BasicConstraints, CertificateParams, DnType, ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair,
    KeyUsagePurpose,
};
use rustls::ServerConfig;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// Host port the namespace's 443 is steered to (net.rs opens it to slot veths only).
pub const EDGE_PORT: u16 = 17443;
/// Rules per VM.
pub const MAX_RULES: usize = 16;
const MAX_HEADERS: usize = 16;
/// Largest request body the edge buffers on its way upstream.
const MAX_BODY: usize = 32 * 1024 * 1024;
/// The guest's marker on what [`guest_setup`] writes.
const MARK: &str = "cmux-vmd-edge";
pub const GUEST_CA_PATH: &str = "/usr/local/share/ca-certificates/cmux-vmd-edge.crt";

/// Where a rule forwards to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Destination {
    pub host: String,
    pub port: u16,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Transform {
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
}

/// `EdgeTlsRule` as the platform sends it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
/// Also takes the platform's flattened `OwnHostEdgeRule` (`{domain, destination, headers}`, no
/// action: an allow).
pub struct EdgeTlsRule {
    #[serde(default = "allow")]
    pub action: String,
    pub domain: String,
    #[serde(default)]
    pub source: serde_json::Value,
    pub destination: Destination,
    #[serde(default)]
    pub transform: Vec<Transform>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, String>,
}

fn allow() -> String {
    "allow".to_owned()
}

/// One checked rule: where `domain` goes and the headers added on the way.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rule {
    pub domain: String,
    pub destination: Destination,
    pub headers: BTreeMap<String, String>,
}

impl std::fmt::Debug for Rule {
    // Header values are credentials: only their names are ever printed.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Rule")
            .field("domain", &self.domain)
            .field("destination", &self.destination)
            .field("headers", &self.headers.keys().collect::<Vec<_>>())
            .finish()
    }
}

impl Rule {
    /// Check a platform rule: action `allow`, port 443, DNS names, plain headers.
    pub fn from_contract(r: &EdgeTlsRule) -> Result<Self> {
        if r.action != "allow" {
            bail!("edge rule action must be \"allow\"");
        }
        let mut headers: BTreeMap<String, String> =
            r.headers.iter().map(|(k, v)| (k.to_ascii_lowercase(), v.clone())).collect();
        for t in &r.transform {
            for (k, v) in &t.headers {
                headers.insert(k.to_ascii_lowercase(), v.clone());
            }
        }
        Self::new(&r.domain, r.destination.clone(), headers)
    }

    pub fn new(
        domain: &str,
        destination: Destination,
        headers: BTreeMap<String, String>,
    ) -> Result<Self> {
        let domain = domain.to_ascii_lowercase();
        if !valid_dns_name(&domain) {
            bail!("edge rule domain {domain:?} is not a DNS name");
        }
        let host = destination.host.to_ascii_lowercase();
        if !valid_dns_name(&host) || host == "localhost" || host.ends_with(".localhost") {
            bail!("edge rule destination {host:?} is not a public DNS name");
        }
        if destination.port != 443 {
            bail!("edge rule destination port must be 443");
        }
        if headers.len() > MAX_HEADERS {
            bail!("at most {MAX_HEADERS} headers per edge rule");
        }
        let mut lower = BTreeMap::new();
        for (k, v) in headers {
            let k = k.to_ascii_lowercase();
            if !valid_header_name(&k) || HOP.contains(&k.as_str()) || k == "host" {
                bail!("edge rule header {k:?} is not allowed");
            }
            if v.len() > 8192 || !v.bytes().all(|c| c == b'\t' || (b' '..=b'~').contains(&c)) {
                bail!("edge rule header {k:?} has a bad value");
            }
            lower.insert(k, v);
        }
        Ok(Self { domain, destination: Destination { host, port: 443 }, headers: lower })
    }
}

/// Check a create's rules: each valid, at most [`MAX_RULES`], one per domain.
pub fn check_rules(rules: &[EdgeTlsRule]) -> Result<Vec<Rule>> {
    if rules.len() > MAX_RULES {
        bail!("at most {MAX_RULES} edge rules per VM");
    }
    let mut out: Vec<Rule> = Vec::new();
    for r in rules {
        let rule = Rule::from_contract(r)?;
        if out.iter().any(|o| o.domain == rule.domain) {
            bail!("two edge rules for {}", rule.domain);
        }
        out.push(rule);
    }
    Ok(out)
}

/// Lowercase labels of `[a-z0-9-]`, at least two, not an IP literal.
fn valid_dns_name(s: &str) -> bool {
    s.len() <= 253
        && s.parse::<IpAddr>().is_err()
        && s.split('.').count() >= 2
        && s.split('.').all(|l| {
            !l.is_empty()
                && l.len() <= 63
                && !l.starts_with('-')
                && !l.ends_with('-')
                && l.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
        })
        && !s.rsplit('.').next().is_some_and(|tld| tld.bytes().all(|c| c.is_ascii_digit()))
}

fn valid_header_name(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes().all(|c| c.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&c))
}

/// Hop-by-hop headers, never forwarded either way.
const HOP: &[&str] = &[
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "proxy-connection",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "content-length",
];

/// The shell script that makes a guest use the edge: its domains point at the VM's gateway and it
/// trusts the host CA. It takes the domains and the CA only, so no header value can reach it.
pub fn guest_setup(domains: &[String], ca_pem: &str) -> String {
    let fp = fingerprint(ca_pem);
    let hosts = if domains.is_empty() {
        String::new()
    } else {
        format!(
            "printf '%s\\n' '{} {} # {MARK}' >> /etc/hosts\n",
            crate::net::GATEWAY_IP,
            domains.join(" ")
        )
    };
    format!(
        r#"set -e
tmp=$(mktemp)
grep -v '# {MARK}$' /etc/hosts > "$tmp" || true
cat "$tmp" > /etc/hosts
rm -f "$tmp"
{hosts}mkdir -p /usr/local/share/ca-certificates
cat > {GUEST_CA_PATH} <<'{MARK}-pem'
{pem}{MARK}-pem
chmod 644 {GUEST_CA_PATH}
for bundle in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do
  [ -f "$bundle" ] || continue
  grep -q '# {MARK} {fp}' "$bundle" || {{ printf '# {MARK} {fp}\n'; cat {GUEST_CA_PATH}; }} >> "$bundle"
done
touch /etc/environment
grep -q '^NODE_EXTRA_CA_CERTS=' /etc/environment || echo 'NODE_EXTRA_CA_CERTS={GUEST_CA_PATH}' >> /etc/environment
if command -v systemctl >/dev/null 2>&1; then systemctl set-environment NODE_EXTRA_CA_CERTS={GUEST_CA_PATH} 2>/dev/null || true; fi
"#,
        pem = if ca_pem.ends_with('\n') { ca_pem.to_owned() } else { format!("{ca_pem}\n") },
    )
}

fn fingerprint(pem: &str) -> String {
    Sha256::digest(pem.as_bytes()).iter().take(8).map(|b| format!("{b:02x}")).collect()
}

/// The slot whose namespace address (`10.201.x.y`, net.rs `Slot::ns_ip`) is `ip`.
pub fn slot_of_peer(ip: IpAddr) -> Option<u16> {
    let IpAddr::V4(v4) = ip else { return None };
    let [a, b, c, d] = v4.octets();
    if (a, b) != (10, 201) {
        return None;
    }
    let base = u32::from(c) * 256 + u32::from(d);
    (base % 4 == 2).then(|| u16::try_from(base / 4).ok()).flatten()
}

/// Which VM a connection from this address belongs to.
pub type PeerLookup = Arc<dyn Fn(IpAddr) -> Option<String> + Send + Sync>;

/// The host CA, the rule store and the terminator.
pub struct Edge {
    dir: PathBuf,
    ca_pem: String,
    issuer: Issuer<'static, KeyPair>,
    rules: Mutex<HashMap<String, Vec<Rule>>>,
    leaves: Mutex<HashMap<String, Arc<ServerConfig>>>,
    client: reqwest::Client,
}

fn ca_params() -> Result<CertificateParams> {
    let mut params = CertificateParams::new(Vec::<String>::new())?;
    params.distinguished_name.push(DnType::CommonName, "cmux-vmd edge CA");
    params.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
    params.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    Ok(params)
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

fn write_private(path: &Path, data: &[u8]) -> Result<()> {
    use std::io::Write as _;
    use std::os::unix::fs::OpenOptionsExt as _;
    let tmp = path.with_extension("tmp");
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)
        .with_context(|| format!("write {}", tmp.display()))?;
    f.write_all(data)?;
    f.sync_data()?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

impl Edge {
    /// Load (or make, once) the host CA and every VM's rules from `dir`.
    pub fn open(dir: PathBuf) -> Result<Arc<Self>> {
        let _ = rustls::crypto::ring::default_provider().install_default();
        std::fs::create_dir_all(&dir)?;
        std::fs::set_permissions(&dir, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
        let (cert_path, key_path) = (dir.join("ca.pem"), dir.join("ca.key"));
        // The issuer is the CA's subject, key usages and key: rebuilt from the same params, so a
        // restart signs leaves the guest's copy of the CA still verifies.
        let params = ca_params()?;
        let (ca_pem, key) =
            match (std::fs::read_to_string(&cert_path), std::fs::read_to_string(&key_path)) {
                (Ok(pem), Ok(key)) => (pem, KeyPair::from_pem(&key).context("edge CA key")?),
                _ => {
                    let key = KeyPair::generate()?;
                    let pem = params.self_signed(&key)?.pem();
                    write_private(&key_path, key.serialize_pem().as_bytes())?;
                    write_private(&cert_path, pem.as_bytes())?;
                    (pem, key)
                }
            };
        let issuer = Issuer::new(params, key);
        let mut rules = HashMap::new();
        for entry in std::fs::read_dir(&dir)?.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some(vm) = name.strip_suffix(".rules.json") else { continue };
            match std::fs::read(entry.path())
                .map_err(anyhow::Error::from)
                .and_then(|b| Ok(serde_json::from_slice::<Vec<Rule>>(&b)?))
            {
                Ok(r) => {
                    rules.insert(vm.to_owned(), r);
                }
                Err(e) => eprintln!("cmux-vmd: edge rules of {vm} unreadable: {e:#}"),
            }
        }
        let client = cmux_egress::client_builder("cmux_vmd::edge")
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(10))
            .build()
            .context("edge http client")?;
        Ok(Arc::new(Self {
            dir,
            ca_pem,
            issuer,
            rules: Mutex::new(rules),
            leaves: Mutex::new(HashMap::new()),
            client,
        }))
    }

    pub fn ca_pem(&self) -> &str {
        &self.ca_pem
    }

    fn rules_path(&self, vm: &str) -> PathBuf {
        self.dir.join(format!("{vm}.rules.json"))
    }

    fn persist(&self, vm: &str, rules: &[Rule]) -> Result<()> {
        if rules.is_empty() {
            let _ = std::fs::remove_file(self.rules_path(vm));
            return Ok(());
        }
        write_private(&self.rules_path(vm), &serde_json::to_vec(rules)?)
    }

    /// Set `vm`'s rules (replacing any it had).
    pub fn set(&self, vm: &str, rules: Vec<Rule>) -> Result<()> {
        for r in &rules {
            cmux_egress::allow_named(&r.destination.host);
        }
        self.persist(vm, &rules)?;
        let mut all = lock(&self.rules);
        if rules.is_empty() {
            all.remove(vm);
        } else {
            all.insert(vm.to_owned(), rules);
        }
        Ok(())
    }

    /// Replace `vm`'s rule for `rule.domain` in place; false when it has none.
    pub fn replace(&self, vm: &str, rule: Rule) -> Result<bool> {
        let mut all = lock(&self.rules);
        let Some(list) = all.get_mut(vm) else { return Ok(false) };
        let Some(slot) = list.iter_mut().find(|r| r.domain == rule.domain) else {
            return Ok(false);
        };
        cmux_egress::allow_named(&rule.destination.host);
        *slot = rule;
        let list = list.clone();
        drop(all);
        self.persist(vm, &list)?;
        Ok(true)
    }

    pub fn forget(&self, vm: &str) {
        lock(&self.rules).remove(vm);
        let _ = std::fs::remove_file(self.rules_path(vm));
    }

    pub fn domains(&self, vm: &str) -> Vec<String> {
        lock(&self.rules)
            .get(vm)
            .map(|l| l.iter().map(|r| r.domain.clone()).collect())
            .unwrap_or_default()
    }

    fn rule(&self, vm: &str, domain: &str) -> Option<Rule> {
        lock(&self.rules).get(vm)?.iter().find(|r| r.domain == domain).cloned()
    }

    /// A TLS config serving a leaf for `domain` signed by the host CA (made once per domain).
    fn tls_for(&self, domain: &str) -> Result<Arc<ServerConfig>> {
        if let Some(c) = lock(&self.leaves).get(domain) {
            return Ok(c.clone());
        }
        let mut params = CertificateParams::new(vec![domain.to_owned()])?;
        params.distinguished_name.push(DnType::CommonName, domain);
        params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        params.use_authority_key_identifier_extension = true;
        let key = KeyPair::generate()?;
        let cert = params.signed_by(&key, &self.issuer)?;
        let private = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.serialize_der()));
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let mut config = ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()?
            .with_no_client_auth()
            .with_single_cert(vec![CertificateDer::from(cert.der().to_vec())], private)?;
        config.alpn_protocols = vec![b"http/1.1".to_vec()];
        let config = Arc::new(config);
        let mut leaves = lock(&self.leaves);
        if leaves.len() > 4096 {
            leaves.clear();
        }
        leaves.insert(domain.to_owned(), config.clone());
        Ok(config)
    }

    /// Serve the edge on `listener`; `lookup` names the VM behind each peer address.
    pub async fn serve(self: Arc<Self>, listener: tokio::net::TcpListener, lookup: PeerLookup) {
        let connections = cmux_scope::Scope::new("cmux-vmd edge");
        loop {
            let (stream, peer) = match listener.accept().await {
                Ok(a) => a,
                Err(e) => {
                    eprintln!("cmux-vmd: edge accept: {e}");
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    continue;
                }
            };
            let Some(vm) = lookup(peer.ip()) else { continue };
            let edge = Arc::clone(&self);
            connections.spawn_named("cmux-vmd-edge-connection", async move {
                if let Err(e) = edge.connection(stream, vm, peer).await {
                    eprintln!("cmux-vmd: edge connection from {peer}: {e:#}");
                }
            });
        }
    }

    async fn connection(
        self: Arc<Self>,
        stream: tokio::net::TcpStream,
        vm: String,
        peer: SocketAddr,
    ) -> Result<()> {
        let start = tokio::time::timeout(
            Duration::from_secs(10),
            tokio_rustls::LazyConfigAcceptor::new(rustls::server::Acceptor::default(), stream),
        )
        .await
        .context("TLS hello timed out")??;
        let sni = start.client_hello().server_name().unwrap_or_default().to_ascii_lowercase();
        if self.rule(&vm, &sni).is_none() {
            bail!("{vm} ({peer}) has no edge rule for {sni:?}");
        }
        let tls = start.into_stream(self.tls_for(&sni)?).await?;
        let edge = Arc::clone(&self);
        let service = hyper::service::service_fn(move |req: Request<Incoming>| {
            let edge = Arc::clone(&edge);
            let (vm, sni) = (vm.clone(), sni.clone());
            async move { Ok::<_, std::convert::Infallible>(edge.forward(&vm, &sni, req).await) }
        });
        hyper::server::conn::http1::Builder::new()
            .serve_connection(TokioIo::new(tls), service)
            .await?;
        Ok(())
    }

    async fn forward(&self, vm: &str, domain: &str, req: Request<Incoming>) -> Response<EdgeBody> {
        // Read the rule per request: a replaced token applies from the next request on.
        let Some(rule) = self.rule(vm, domain) else {
            return plain(StatusCode::FORBIDDEN, "no edge rule for this domain");
        };
        if req.headers().contains_key(hyper::header::UPGRADE) {
            return plain(StatusCode::NOT_IMPLEMENTED, "the edge does not upgrade connections");
        }
        let (parts, body) = req.into_parts();
        let body = match Limited::new(body, MAX_BODY).collect().await {
            Ok(b) => b.to_bytes(),
            Err(_) => return plain(StatusCode::PAYLOAD_TOO_LARGE, "request body too large"),
        };
        let path = parts.uri.path_and_query().map_or("/", |p| p.as_str());
        let url = format!("https://{}{path}", rule.destination.host);
        let mut headers = reqwest::header::HeaderMap::new();
        for (k, v) in &parts.headers {
            if !HOP.contains(&k.as_str()) {
                headers.append(k.clone(), v.clone());
            }
        }
        for (k, v) in &rule.headers {
            if let (Ok(k), Ok(v)) = (
                reqwest::header::HeaderName::from_bytes(k.as_bytes()),
                reqwest::header::HeaderValue::from_str(v),
            ) {
                headers.insert(k, v);
            }
        }
        let sent = self.client.request(parts.method, url).headers(headers).body(body).send().await;
        let upstream = match sent {
            Ok(r) => r,
            Err(e) => {
                eprintln!("cmux-vmd: edge {vm} -> {}: {}", rule.destination.host, e.without_url());
                return plain(StatusCode::BAD_GATEWAY, "upstream unreachable");
            }
        };
        // Streamed back as it arrives (server-sent events, long model replies).
        let (mut parts, body) = Response::from(upstream).into_parts();
        for hop in HOP {
            parts.headers.remove(*hop);
        }
        Response::from_parts(parts, BodyExt::boxed_unsync(body.map_err(Into::into)))
    }
}

type EdgeBody = UnsyncBoxBody<Bytes, Box<dyn std::error::Error + Send + Sync>>;

fn plain(status: StatusCode, msg: &'static str) -> Response<EdgeBody> {
    let mut r = Response::new(BodyExt::boxed_unsync(
        Full::new(Bytes::from_static(msg.as_bytes())).map_err(|never| match never {}),
    ));
    *r.status_mut() = status;
    r
}

/// The address the edge listens on (net.rs lets only slot veths and loopback reach it).
pub fn listen_addr() -> SocketAddr {
    SocketAddr::from((Ipv4Addr::UNSPECIFIED, EDGE_PORT))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rule(domain: &str, host: &str, port: u16, headers: &[(&str, &str)]) -> EdgeTlsRule {
        EdgeTlsRule {
            action: "allow".into(),
            domain: domain.into(),
            source: serde_json::json!({}),
            destination: Destination { host: host.into(), port },
            transform: vec![Transform {
                headers: headers.iter().map(|(k, v)| ((*k).into(), (*v).into())).collect(),
            }],
            headers: BTreeMap::new(),
        }
    }

    #[test]
    fn flattened_own_host_rules_parse_and_check() {
        let json = r#"[{"domain":"platform.cmux.internal",
            "destination":{"host":"api.example.com","port":443},
            "headers":{"Authorization":"Bearer abc","x-cmux-route":"platform"}}]"#;
        let rules: Vec<EdgeTlsRule> = serde_json::from_str(json).unwrap();
        let checked = check_rules(&rules).unwrap();
        assert_eq!(checked[0].domain, "platform.cmux.internal");
        assert_eq!(checked[0].destination.host, "api.example.com");
        assert_eq!(checked[0].headers["authorization"], "Bearer abc");
        assert_eq!(checked[0].headers["x-cmux-route"], "platform");
        let bad = r#"[{"domain":"a.example.com","destination":{"host":"b.example.com","port":443},
            "headers":{"x":"a\r\nb: c"}}]"#;
        assert!(check_rules(&serde_json::from_str::<Vec<EdgeTlsRule>>(bad).unwrap()).is_err());
    }

    #[test]
    fn contract_rules_parse_and_check() {
        let json = r#"[{"action":"allow","domain":"platform.cmux.internal","source":{"vmId":"x"},
            "destination":{"host":"api.example.com","port":443},
            "transform":[{"headers":{"Authorization":"Bearer abc"}}]}]"#;
        let rules: Vec<EdgeTlsRule> = serde_json::from_str(json).unwrap();
        let checked = check_rules(&rules).unwrap();
        assert_eq!(checked[0].domain, "platform.cmux.internal");
        assert_eq!(checked[0].headers["authorization"], "Bearer abc");
        assert!(!format!("{checked:?}").contains("abc"), "Debug prints a header value");
    }

    #[test]
    fn bad_rules_are_refused() {
        for r in [
            rule("a.example.com", "b.example.com", 80, &[]),
            rule("a.example.com", "127.0.0.1", 443, &[]),
            rule("a.example.com", "localhost", 443, &[]),
            rule("10.0.0.1", "b.example.com", 443, &[]),
            rule("a example.com", "b.example.com", 443, &[]),
            rule("a.example.com", "b.example.com", 443, &[("x", "a\r\nb: c")]),
            rule("a.example.com", "b.example.com", 443, &[("host", "evil")]),
            rule("a.example.com", "b.example.com", 443, &[("bad name", "v")]),
        ] {
            assert!(check_rules(std::slice::from_ref(&r)).is_err(), "{r:?} passed");
        }
        let mut deny = rule("a.example.com", "b.example.com", 443, &[]);
        deny.action = "deny".into();
        assert!(check_rules(&[deny]).is_err());
        let twice = rule("a.example.com", "b.example.com", 443, &[]);
        assert!(check_rules(&[twice.clone(), twice]).is_err());
    }

    #[test]
    fn peers_map_to_slots() {
        let s = crate::net::Slot { n: 70 };
        assert_eq!(slot_of_peer(s.ns_ip().parse().unwrap()), Some(70));
        assert_eq!(slot_of_peer(s.host_ip().parse().unwrap()), None);
        assert_eq!(slot_of_peer("127.0.0.1".parse().unwrap()), None);
    }

    #[test]
    fn rules_persist_privately_and_replace_in_place() {
        let dir = std::env::temp_dir().join(format!("vmd-edge-{}", uuid::Uuid::new_v4()));
        let edge = Edge::open(dir.clone()).unwrap();
        let rules =
            check_rules(&[rule("a.example.com", "b.example.com", 443, &[("x-k", "1")])]).unwrap();
        edge.set("vm1", rules).unwrap();
        let mode = |p: &Path| {
            std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(p).unwrap().permissions())
                & 0o777
        };
        assert_eq!(mode(&dir.join("vm1.rules.json")), 0o600);
        assert_eq!(mode(&dir.join("ca.key")), 0o600);
        let new = Rule::new(
            "a.example.com",
            Destination { host: "c.example.com".into(), port: 443 },
            [("x-k".to_owned(), "2".to_owned())].into(),
        )
        .unwrap();
        assert!(edge.replace("vm1", new.clone()).unwrap());
        assert!(!edge.replace("vm2", new.clone()).unwrap());
        let ca = edge.ca_pem().to_owned();
        drop(edge);
        // A restart keeps the CA and the replaced rule.
        let edge = Edge::open(dir.clone()).unwrap();
        assert_eq!(edge.ca_pem(), ca);
        assert_eq!(edge.rule("vm1", "a.example.com"), Some(new));
        edge.forget("vm1");
        assert!(!dir.join("vm1.rules.json").exists());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn guest_setup_points_domains_at_the_gateway_and_trusts_the_ca() {
        let s = guest_setup(&["a.example.com".into(), "b.example.com".into()], "PEM\n");
        assert!(s.contains("172.16.0.1 a.example.com b.example.com # cmux-vmd-edge"), "{s}");
        assert!(s.contains(GUEST_CA_PATH));
        assert!(s.contains("\nPEM\ncmux-vmd-edge-pem\n"));
    }
}
