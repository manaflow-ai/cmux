//! Post-quantum TLS configuration (`X25519MLKEM768` first) shared by OptChat's `ureq 2` HTTP
//! clients and `tungstenite` WebSocket clients.
//!
//! `ureq 2` hardcodes rustls's classical ring provider unless a custom
//! `Arc<rustls::ClientConfig>` is attached via `AgentBuilder::tls_config`, which silently forces
//! classical `X25519` key exchange. Building every agent through [`agent_builder`] (or calling
//! [`agent`] in place of bare `ureq::get`/`post`/`request`) ensures every outbound connection uses
//! `aws-lc-rs` with `X25519MLKEM768` preferred first.

use std::sync::{Arc, OnceLock};

/// Installs rustls's `aws-lc-rs` provider (`X25519MLKEM768` first) as the process default once.
/// Required by implicit callers such as `tungstenite::connect`.
pub fn install_provider() {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
}

/// Builds a `rustls::ClientConfig` on `aws-lc-rs` (`X25519MLKEM768` first) trusting `roots`.
pub fn client_config_with_roots(roots: rustls::RootCertStore) -> Arc<rustls::ClientConfig> {
    install_provider();
    let config = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .expect("aws-lc-rs supports TLS 1.2 and 1.3")
    .with_root_certificates(roots)
    .with_no_client_auth();
    Arc::new(config)
}

/// Process-cached `rustls::ClientConfig` on `aws-lc-rs` (`X25519MLKEM768` first) with Mozilla's
/// bundled web PKI roots (matching `ureq 2`'s default trust store).
pub fn client_config() -> Arc<rustls::ClientConfig> {
    static CONFIG: OnceLock<Arc<rustls::ClientConfig>> = OnceLock::new();
    Arc::clone(CONFIG.get_or_init(|| {
        let roots = rustls::RootCertStore {
            roots: webpki_roots::TLS_SERVER_ROOTS.to_vec(),
        };
        client_config_with_roots(roots)
    }))
}

/// `ureq::AgentBuilder` pre-configured with [`client_config`].
pub fn agent_builder() -> ureq::AgentBuilder {
    ureq::AgentBuilder::new().tls_config(client_config())
}

/// Process-cached `ureq::Agent` pre-configured with [`client_config`].
pub fn agent() -> &'static ureq::Agent {
    static AGENT: OnceLock<ureq::Agent> = OnceLock::new();
    AGENT.get_or_init(|| agent_builder().build())
}
