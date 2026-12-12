//! `local_trust_folder` (`remote_guard.rs`), the last guard of an `acp.trust.set` this daemon
//! records: the only one for a set that skipped `check_inner`'s folder step because it named a
//! peer's chat, and found that chat gone when the forward looked (it is then recorded here). No
//! client can hold that race still, so the guard is called as the request path calls it.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use serde_json::{Value, json};

use super::super::local_trust_folder;
use super::{ABOVE_HOME, HOME_UNCONFIRMED};
use crate::hub::Hub;
use crate::server::{ConnAuth, Origin};

/// A hub whose home folder is `<t>/home` and whose only Web root is `<t>/home/project`.
fn hub(t: &Path) -> (Arc<Hub>, PathBuf) {
    let home = t.join("home");
    std::fs::create_dir_all(home.join("project")).unwrap();
    let mut config = crate::config::Config {
        web_roots: vec![home.join("project").to_string_lossy().into_owned()],
        ..Default::default()
    };
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    hub.set_trust_home(Some(home.clone()));
    (hub, home)
}

fn reason(e: &crate::rpc::RpcError) -> Option<&str> {
    e.data.as_ref()?.get("reason")?.as_str()
}

#[tokio::test]
async fn a_set_recorded_here_past_the_folder_step_still_meets_the_folder_rule() {
    let t = tempfile::tempdir().unwrap();
    let t = std::fs::canonicalize(t.path()).unwrap();
    let (hub, home) = hub(&t);
    let home = home.to_string_lossy().into_owned();
    let asks: [(&str, Value, &str); 3] = [
        ("/", json!({"cwd": "/", "level": "trusted"}), ABOVE_HOME),
        ("above home", json!({"cwd": t, "level": "trusted"}), ABOVE_HOME),
        ("home", json!({"cwd": home, "level": "trusted"}), HOME_UNCONFIRMED),
    ];
    let held = [
        ("the owner's phone", Origin::LocalApp, ConnAuth::Device),
        ("a Web client", Origin::Web, ConnAuth::ListenerToken),
        ("a peer", Origin::Peer, ConnAuth::PeerToken),
    ];
    for (who, origin, auth) in held {
        for (what, params, refusal) in &asks {
            let e = local_trust_folder(&hub, origin, auth, params).await.unwrap_err();
            assert_eq!(reason(&e), Some(*refusal), "{who}, {what}: {e:?}");
            // Only the owner's phone is told the folder its answer named.
            let told = e.data.as_ref().and_then(|data| data.get("cwd"));
            assert_eq!(told.is_some(), !origin.web_class(), "{who}, {what}: {e:?}");
        }
    }
    // The Mac app's own pane is not held; home chosen by the person passes the rule.
    let root = json!({"cwd": "/", "level": "trusted"});
    let pane = local_trust_folder(&hub, Origin::LocalApp, ConnAuth::LocalApp, &root).await;
    assert!(pane.is_ok(), "{pane:?}");
    let chosen = json!({"cwd": home, "level": "trusted", "homeConfirmed": true});
    let phone = local_trust_folder(&hub, Origin::LocalApp, ConnAuth::Device, &chosen).await;
    assert!(phone.is_ok(), "{phone:?}");
}
