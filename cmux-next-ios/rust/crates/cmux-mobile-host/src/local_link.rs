//! This Mac serving phones on its own network with no account (docs/local-phone-pairing.md;
//! cmux-mobile-link `local.rs`). Leo, 2026-12-11: "why would you need to sign in to connect to your phone???"
//!
//! On with `CMUX_MOBILE_LOCAL_LINK=1` (port `CMUX_MOBILE_LOCAL_PORT`, default 7431). hostd keeps a
//! TLS certificate and a ticket secret in `<state dir>/local-link/` (folder 0700, files 0600),
//! listens on every interface, and writes the ticket a phone scans to `local-link/ticket` (the
//! app shows it as a QR code). A phone that proves the secret gets a link served exactly as a
//! hub-signaled one: `auth` first, and the Mac's approval of its device keys decides the rest.
//! `rotate` (a new secret) cuts every phone that has not paired yet.

use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result};
use cmux_mobile_link::LinkConfig;
use cmux_mobile_link::local::{Acceptor, Ticket, cert_sha256};

use crate::config::ServiceConfig;
use crate::services::Peer;

pub const DEFAULT_PORT: u16 = 7431;

/// Local link settings from the environment, `None` when it is off.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Settings {
    pub port: u16,
}

pub fn from_env() -> Option<Settings> {
    from_vars(|name| std::env::var(name).ok())
}

fn from_vars(var: impl Fn(&str) -> Option<String>) -> Option<Settings> {
    let on = var("CMUX_MOBILE_LOCAL_LINK").is_some_and(|v| matches!(v.trim(), "1" | "true" | "on"));
    if !on {
        return None;
    }
    let port = var("CMUX_MOBILE_LOCAL_PORT").and_then(|p| p.trim().parse().ok()).unwrap_or(DEFAULT_PORT);
    Some(Settings { port })
}

/// This Mac's local link identity: certificate, key and the current ticket secret.
pub struct Identity {
    pub cert_der: Vec<u8>,
    pub key_der: Vec<u8>,
    pub secret: [u8; 32],
}

pub fn dir(state_dir: &Path) -> PathBuf {
    state_dir.join("local-link")
}

fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let tmp = path.with_extension("tmp");
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)
        .with_context(|| format!("writing {}", tmp.display()))?;
    file.write_all(bytes)?;
    file.sync_all()?;
    std::fs::rename(&tmp, path).with_context(|| format!("writing {}", path.display()))
}

fn random32() -> Result<[u8; 32]> {
    let mut bytes = [0u8; 32];
    ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut bytes)
        .map_err(|_| anyhow::anyhow!("no system randomness"))?;
    Ok(bytes)
}

/// Loads this Mac's identity from `<state dir>/local-link`, making what is missing.
pub fn load_or_create(state_dir: &Path) -> Result<Identity> {
    use std::os::unix::fs::PermissionsExt;
    let dir = dir(state_dir);
    std::fs::create_dir_all(&dir).with_context(|| format!("creating {}", dir.display()))?;
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))?;
    let (cert_path, key_path) = (dir.join("cert.der"), dir.join("key.der"));
    let (cert_der, key_der) = match (std::fs::read(&cert_path), std::fs::read(&key_path)) {
        (Ok(cert), Ok(key)) if !cert.is_empty() && !key.is_empty() => (cert, key),
        _ => {
            let certified = rcgen::generate_simple_self_signed(vec!["cmux.local".to_owned()])
                .context("making the local link certificate")?;
            let (cert, key) = (certified.cert.der().to_vec(), certified.key_pair.serialize_der());
            write_private(&key_path, &key)?;
            write_private(&cert_path, &cert)?;
            (cert, key)
        }
    };
    let secret_path = dir.join("secret");
    let secret = match std::fs::read(&secret_path).ok().and_then(|b| <[u8; 32]>::try_from(b).ok()) {
        Some(secret) => secret,
        None => {
            let secret = random32()?;
            write_private(&secret_path, &secret)?;
            secret
        }
    };
    Ok(Identity { cert_der, key_der, secret })
}

/// Replaces the ticket secret: a phone holding the old ticket can no longer reach `auth`.
pub fn rotate(state_dir: &Path) -> Result<()> {
    load_or_create(state_dir)?;
    write_private(&dir(state_dir).join("secret"), &random32()?)
}

/// The addresses a phone on this network can dial: the primary LAN address, else loopback.
fn addresses(port: u16) -> Vec<SocketAddr> {
    let mut addrs = Vec::new();
    if let Some(ip) = cmux_mobile_link::dial::wireguard::primary_local_ip() {
        addrs.push(SocketAddr::new(ip, port));
    }
    if addrs.is_empty() {
        addrs.push(SocketAddr::new(IpAddr::from([127, 0, 0, 1]), port));
    }
    addrs
}

/// Serves phones on this network until the listener fails. `name` is this Mac's, for the ticket.
pub async fn run(
    state_dir: PathBuf,
    settings: Settings,
    name: String,
    services: Arc<ServiceConfig>,
    session_exposure: Option<tokio::sync::watch::Receiver<crate::control::SessionExposure>>,
) -> Result<()> {
    let identity = load_or_create(&state_dir)?;
    let listener = tokio::net::TcpListener::bind(SocketAddr::new(IpAddr::from([0u8; 16]), settings.port))
        .await
        .or(tokio::net::TcpListener::bind(SocketAddr::new(IpAddr::from([0, 0, 0, 0]), settings.port)).await)
        .with_context(|| format!("listening on port {}", settings.port))?;
    let port = listener.local_addr()?.port();
    let ticket = Ticket {
        cert_sha256: cert_sha256(&identity.cert_der),
        secret: identity.secret,
        addrs: addresses(port),
        name,
    };
    write_private(&dir(&state_dir).join("ticket"), format!("{}\n", ticket.to_uri()).as_bytes())?;
    tracing::info!(port, addrs = ?ticket.addrs, "local link listening (no account)");
    let acceptor = Arc::new(Acceptor::new(identity.cert_der, identity.key_der, identity.secret)?);
    loop {
        let (tcp, from) = listener.accept().await.context("local link accept")?;
        let acceptor = Arc::clone(&acceptor);
        let services = Arc::clone(&services);
        let session_exposure = session_exposure.clone();
        tokio::spawn(async move {
            match acceptor.accept(tcp, LinkConfig::default()).await {
                Ok(accepted) => serve(accepted, services, session_exposure).await,
                Err(error) => tracing::info!(%from, %error, "local link refused"),
            }
        });
    }
}

async fn serve(
    accepted: cmux_mobile_link::local::Accepted,
    services: Arc<ServiceConfig>,
    session_exposure: Option<tokio::sync::watch::Receiver<crate::control::SessionExposure>>,
) {
    let session_id = uuid::Uuid::new_v4().to_string();
    let peer = Peer {
        device_id: accepted.device_id.clone(),
        session_id: session_id.clone(),
        video: None,
        session_exposure,
    };
    tracing::info!(session_id, phone = peer.device_id, name = accepted.name, "local link up");
    let auth = Arc::new(crate::pairing::LinkAuth::default());
    // The same gate as a hub link (host.rs `answer_session`): one `auth` at a time, and every
    // other channel waits for it or is refused `unpaired`.
    while let Some(incoming) = accepted.link.accept().await {
        if incoming.service == "auth" && services.pairing.is_some() && !auth.try_begin() {
            tokio::spawn(crate::services::refuse(
                incoming,
                "busy",
                "this iPhone's pairing is already running",
            ));
            continue;
        }
        if incoming.service == "auth" && services.pairing.is_none() {
            auth.begin();
        }
        tokio::spawn(crate::services::serve(
            Arc::clone(&services),
            peer.clone(),
            Arc::clone(&auth),
            incoming,
        ));
    }
    let reason = accepted.link.closed().await;
    tracing::info!(session_id, reason, "local link down");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn off_unless_asked() {
        assert_eq!(from_vars(|_| None), None);
        assert_eq!(
            from_vars(|n| (n == "CMUX_MOBILE_LOCAL_LINK").then(|| "1".into())),
            Some(Settings { port: DEFAULT_PORT })
        );
        let vars = |n: &str| match n {
            "CMUX_MOBILE_LOCAL_LINK" => Some("on".into()),
            "CMUX_MOBILE_LOCAL_PORT" => Some("0".into()),
            _ => None,
        };
        assert_eq!(from_vars(vars), Some(Settings { port: 0 }));
    }

    #[test]
    fn identity_is_kept_private_and_rotation_changes_only_the_secret() {
        use std::os::unix::fs::PermissionsExt;
        let state = std::env::temp_dir().join(format!("local-link-{}", uuid::Uuid::new_v4()));
        let first = load_or_create(&state).expect("identity");
        let again = load_or_create(&state).expect("identity");
        assert_eq!((first.cert_der.clone(), first.secret), (again.cert_der, again.secret));
        for file in ["cert.der", "key.der", "secret"] {
            let mode = std::fs::metadata(dir(&state).join(file)).expect("file").permissions().mode();
            assert_eq!(mode & 0o777, 0o600, "{file}");
        }
        rotate(&state).expect("rotate");
        let rotated = load_or_create(&state).expect("identity");
        assert_eq!(rotated.cert_der, first.cert_der);
        assert_ne!(rotated.secret, first.secret);
        let _ = std::fs::remove_dir_all(&state);
    }
}
