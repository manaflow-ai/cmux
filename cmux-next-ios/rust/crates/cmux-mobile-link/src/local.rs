//! Local pairing: a phone reaches a Mac on the same network with no account
//! (docs/local-phone-pairing.md). Leo, 2026-12-11: "why would you need to sign in to connect to your phone???"
//!
//! - The Mac shows a [`Ticket`] (a QR code): the SHA-256 of its TLS certificate, a 32-byte secret,
//!   its addresses on this network, and its name. Nothing in it is an account credential.
//! - The phone dials TLS to one of the addresses and accepts only the certificate the ticket names
//!   (no CA, no hostname), so only that Mac can finish the handshake.
//! - Inside TLS the phone sends one [`Hello`] line with the secret and its device id; the Mac
//!   answers one line, `{"ok":true}` or `{"ok":false,"error":..}`, and both run the [`Link`] over
//!   the stream.
//! - The secret only lets a phone reach the Mac's `auth` channel: the phone's device keys and the
//!   Mac's own "Allow this iPhone?" (`pairing.rs` in cmux-mobile-host) still decide, exactly as on
//!   a link the hub signaled.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use base64::Engine;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;

use crate::{Link, LinkConfig, Role};

/// The ticket's URI scheme (`cmux-pair://v1?...`).
pub const SCHEME: &str = "cmux-pair";
/// A hello or answer line longer than this is refused.
const MAX_LINE: usize = 4096;
/// How long a dial or an accept may take to reach a running link.
pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);

fn b64() -> base64::engine::GeneralPurpose {
    base64::engine::general_purpose::URL_SAFE_NO_PAD
}

/// What the Mac shows the phone to pair on this network.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ticket {
    /// SHA-256 of the Mac's TLS certificate (DER).
    pub cert_sha256: [u8; 32],
    /// The secret a phone proves it read from the Mac's screen.
    pub secret: [u8; 32],
    /// The Mac's addresses on this network, tried in order.
    pub addrs: Vec<SocketAddr>,
    /// The Mac's name, shown on the phone.
    pub name: String,
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum LocalError {
    #[error("not a cmux pairing ticket: {0}")]
    BadTicket(&'static str),
    #[error("could not reach the Mac at any address: {0}")]
    Unreachable(String),
    #[error("the Mac's certificate is not the one its ticket names")]
    WrongMac,
    #[error("the Mac refused: {0}")]
    Refused(String),
    #[error("local link handshake failed: {0}")]
    Handshake(String),
}

impl Ticket {
    pub fn to_uri(&self) -> String {
        let addrs: Vec<String> = self.addrs.iter().map(ToString::to_string).collect();
        format!(
            "{SCHEME}://v1?fp={}&s={}&a={}&n={}",
            b64().encode(self.cert_sha256),
            b64().encode(self.secret),
            addrs.join(","),
            b64().encode(self.name.as_bytes()),
        )
    }

    pub fn parse(uri: &str) -> Result<Self, LocalError> {
        let query = uri
            .trim()
            .strip_prefix(SCHEME)
            .and_then(|rest| rest.strip_prefix("://v1?"))
            .ok_or(LocalError::BadTicket("scheme"))?;
        let (mut fp, mut secret, mut addrs, mut name) = (None, None, Vec::new(), String::new());
        for pair in query.split('&') {
            let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
            match key {
                "fp" => fp = Some(decode32(value).ok_or(LocalError::BadTicket("fp"))?),
                "s" => secret = Some(decode32(value).ok_or(LocalError::BadTicket("s"))?),
                "a" => {
                    for addr in value.split(',').filter(|a| !a.is_empty()) {
                        addrs.push(addr.parse().map_err(|_| LocalError::BadTicket("a"))?);
                    }
                }
                "n" => {
                    let bytes = b64().decode(value).map_err(|_| LocalError::BadTicket("n"))?;
                    name = String::from_utf8(bytes).map_err(|_| LocalError::BadTicket("n"))?;
                }
                _ => {}
            }
        }
        if addrs.is_empty() {
            return Err(LocalError::BadTicket("a"));
        }
        Ok(Self {
            cert_sha256: fp.ok_or(LocalError::BadTicket("fp"))?,
            secret: secret.ok_or(LocalError::BadTicket("s"))?,
            addrs,
            name,
        })
    }
}

fn decode32(text: &str) -> Option<[u8; 32]> {
    b64().decode(text).ok()?.try_into().ok()
}

/// Whether two 32-byte values are equal, in time that does not depend on where they differ.
fn same(a: &[u8; 32], b: &[u8; 32]) -> bool {
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// SHA-256 of a certificate (DER), as a ticket names it.
pub fn cert_sha256(der: &[u8]) -> [u8; 32] {
    let digest = ring::digest::digest(&ring::digest::SHA256, der);
    digest.as_ref().try_into().expect("SHA-256 is 32 bytes")
}

/// The phone's first line inside TLS.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Hello {
    pub v: u32,
    pub secret: String,
    pub device: String,
    #[serde(default)]
    pub name: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct Answer {
    ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

/// Accepts only the one certificate a ticket names; the handshake's signatures are still checked
/// against it, so a peer must hold that certificate's key.
#[derive(Debug)]
struct PinnedMac {
    sha256: [u8; 32],
    provider: Arc<rustls::crypto::CryptoProvider>,
}

impl rustls::client::danger::ServerCertVerifier for PinnedMac {
    fn verify_server_cert(
        &self,
        end_entity: &rustls::pki_types::CertificateDer<'_>,
        _intermediates: &[rustls::pki_types::CertificateDer<'_>],
        _server_name: &rustls::pki_types::ServerName<'_>,
        _ocsp_response: &[u8],
        _now: rustls::pki_types::UnixTime,
    ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        if same(&cert_sha256(end_entity), &self.sha256) {
            Ok(rustls::client::danger::ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::InvalidCertificate(rustls::CertificateError::ApplicationVerificationFailure))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &rustls::pki_types::CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &rustls::pki_types::CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

async fn read_line<S: AsyncRead + Unpin>(stream: &mut S) -> Result<String, LocalError> {
    // Byte by byte: whatever follows the line is the link's and must stay in the stream.
    let mut line = Vec::new();
    loop {
        let byte = stream.read_u8().await.map_err(|e| LocalError::Handshake(e.to_string()))?;
        if byte == b'\n' {
            return String::from_utf8(line).map_err(|_| LocalError::Handshake("line is not UTF-8".into()));
        }
        line.push(byte);
        if line.len() > MAX_LINE {
            return Err(LocalError::Handshake("line too long".into()));
        }
    }
}

async fn write_json<S: AsyncWrite + Unpin, T: Serialize>(
    stream: &mut S,
    value: &T,
) -> Result<(), LocalError> {
    let mut line = serde_json::to_vec(value).map_err(|e| LocalError::Handshake(e.to_string()))?;
    line.push(b'\n');
    stream.write_all(&line).await.map_err(|e| LocalError::Handshake(e.to_string()))?;
    stream.flush().await.map_err(|e| LocalError::Handshake(e.to_string()))
}

/// The phone's side: a running link to the Mac a ticket names, as `device_id` (shown as `name`).
pub async fn dial(
    ticket: &Ticket,
    device_id: &str,
    name: &str,
    config: LinkConfig,
) -> Result<Link, LocalError> {
    tokio::time::timeout(HANDSHAKE_TIMEOUT, dial_inner(ticket, device_id, name, config))
        .await
        .map_err(|_| LocalError::Handshake("timed out".into()))?
}

async fn dial_inner(
    ticket: &Ticket,
    device_id: &str,
    name: &str,
    config: LinkConfig,
) -> Result<Link, LocalError> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let tls = rustls::ClientConfig::builder_with_provider(Arc::clone(&provider))
        .with_safe_default_protocol_versions()
        .map_err(|e| LocalError::Handshake(e.to_string()))?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(PinnedMac { sha256: ticket.cert_sha256, provider }))
        .with_no_client_auth();
    let connector = tokio_rustls::TlsConnector::from(Arc::new(tls));
    let mut last = String::from("no address");
    for addr in &ticket.addrs {
        let tcp = match tokio::time::timeout(Duration::from_secs(3), TcpStream::connect(addr)).await {
            Ok(Ok(tcp)) => tcp,
            Ok(Err(e)) => {
                last = format!("{addr}: {e}");
                continue;
            }
            Err(_) => {
                last = format!("{addr}: timed out");
                continue;
            }
        };
        let _ = tcp.set_nodelay(true);
        let server_name = rustls::pki_types::ServerName::IpAddress(addr.ip().into());
        let mut tls = match connector.connect(server_name, tcp).await {
            Ok(tls) => tls,
            Err(e) if is_wrong_mac(&e) => return Err(LocalError::WrongMac),
            Err(e) => {
                last = format!("{addr}: {e}");
                continue;
            }
        };
        let hello =
            Hello { v: 1, secret: b64().encode(ticket.secret), device: device_id.into(), name: name.into() };
        write_json(&mut tls, &hello).await?;
        let answer: Answer = serde_json::from_str(&read_line(&mut tls).await?)
            .map_err(|e| LocalError::Handshake(e.to_string()))?;
        if !answer.ok {
            return Err(LocalError::Refused(answer.error.unwrap_or_default()));
        }
        return Ok(Link::new(tls, Role::Phone, config, None));
    }
    Err(LocalError::Unreachable(last))
}

fn is_wrong_mac(error: &std::io::Error) -> bool {
    error.get_ref().and_then(|inner| inner.downcast_ref::<rustls::Error>()).is_some_and(|e| {
        matches!(
            e,
            rustls::Error::InvalidCertificate(rustls::CertificateError::ApplicationVerificationFailure)
        )
    })
}

/// The Mac's side: its certificate and the secret its ticket shows.
pub struct Acceptor {
    tls: tokio_rustls::TlsAcceptor,
    secret: [u8; 32],
}

/// A phone that proved the ticket's secret: its link and what it said it is.
pub struct Accepted {
    pub link: Link,
    pub device_id: String,
    pub name: String,
}

impl Acceptor {
    /// `cert_der` and `key_der` (PKCS#8) are the Mac's; `secret` is the ticket's.
    pub fn new(cert_der: Vec<u8>, key_der: Vec<u8>, secret: [u8; 32]) -> Result<Self, LocalError> {
        let key =
            rustls::pki_types::PrivateKeyDer::Pkcs8(rustls::pki_types::PrivatePkcs8KeyDer::from(key_der));
        let tls =
            rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_safe_default_protocol_versions()
                .map_err(|e| LocalError::Handshake(e.to_string()))?
                .with_no_client_auth()
                .with_single_cert(vec![rustls::pki_types::CertificateDer::from(cert_der)], key)
                .map_err(|e| LocalError::Handshake(e.to_string()))?;
        Ok(Self { tls: tokio_rustls::TlsAcceptor::from(Arc::new(tls)), secret })
    }

    /// Runs one phone's handshake on an accepted TCP connection.
    pub async fn accept(&self, tcp: TcpStream, config: LinkConfig) -> Result<Accepted, LocalError> {
        tokio::time::timeout(HANDSHAKE_TIMEOUT, self.accept_inner(tcp, config))
            .await
            .map_err(|_| LocalError::Handshake("timed out".into()))?
    }

    async fn accept_inner(&self, tcp: TcpStream, config: LinkConfig) -> Result<Accepted, LocalError> {
        let _ = tcp.set_nodelay(true);
        let mut tls = self.tls.accept(tcp).await.map_err(|e| LocalError::Handshake(e.to_string()))?;
        let hello: Hello = match serde_json::from_str(&read_line(&mut tls).await?) {
            Ok(hello) => hello,
            Err(_) => {
                write_json(&mut tls, &Answer { ok: false, error: Some("bad hello".into()) }).await?;
                return Err(LocalError::Handshake("bad hello".into()));
            }
        };
        let proved = decode32(&hello.secret).is_some_and(|secret| same(&secret, &self.secret));
        if hello.v != 1 || !proved || hello.device.is_empty() {
            write_json(
                &mut tls,
                &Answer { ok: false, error: Some("this pairing code is not current".into()) },
            )
            .await?;
            return Err(LocalError::Refused("wrong secret".into()));
        }
        write_json(&mut tls, &Answer { ok: true, error: None }).await?;
        Ok(Accepted {
            link: Link::new(tls, Role::Mac, config, None),
            device_id: hello.device,
            name: hello.name,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mac() -> (Vec<u8>, Vec<u8>) {
        let certified =
            rcgen::generate_simple_self_signed(vec!["cmux.local".to_owned()]).expect("certificate");
        (certified.cert.der().to_vec(), certified.key_pair.serialize_der())
    }

    async fn listen() -> (tokio::net::TcpListener, SocketAddr) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr");
        (listener, addr)
    }

    #[test]
    fn ticket_round_trips_through_its_uri() {
        let ticket = Ticket {
            cert_sha256: [7; 32],
            secret: [9; 32],
            addrs: vec!["192.168.1.20:7431".parse().unwrap(), "[fe80::1]:7431".parse().unwrap()],
            name: "Leo's MacBook & co".into(),
        };
        let uri = ticket.to_uri();
        assert!(uri.starts_with("cmux-pair://v1?"));
        assert_eq!(Ticket::parse(&uri), Ok(ticket));
        assert_eq!(Ticket::parse("https://example.com"), Err(LocalError::BadTicket("scheme")));
    }

    #[tokio::test]
    async fn a_phone_with_the_ticket_gets_a_link_with_no_account() {
        let (cert, key) = mac();
        let secret = [3; 32];
        let acceptor = Acceptor::new(cert.clone(), key, secret).expect("acceptor");
        let (listener, addr) = listen().await;
        let ticket =
            Ticket { cert_sha256: cert_sha256(&cert), secret, addrs: vec![addr], name: "Mac".into() };
        let server = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.expect("accept");
            let accepted = acceptor.accept(tcp, LinkConfig::default()).await.expect("handshake");
            let incoming = accepted.link.accept().await.expect("channel");
            assert_eq!(incoming.service, "echo");
            (accepted.device_id, accepted.name, accepted.link)
        });
        let link = dial(&ticket, "phone-1", "iPhone", LinkConfig::default()).await.expect("dial");
        let _channel = link.open("echo", serde_json::json!({})).await.expect("open");
        let (device, name, _mac) = server.await.expect("server");
        assert_eq!((device.as_str(), name.as_str()), ("phone-1", "iPhone"));
    }

    #[tokio::test]
    async fn a_wrong_secret_is_refused() {
        let (cert, key) = mac();
        let acceptor = Acceptor::new(cert.clone(), key, [3; 32]).expect("acceptor");
        let (listener, addr) = listen().await;
        let server = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.expect("accept");
            acceptor.accept(tcp, LinkConfig::default()).await.err()
        });
        let ticket = Ticket {
            cert_sha256: cert_sha256(&cert),
            secret: [4; 32],
            addrs: vec![addr],
            name: String::new(),
        };
        let error = dial(&ticket, "phone-1", "iPhone", LinkConfig::default()).await.err();
        assert_eq!(error, Some(LocalError::Refused("this pairing code is not current".into())));
        assert_eq!(server.await.expect("server"), Some(LocalError::Refused("wrong secret".into())));
    }

    #[tokio::test]
    async fn another_mac_is_never_sent_the_secret() {
        let (cert, _) = mac();
        let (other_cert, other_key) = mac();
        let acceptor = Acceptor::new(other_cert, other_key, [3; 32]).expect("acceptor");
        let (listener, addr) = listen().await;
        let server = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.expect("accept");
            acceptor.accept(tcp, LinkConfig::default()).await.err()
        });
        let ticket = Ticket {
            cert_sha256: cert_sha256(&cert),
            secret: [3; 32],
            addrs: vec![addr],
            name: String::new(),
        };
        let error = dial(&ticket, "phone-1", "iPhone", LinkConfig::default()).await.err();
        assert_eq!(error, Some(LocalError::WrongMac));
        assert!(matches!(server.await.expect("server"), Some(LocalError::Handshake(_))));
    }
}
