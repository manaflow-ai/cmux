//! The listener's certificate, read again from its files when they change.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};
use std::time::SystemTime;

use anyhow::{Context as _, anyhow};

use super::CERT_CHECK_EVERY;

/// The listener's certificate, read again from its files when they change.
#[derive(Debug)]
pub struct ReloadingCert {
    cert: PathBuf,
    key: PathBuf,
    current: RwLock<Arc<rustls::sign::CertifiedKey>>,
    stamp: Mutex<(Option<SystemTime>, Option<SystemTime>)>,
    /// Owns the file watcher.
    scope: cmux_scope::Scope,
}

fn mtime(p: &Path) -> Option<SystemTime> {
    std::fs::metadata(p).and_then(|m| m.modified()).ok()
}

fn load_certified(cert: &Path, key: &Path) -> anyhow::Result<rustls::sign::CertifiedKey> {
    use rustls::pki_types::pem::PemObject as _;
    use rustls::pki_types::{CertificateDer, PrivateKeyDer};
    let certs = CertificateDer::pem_file_iter(cert)
        .with_context(|| format!("read {}", cert.display()))?
        .collect::<Result<Vec<_>, _>>()
        .with_context(|| format!("parse {}", cert.display()))?;
    if certs.is_empty() {
        anyhow::bail!("no certificate in {}", cert.display());
    }
    let key =
        PrivateKeyDer::from_pem_file(key).with_context(|| format!("read {}", key.display()))?;
    let signer = rustls::crypto::ring::sign::any_supported_type(&key)
        .map_err(|e| anyhow!("unsupported key: {e}"))?;
    Ok(rustls::sign::CertifiedKey::new(certs, signer))
}

impl ReloadingCert {
    pub fn open(cert: &Path, key: &Path) -> anyhow::Result<Arc<Self>> {
        let ck = load_certified(cert, key)?;
        Ok(Arc::new(Self {
            cert: cert.to_owned(),
            key: key.to_owned(),
            current: RwLock::new(Arc::new(ck)),
            stamp: Mutex::new((mtime(cert), mtime(key))),
            scope: cmux_scope::Scope::new("cmux-vmd ingress cert"),
        }))
    }

    /// Read the files again if either changed; true when the certificate was replaced. A file
    /// that does not load leaves the one in use.
    pub fn reload_if_changed(&self) -> bool {
        let now = (mtime(&self.cert), mtime(&self.key));
        let mut stamp = self.stamp.lock().unwrap_or_else(|p| p.into_inner());
        if *stamp == now {
            return false;
        }
        match load_certified(&self.cert, &self.key) {
            Ok(ck) => {
                *self.current.write().unwrap_or_else(|p| p.into_inner()) = Arc::new(ck);
                *stamp = now;
                eprintln!("cmux-vmd: ingress: certificate reloaded from {}", self.cert.display());
                true
            }
            Err(e) => {
                eprintln!(
                    "cmux-vmd: ingress: certificate reload failed, keeping the old one: {e:#}"
                );
                false
            }
        }
    }

    pub fn spawn_watcher(self: &Arc<Self>) {
        let weak = Arc::downgrade(self);
        self.scope.spawn_until_cancelled("ingress-cert-watch", async move {
            loop {
                tokio::time::sleep(CERT_CHECK_EVERY).await;
                let Some(c) = weak.upgrade() else { return };
                c.reload_if_changed();
            }
        });
    }

    pub fn server_config(self: &Arc<Self>) -> anyhow::Result<Arc<rustls::ServerConfig>> {
        let mut cfg = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_cert_resolver(Arc::clone(self) as Arc<dyn rustls::server::ResolvesServerCert>);
        cfg.alpn_protocols = vec![b"http/1.1".to_vec()];
        Ok(Arc::new(cfg))
    }
}

impl rustls::server::ResolvesServerCert for ReloadingCert {
    fn resolve(
        &self,
        _hello: rustls::server::ClientHello<'_>,
    ) -> Option<Arc<rustls::sign::CertifiedKey>> {
        Some(Arc::clone(&self.current.read().unwrap_or_else(|p| p.into_inner())))
    }
}
