//! What one peer's paths did, read out: the paths and link counters of `_acpmux/peers`
//! (`peer_paths.rs`, `peer_path_stats.rs`) and the last-known-good entry kept on disk
//! (`peer_last_good.rs`).

use crate::peer::Peer;

impl Peer {
    /// `paths` of `_acpmux/peers`: every path's health and round trip (the live link's
    /// carrier is `carrier`, from `peer_carrier.rs`).
    pub(crate) fn paths_view(&self) -> serde_json::Value {
        self.with_paths(|paths| paths.view(crate::store::now_ms()))
    }

    /// `linkStats` of `_acpmux/peers`: this link's path counters (`peer_path_stats.rs`).
    pub(crate) fn link_stats_view(&self) -> serde_json::Value {
        self.with_paths(|paths| paths.stats_view(crate::store::now_ms()))
    }

    /// Which machine of the hub this peer is, by hub `daemonId`: only the key the person's own
    /// config names for it, which the hub's tunnel makes the machine prove. What the machine says
    /// of itself (`host_health`) is a claim: any host of an ssh entry could name another
    /// machine's id. Without the key: None, and the peer stays a row of its own.
    pub(crate) fn hub_machine_id(&self) -> Option<String> {
        #[cfg(feature = "hub-carrier")]
        return self.hub_carrier.get().and_then(|(_, daemon)| daemon.clone());
        #[cfg(not(feature = "hub-carrier"))]
        None
    }

    /// Remember the path the link is ready on, for the next run.
    pub(in crate::peer) fn note_ready_path(&self) {
        let (Some(via), Some(book)) = (self.serving(), self.last_good.get()) else { return };
        let endpoints = crate::peer_last_good::Endpoints {
            url: Some(crate::peer::lift_query_token(&self.url).0),
            link: self.link_host.get().cloned(),
            wireguard: self.wireguard_route().map(|(_, address)| address.to_string()),
        };
        let entry = self.with_paths(|paths| {
            crate::peer_last_good::Entry::of(paths, via, endpoints, crate::store::now_ms())
        });
        book.record(&self.name, entry);
    }
}

#[cfg(all(test, acpmux_tests_rest, feature = "hub-carrier"))]
mod tests {
    use serde_json::json;

    const KEY: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";

    /// The host behind an ssh entry said in its health answer that it is another Mac (`hubId`):
    /// that Mac's row then took the entry's name. Only the key in the person's config counts.
    #[tokio::test]
    async fn a_host_cannot_name_itself_another_machine_of_the_hub() {
        let peer = |daemon: Option<&str>| {
            let (tx, notices) = tokio::sync::mpsc::channel(4);
            let peer = crate::peer::Peer::new("mini", "ssh://mini", None, None, tx);
            peer.set_hub_carrier(Default::default(), daemon.map(str::to_owned));
            (peer, notices)
        };
        let (claims, _notices) = peer(None);
        let said = json!({"node": {"wgPublicKey": KEY}, "wgPublicKey": KEY, "hubId": KEY});
        *claims.health.lock().unwrap() = Some((1, said));
        assert!(claims.summary()["hubId"].is_null(), "a claim is no proof");
        let (named, _notices) = peer(Some(KEY));
        assert_eq!(named.summary()["hubId"], KEY);
    }
}
