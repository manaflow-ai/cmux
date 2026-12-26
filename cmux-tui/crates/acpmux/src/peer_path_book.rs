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

    /// Which machine of the hub this peer is, by hub `daemonId`: the key its config names, else
    /// what the machine itself last reported over this peer's link at this URL. None when
    /// neither was ever read: its name proves nothing.
    pub(crate) fn hub_machine_id(&self) -> Option<String> {
        #[cfg(feature = "hub-carrier")]
        if let Some((_, Some(daemon))) = self.hub_carrier.get() {
            return Some(daemon.clone());
        }
        let url = crate::peer::lift_query_token(&self.url).0;
        self.last_good.get()?.hub_machine(&self.name, &url)
    }

    /// Keep the node key a `host_health` reply carries (`node.wgPublicKey`, the hub's
    /// `daemonId` for that machine).
    pub(in crate::peer) fn learn_hub_machine(&self, health: &serde_json::Value) {
        let key = health.pointer("/node/wgPublicKey").and_then(serde_json::Value::as_str);
        let (Some(key), Some(book)) = (key.filter(|key| is_node_key(key)), self.last_good.get())
        else {
            return;
        };
        let url = crate::peer::lift_query_token(&self.url).0;
        book.record_hub_machine(
            &self.name,
            crate::peer_last_good::HubMachine { daemon_id: key.to_owned(), url },
        );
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

/// Whether `text` has the shape of a node key: 32 bytes of standard base64.
fn is_node_key(text: &str) -> bool {
    text.len() == 44
        && text.strip_suffix('=').is_some_and(|key| {
            key.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/'))
        })
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use serde_json::json;

    /// The identity a peer row lists (`hubId`) comes from the machine's own health answer, and
    /// stays once the peer is down.
    #[tokio::test]
    async fn a_peer_row_names_the_hub_machine_its_health_reported() {
        const KEY: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
        let (tx, _notices) = tokio::sync::mpsc::channel(4);
        let peer = crate::peer::Peer::new("mini", "ssh://mini", None, None, tx);
        peer.set_last_good(std::sync::Arc::new(crate::peer_last_good::LastGood::open(None)));
        assert!(peer.summary()["hubId"].is_null(), "a name proves nothing");
        for junk in [json!({}), json!({"node": {"wgPublicKey": "mini"}})] {
            peer.learn_hub_machine(&junk);
            assert!(peer.summary()["hubId"].is_null(), "{junk}");
        }
        peer.learn_hub_machine(&json!({"node": {"wgPublicKey": KEY}}));
        assert_eq!(peer.summary()["hubId"], KEY);
        assert_eq!(peer.summary()["connected"], false);
    }
}
