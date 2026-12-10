//! `acpmux::happy_dial::tls_connector()` returns `None` on Windows and when native root loading
//! fails on Unix, letting `tokio_tungstenite::client_async_tls_with_config` build an implicit
//! `rustls::ClientConfig::builder()`. With both `ring` and `aws-lc-rs` compiled into rustls, that
//! panics unless `cmux_egress::install_tls_provider()` installed `aws-lc-rs` (`X25519MLKEM768`
//! first). This file runs as its own process so nothing installed a provider beforehand.

use rustls::NamedGroup;

#[test]
fn happy_dial_tls_connector_installs_pq_default_provider() {
    assert!(
        rustls::crypto::CryptoProvider::get_default().is_none(),
        "this process starts with no rustls default provider"
    );
    let _connector = acpmux::happy_dial::tls_connector();
    let provider = rustls::crypto::CryptoProvider::get_default()
        .expect("happy_dial::tls_connector must install the aws-lc-rs default provider");
    assert_eq!(provider.kx_groups.first().map(|g| g.name()), Some(NamedGroup::X25519MLKEM768));
}
