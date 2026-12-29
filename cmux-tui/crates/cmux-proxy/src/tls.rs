//! Which certificates the link's own TLS trusts: the OS trust store.
//!
//! The signaling WebSocket, the HTTP API and TURN over TLS verify their
//! server against the operating system's trust store (`rustls-platform-verifier`:
//! the Security framework on iOS and macOS, the system's certificate bundle
//! elsewhere), not a root list compiled into the app. A company network
//! that inspects TLS re-signs every certificate with its own root, which an MDM
//! profile (or the person, in Settings > General > About > Certificate Trust
//! Settings) installed and trusted; URLSession and Safari trust it, and before
//! this so did everything in the app but the link.
//!
//! This widens nothing the link relies on. WireGuard authenticates and encrypts
//! every byte between the phone and the Mac, and the phone pins the Mac's
//! identity key (SECURITY.md "Who the peer is"), so a TLS proxy between this
//! device and the TURN server or the backend sees ciphertext, addresses and the
//! bearer token, exactly what URLSession already hands it for the app's API
//! calls. A certificate the OS does not trust still fails the connection.
//!
//! **Inspection.** A chain the OS trusts but the platform's own public roots do
//! not is a TLS-inspecting proxy's (or a private CA's): the connection goes on,
//! and [`inspected`] says so for that host, for the link's telemetry
//! ("inspected" path). The inner crypto (WireGuard, the pinned peer key) is
//! unchanged.
//!
//! No root list is compiled in (#25452: a compiled-in list kept trusting the
//! emSign roots whose intermediate keys leaked). The public roots are the ones
//! the platform ships: on macOS the system domain's built-in roots (not the
//! admin or user domains, where an MDM profile or the person adds a company
//! root), elsewhere the system's certificate bundle. iOS lists no built-in
//! roots to an app, so there nothing is called inspected.

use std::collections::HashSet;
use std::fmt;
use std::sync::{Arc, Mutex, OnceLock};

use rustls::client::WebPkiServerVerifier;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, RootCertStore};
use rustls::{DigitallySignedStruct, SignatureScheme};

/// The roots a connection trusts.
#[derive(Clone, Default)]
pub enum TlsTrust {
    /// The OS trust store, with whatever roots the person or an MDM profile
    /// added. Where no platform verifier can be built (a Linux box without a
    /// certificate bundle), the connection fails: nothing is trusted then.
    #[default]
    System,
    /// The OS trust store plus these roots, as if the OS trusted them too
    /// (tests: a company root an MDM profile would have installed).
    SystemWith(Arc<[CertificateDer<'static>]>),
    /// These roots and nothing else (tests: a self-signed test server).
    Only(Arc<RootCertStore>),
}

impl fmt::Debug for TlsTrust {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::System => f.write_str("System"),
            Self::SystemWith(roots) => write!(f, "SystemWith({} roots)", roots.len()),
            Self::Only(roots) => write!(f, "Only({} roots)", roots.len()),
        }
    }
}

#[allow(deprecated, reason = "cmux-proxy configures rustls with the ring feature")]
fn provider() -> Arc<CryptoProvider> {
    static PROVIDER: OnceLock<Arc<CryptoProvider>> = OnceLock::new();
    Arc::clone(PROVIDER.get_or_init(|| Arc::new(rustls::crypto::ring::default_provider())))
}

/// The public roots the platform itself ships, which the "inspected" verdict
/// compares a chain against: macOS's built-in roots (the system trust settings
/// domain, which no MDM profile or person writes to).
#[cfg(target_os = "macos")]
fn platform_public_roots() -> Vec<CertificateDer<'static>> {
    use security_framework::trust_settings::{Domain, TrustSettings, TrustSettingsForCertificate};
    let settings = TrustSettings::new(Domain::System);
    let Ok(certificates) = settings.iter() else { return Vec::new() };
    certificates
        .filter(|certificate| {
            matches!(
                settings.tls_trust_settings_for_certificate(certificate),
                Ok(None
                    | Some(
                        TrustSettingsForCertificate::TrustRoot
                            | TrustSettingsForCertificate::TrustAsRoot
                    ))
            )
        })
        .map(|certificate| CertificateDer::from(certificate.to_der()))
        .collect()
}

/// iOS gives an app no list of its built-in roots: none, so nothing is called
/// inspected there.
#[cfg(all(target_vendor = "apple", not(target_os = "macos")))]
fn platform_public_roots() -> Vec<CertificateDer<'static>> {
    Vec::new()
}

/// The system's certificate bundle (rustls-native-certs).
#[cfg(not(target_vendor = "apple"))]
fn platform_public_roots() -> Vec<CertificateDer<'static>> {
    rustls_native_certs::load_native_certs().certs
}

/// A verifier over [`platform_public_roots`], built once per process; None
/// when the platform lists none.
fn public_verifier() -> Option<Arc<dyn ServerCertVerifier>> {
    static PUBLIC: OnceLock<Option<Arc<dyn ServerCertVerifier>>> = OnceLock::new();
    PUBLIC
        .get_or_init(|| {
            let mut roots = RootCertStore::empty();
            let (_added, _ignored) = roots.add_parsable_certificates(platform_public_roots());
            if roots.is_empty() {
                return None;
            }
            webpki_verifier(roots).ok()
        })
        .clone()
}

fn webpki_verifier(roots: RootCertStore) -> Result<Arc<dyn ServerCertVerifier>, String> {
    let verifier = WebPkiServerVerifier::builder_with_provider(Arc::new(roots), provider())
        .build()
        .map_err(|error| error.to_string())?;
    Ok(verifier)
}

/// The OS verifier, with `extra` roots beside the store's own. A platform with
/// no usable store (no certificate bundle) is an error: no compiled-in root
/// list stands in for it (#25452).
fn system_verifier(
    extra: &[CertificateDer<'static>],
) -> Result<Arc<dyn ServerCertVerifier>, String> {
    let built = if extra.is_empty() {
        rustls_platform_verifier::Verifier::new(provider())
    } else {
        rustls_platform_verifier::Verifier::new_with_extra_roots(extra.iter().cloned(), provider())
    };
    match built {
        Ok(verifier) => Ok(Arc::new(verifier)),
        Err(error) => Err(format!("no OS trust store here: {error}")),
    }
}

const MAX_INSPECTED_HOSTS: usize = 4096;

/// Hosts whose last verified chain the OS trusted and the platform's public
/// roots did not: a TLS-inspecting proxy (or a private CA) sits on the way.
fn inspected_hosts() -> &'static Mutex<HashSet<String>> {
    static HOSTS: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    HOSTS.get_or_init(Default::default)
}

/// Whether the last TLS handshake with `host` met a chain only the OS trusts
/// (a TLS-inspecting proxy): the path is "inspected".
pub fn inspected(host: &str) -> bool {
    let host = host.trim_start_matches('[').trim_end_matches(']');
    inspected_hosts().lock().map(|hosts| hosts.contains(host)).unwrap_or(false)
}

/// Forget which hosts were inspected: the network changed.
pub fn forget_inspected() {
    if let Ok(mut hosts) = inspected_hosts().lock() {
        hosts.clear();
    }
}

fn mark(host: &str, inspected: bool) {
    let Ok(mut hosts) = inspected_hosts().lock() else { return };
    if !inspected {
        hosts.remove(host);
        return;
    }
    if hosts.contains(host) {
        return;
    }
    if hosts.len() >= MAX_INSPECTED_HOSTS {
        hosts.clear();
    }
    hosts.insert(host.to_owned());
    tracing::info!(
        host,
        "TLS to this host is inspected: the OS trusts its chain, the platform's public roots do not"
    );
}

/// The OS verifier, which decides; beside it the platform's public roots,
/// whose verdict only marks the host [`inspected`] when it disagrees (none on
/// a platform that lists none).
#[derive(Debug)]
struct Inspecting {
    system: Arc<dyn ServerCertVerifier>,
    public: Option<Arc<dyn ServerCertVerifier>>,
}

impl ServerCertVerifier for Inspecting {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        server_name: &ServerName<'_>,
        ocsp_response: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let verified = self.system.verify_server_cert(
            end_entity,
            intermediates,
            server_name,
            ocsp_response,
            now,
        )?;
        if let Some(public) = &self.public {
            let public = public.verify_server_cert(
                end_entity,
                intermediates,
                server_name,
                ocsp_response,
                now,
            );
            mark(&server_name.to_str(), public.is_err());
        }
        Ok(verified)
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.system.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.system.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.system.supported_verify_schemes()
    }
}

fn inspecting(system: Arc<dyn ServerCertVerifier>) -> Result<Arc<dyn ServerCertVerifier>, String> {
    Ok(Arc::new(Inspecting { system, public: public_verifier() }))
}

fn with_verifier(verifier: Arc<dyn ServerCertVerifier>) -> Result<ClientConfig, String> {
    Ok(ClientConfig::builder_with_provider(provider())
        .with_safe_default_protocol_versions()
        .map_err(|error| error.to_string())?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth())
}

fn build(trust: &TlsTrust) -> Result<ClientConfig, String> {
    match trust {
        TlsTrust::System => with_verifier(inspecting(system_verifier(&[])?)?),
        TlsTrust::SystemWith(extra) => with_verifier(inspecting(system_verifier(extra)?)?),
        TlsTrust::Only(roots) => Ok(ClientConfig::builder_with_provider(provider())
            .with_safe_default_protocol_versions()
            .map_err(|error| error.to_string())?
            .with_root_certificates(Arc::clone(roots))
            .with_no_client_auth()),
    }
}

/// The TLS client configuration for `trust`. The OS one is built once per
/// process (the verifier asks the OS on every handshake, so a root installed
/// later still counts on Apple platforms).
pub fn client_config(trust: &TlsTrust) -> Result<Arc<ClientConfig>, String> {
    if matches!(trust, TlsTrust::System) {
        static SYSTEM: OnceLock<Result<Arc<ClientConfig>, String>> = OnceLock::new();
        return SYSTEM.get_or_init(|| build(trust).map(Arc::new)).clone();
    }
    build(trust).map(Arc::new)
}

/// Whether a server's chain, which the connection's own trust accepted (a
/// trust other than [`client_config`]'s, whose handshakes [`inspected`] already
/// remembers), is not one the platform's public roots vouch for: the mark of a proxy that inspects
/// TLS and re-signs with a company root (or a self-hosted server on a private
/// CA). For telemetry only ("inspected" on the path): it changes nothing about
/// the connection, whose inner session is end to end either way.
///
/// `chain` is the server's certificates, leaf first, as
/// `rustls::CommonState::peer_certificates` gives them. An empty chain, or a
/// name that is not a valid server name, is not called inspected, nor is any
/// chain on a platform that lists no public roots (iOS).
pub fn chain_inspected(server_name: &str, chain: &[CertificateDer<'_>]) -> bool {
    let Some((leaf, intermediates)) = chain.split_first() else { return false };
    let Some(verifier) = public_verifier() else { return false };
    let bare = server_name.trim_start_matches('[').trim_end_matches(']');
    let Ok(name) = ServerName::try_from(bare) else { return false };
    verifier.verify_server_cert(leaf, intermediates, &name, &[], UnixTime::now()).is_err()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn self_signed(name: &str) -> CertificateDer<'static> {
        let key = rcgen::KeyPair::generate().unwrap();
        let params = rcgen::CertificateParams::new(vec![name.to_owned()]).unwrap();
        params.self_signed(&key).unwrap().der().clone()
    }

    /// A chain no public root signed (a company root's re-signed
    /// certificate) is inspected; nothing to judge is not.
    #[test]
    fn a_chain_outside_the_public_roots_is_inspected() {
        assert!(chain_inspected("relay.cmux.dev", &[self_signed("relay.cmux.dev")]));
        assert!(!chain_inspected("relay.cmux.dev", &[]));
        assert!(!chain_inspected("not a name", &[self_signed("x")]));
    }
}
