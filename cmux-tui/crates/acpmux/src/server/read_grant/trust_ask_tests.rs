//! A trust answer given at another computer: on a Mac it asks the person there, whichever way it
//! came, and their Allow trusts the folder the card showed and no other.

use tokio::sync::mpsc;

use super::*;
use crate::rpc::Message;
use crate::server::ConnAuth;

struct Rig {
    hub: Arc<Hub>,
    root: PathBuf,
    _dir: tempfile::TempDir,
}

/// A daemon of its own with home folder `<root>/home`, on a Mac or not; nobody's app gave it a key
/// and nobody signed in.
fn rig(mac: bool) -> Rig {
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    std::fs::create_dir_all(root.join("home/project")).unwrap();
    let mut config = crate::config::Config {
        web_roots: vec![root.join("home/project").to_string_lossy().into_owned()],
        ..Default::default()
    };
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    hub.set_trust_gate(Some(crate::trust::Paths {
        claude_json: root.join("claude.json"),
        codex_config: root.join("config.toml"),
        record: root.join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    hub.set_trust_home(Some(root.join("home")));
    hub.set_trust_mac(Some(mac));
    Rig { hub, root, _dir: dir }
}

impl Rig {
    fn folder(&self, name: &str) -> PathBuf {
        let folder = self.root.join("home/project").join(name);
        std::fs::create_dir_all(&folder).unwrap();
        folder
    }

    fn saved(&self) -> String {
        std::fs::read_to_string(self.root.join("trust.json")).unwrap_or_default()
    }

    /// One request on a connection of its own.
    async fn call(&self, origin: Origin, auth: ConnAuth, m: &str, p: Value) -> Value {
        let (tx, rx) = mpsc::channel(8);
        let (out, mut answers) = mpsc::channel(64);
        let served =
            crate::server::serve_connection_authed(self.hub.clone(), rx, out, origin, auth);
        let served = tokio::spawn(served);
        tx.send(Message::request(1, m, p).to_line()).await.unwrap();
        let reply = loop {
            let line = tokio::time::timeout(std::time::Duration::from_secs(20), answers.recv());
            let line = line.await.expect("no reply").expect("closed");
            if let Message::Response { result, error, .. } = Message::parse(&line).unwrap() {
                break match error {
                    Some(e) => json!({"error": e.message, "data": e.data}),
                    None => result.unwrap_or(Value::Null),
                };
            }
        };
        served.abort();
        reply
    }

    async fn trust(&self, origin: Origin, auth: ConnAuth, folder: &Path) -> Value {
        let params = json!({"cwd": folder, "level": "trusted"});
        self.call(origin, auth, method::ACP_TRUST_SET, params).await
    }

    /// The id of the card's question about `folder`.
    fn asked(&self, folder: &Path) -> Option<String> {
        let store = load_store(&read_grants_path()?);
        store.trust_asks.into_iter().find(|ask| ask.folder == folder).map(|ask| ask.id)
    }

    async fn answer(&self, folder: &Path, allow: bool) -> Result<Value, RpcError> {
        let id = self.asked(folder).expect("no question to answer");
        answer(&self.hub, &json!({"id": id, "allow": allow})).await.expect("not a trust question")
    }
}

/// Trust pressed on another Mac reaches this one through the link between the two acpmux too, not
/// only through its daemon.
#[tokio::test]
async fn a_trust_answer_from_another_mac_waits_for_the_person_here() {
    for (name, auth) in [("peer", ConnAuth::PeerToken), ("device", ConnAuth::Device)] {
        let rig = rig(true);
        let folder = rig.folder(name);
        let reply = rig.trust(Origin::Peer, auth, &folder).await;
        assert_eq!(rig.saved(), "", "{name}: recorded with nobody asked: {reply}");
        assert_eq!(reply, json!({"cwd": folder, "level": "unknown", "asked": true}), "{name}");
        let read = json!({"cwd": folder});
        let read = rig.call(Origin::Peer, auth, method::ACP_TRUST_GET, read).await;
        assert_eq!(read["asked"], true, "{name}: the other Mac is not told who it waits for");
        rig.answer(&folder, true).await.unwrap();
        assert!(rig.saved().contains(&*folder.to_string_lossy()), "{name}: {}", rig.saved());
        // Not trusting narrows: no person is needed.
        let no = json!({"cwd": folder, "level": "untrusted"});
        let no = rig.call(Origin::Peer, auth, method::ACP_TRUST_SET, no).await;
        assert_eq!(no["level"], "untrusted", "{name}");
    }
}

/// This Mac's own app and its command line answer here.
#[tokio::test]
async fn an_answer_given_at_this_mac_is_recorded() {
    let here = [(Origin::LocalApp, ConnAuth::LocalApp), (Origin::Local, ConnAuth::LocalSocket)];
    for (origin, auth) in here {
        let rig = rig(true);
        let reply = rig.trust(origin, auth, &rig.folder("here")).await;
        assert_eq!(reply["level"], "trusted", "{reply}");
    }
}

/// A Mac with no app running, no key and nobody signed in still asks: the question waits until the
/// person opens the app. It is never taken as answered.
#[tokio::test]
async fn a_mac_always_asks_the_person() {
    let rig = rig(true);
    let folder = rig.folder("nobody");
    let reply = ask(&rig.hub, "", &json!({"cwd": folder})).await.unwrap();
    assert_eq!(reply["asked"], true, "{reply}");
}

/// A server has no app to ask: only the owner's own connection answers there.
#[tokio::test]
async fn a_server_takes_the_answer_from_its_owner_only() {
    let rig = rig(false);
    let folder = rig.folder("owner");
    let reply = rig.trust(Origin::Peer, ConnAuth::Device, &folder).await;
    assert_eq!(reply["data"]["reason"], "trust.remote", "{reply}");
    assert_eq!(rig.saved(), "");
    let reply = rig.trust(Origin::Peer, ConnAuth::PeerToken, &folder).await;
    assert_eq!(reply["level"], "trusted", "{reply}");
    assert!(rig.saved().contains(&*folder.to_string_lossy()));
}

/// The folder the card showed became a link to another one: Allow trusts neither.
#[tokio::test]
async fn allow_trusts_the_folder_the_card_showed_and_no_other() {
    let rig = rig(true);
    rig.hub.person.enroll(&"ab".repeat(32), true).unwrap();
    let shown = rig.folder("shown");
    for to in [rig.root.join("home"), rig.folder("other")] {
        ask(&rig.hub, "", &json!({"cwd": shown})).await.unwrap();
        std::fs::remove_dir(&shown).unwrap();
        std::os::unix::fs::symlink(&to, &shown).unwrap();
        let refused = rig.answer(&shown, true).await.map_err(|e| e.data);
        assert_eq!(rig.saved(), "", "Allow trusted {to:?}");
        assert_eq!(refused.unwrap_err().unwrap()["reason"], "trust.folder_changed");
        assert_eq!(rig.asked(&shown), None, "a question about a folder that is gone");
        std::fs::remove_file(&shown).unwrap();
        std::fs::create_dir(&shown).unwrap();
    }
    // Gone is not the folder either.
    ask(&rig.hub, "", &json!({"cwd": shown})).await.unwrap();
    std::fs::remove_dir(&shown).unwrap();
    assert!(rig.answer(&shown, true).await.is_err());
    assert_eq!(rig.saved(), "");
}

/// The home folder moved above or onto the folder while the question waited.
#[tokio::test]
async fn allow_meets_the_home_folder_rule_again() {
    let rig = rig(true);
    rig.hub.person.enroll(&"ab".repeat(32), true).unwrap();
    let folder = rig.folder("above");
    ask(&rig.hub, "", &json!({"cwd": folder})).await.unwrap();
    std::fs::create_dir_all(folder.join("me")).unwrap();
    rig.hub.set_trust_home(Some(folder.join("me")));
    assert!(rig.answer(&folder, true).await.is_err());
    assert_eq!(rig.saved(), "");
}

/// Not Now holds: the same folder is not asked about again for a while, and after a few of them no
/// folder is.
#[tokio::test]
async fn not_now_ends_the_questions_for_a_while() {
    let rig = rig(true);
    rig.hub.person.enroll(&"ab".repeat(32), true).unwrap();
    // This process's store: other tests' questions stand in it too, their refusals do not.
    let clean = || store(|store, _| store.trust_declined.clear());
    clean().await.unwrap();
    let folder = rig.folder("again");
    ask(&rig.hub, "", &json!({"cwd": folder})).await.unwrap();
    rig.answer(&folder, false).await.unwrap();
    let again = ask(&rig.hub, "", &json!({"cwd": folder})).await;
    clean().await.unwrap();
    assert_eq!(again.unwrap_err().data.unwrap()["reason"], "trust.declined");
    assert_eq!(rig.asked(&folder), None);
}

/// A question the card has no room for is refused in words the other computer can show.
#[test]
fn a_full_card_says_so() {
    let refused = reply(TrustAsked::Full).unwrap_err();
    assert_eq!(refused.data.unwrap()["reason"], "trust.full");
    assert_eq!(reply(TrustAsked::Declined).unwrap_err().data.unwrap()["reason"], "trust.declined");
    assert_eq!(reply(TrustAsked::Waits).unwrap()["asked"], true);
}
