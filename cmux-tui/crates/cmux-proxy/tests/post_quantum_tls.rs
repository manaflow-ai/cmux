//! Every TLS client in cmux-tui installs rustls's aws-lc-rs provider, and that provider offers the hybrid
//! post-quantum key exchange X25519MLKEM768 first, so a connection to any cmux server (all of them offer it,
//! measured 2026-12-05) agrees its keys with ML-KEM as well as X25519. With the ring provider, the tree's
//! default before, the client offered X25519 only.

use rustls::NamedGroup;

#[test]
fn the_provider_every_client_installs_offers_x25519mlkem768_first() {
    let provider = rustls::crypto::aws_lc_rs::default_provider();
    let groups: Vec<NamedGroup> = provider.kx_groups.iter().map(|g| g.name()).collect();
    assert_eq!(groups.first(), Some(&NamedGroup::X25519MLKEM768), "{groups:?}");
}

#[test]
fn the_old_ring_provider_has_no_post_quantum_group() {
    let groups: Vec<NamedGroup> =
        rustls::crypto::ring::default_provider().kx_groups.iter().map(|g| g.name()).collect();
    assert!(!groups.contains(&NamedGroup::X25519MLKEM768), "{groups:?}");
}

#[test]
fn a_client_config_from_the_default_provider_prefers_the_hybrid_group() {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    let provider = rustls::crypto::CryptoProvider::get_default().expect("installed");
    assert_eq!(provider.kx_groups[0].name(), NamedGroup::X25519MLKEM768);
}
