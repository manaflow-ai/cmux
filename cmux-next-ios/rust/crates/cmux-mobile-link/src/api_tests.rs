use super::*;

fn config(urls: &[&str], ttl: Option<u64>) -> IceConfig {
    IceConfig {
        ice_servers: vec![IceServer {
            urls: urls.iter().map(|u| (*u).to_owned()).collect(),
            username: None,
            credential: None,
        }],
        hop_servers: Vec::new(),
        ttl,
    }
}

#[test]
fn ice_cache_lifetime_follows_the_ttl() {
    use std::time::Duration;
    let turn = config(&["stun:s:3478", "turn:t:3478?transport=udp"], Some(14400));
    assert_eq!(IceCache::lifetime(&turn), Duration::from_secs(7200));
    assert_eq!(IceCache::lifetime(&config(&["turn:t"], None)), IceCache::DEFAULT_LIFETIME);
    assert_eq!(IceCache::lifetime(&config(&["stun:s"], Some(14400))), IceCache::STUN_ONLY_LIFETIME);
    let cache = IceCache::new();
    assert!(cache.fresh().is_none());
    cache.store(&turn);
    assert_eq!(cache.fresh().unwrap(), turn.ice_servers);
    // Already expired: a zero lifetime.
    cache.store(&config(&["turn:t"], Some(1)));
    assert!(cache.fresh().is_none());
    cache.store(&turn);
    cache.mark_stale();
    assert!(cache.fresh().is_none());
    assert_eq!(cache.last().unwrap(), turn.ice_servers, "stale servers stay as the last ones");
    cache.clear();
    assert!(cache.fresh().is_none());
    assert!(cache.last().is_none());
}

#[test]
fn stun_urls() {
    let servers = vec![IceServer {
        urls: vec![
            "stun:stun.cloudflare.com:3478".into(),
            "turn:turn.x:3478?transport=udp".into(),
            "stun:a.b".into(),
        ],
        username: None,
        credential: None,
    }];
    assert_eq!(stun_servers(&servers), vec!["stun.cloudflare.com:3478", "a.b:3478"]);
}

#[test]
fn hop_servers_are_additive_and_are_not_stun_servers() {
    let hop = IceServer::hop("hop://127.0.0.1:7422", "hop1.session.999.sig");
    assert_eq!(hop.hop_config(), Some(("hop://127.0.0.1:7422", "hop1.session.999.sig")));
    assert!(stun_servers(std::slice::from_ref(&hop)).is_empty());
    let old: IceConfig = serde_json::from_str(r#"{"iceServers":[{"urls":["stun:s:3478"]}],"hopServers":[{"kind":"hop","url":"hop://h:1","ticket":"t"}],"ttl":60}"#).unwrap();
    assert_eq!(old.ice_servers.len(), 1, "raw decode preserves old ICE list");
    assert_eq!(old.hop_servers[0].url.as_deref(), Some("hop://h:1"));
}

#[test]
fn hop_tickets_are_never_reused_from_the_mobile_cache() {
    let cache = IceCache::new();
    let hop = IceServer::hop("hop://h:1", "hop1.a.1.sig");
    let config = IceConfig { ice_servers: vec![hop], hop_servers: Vec::new(), ttl: Some(600) };
    cache.store(&config);
    assert!(cache.fresh().is_none());
    assert!(cache.last().unwrap().is_empty());
}

#[test]
fn old_clients_ignore_additive_hop_servers_and_new_clients_ignore_unknown_kinds() {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct OldIceConfig {
        ice_servers: Vec<IceServer>,
    }
    let json = r#"{"iceServers":[{"urls":["stun:s:3478"]}],"hopServers":[{"kind":"hop","url":"hop://h:1","ticket":"t"},{"kind":"future","ticket":{"scheme":"other"}},{"kind":"future","endpoint":"future://x:1"},{"kind":"hop","url":"http://x:1","ticket":"bad"},{"kind":"hop","url":"hop://x:1","ticket":""}]}"#;
    let old: OldIceConfig = serde_json::from_str(json).unwrap();
    assert_eq!(old.ice_servers.len(), 1);
    let mut new: IceConfig = serde_json::from_str(json).unwrap();
    normalize_hop_servers(&mut new);
    assert_eq!(new.ice_servers.iter().filter_map(IceServer::hop_config).count(), 1);
    let old_response: IceConfig =
        serde_json::from_str(r#"{"iceServers":[{"urls":["stun:s:3478"]}]}"#).unwrap();
    assert!(old_response.hop_servers.is_empty());
}
