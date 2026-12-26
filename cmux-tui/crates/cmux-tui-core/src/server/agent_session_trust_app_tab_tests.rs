//! `agent-session-trust` of the Mac app's own tab (`app_host`, `agent-session-trust-app-tab-v1`):
//! the phone's Trust Folder for a tab an app tab start reaches lands in this daemon's acpmux,
//! the one that start reads trust from, on the same line.

use super::*;
use crate::server::AgentStartHost;
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
use crate::server::agent_session_attach_tests::{
    Client, FakeAcpmux, Fixture, assert_code, mux_with, run as request, terminal_pane,
};
use std::path::PathBuf;
use std::time::Duration;

const APP: &str = "install:mac-app-1";

impl Fixture {
    /// Whether this fake is an acpmux from before `method`.
    pub(in crate::server) fn lacks(&self, method: Option<&str>) -> bool {
        match method {
            Some("_acpmux/agent_login/recover_start" | "_acpmux/agent_login/recover_finish") => {
                !self.scoped_claude_login
            }
            Some("_acpmux/trust_ask") => self.trust_ask.is_none(),
            _ => false,
        }
    }
}

struct Mac {
    mux: Arc<Mux>,
    fake: FakeAcpmux,
    client: Client,
}

/// A Mac daemon whose acpmux answers trust (`trusted`: its answer for every folder), with only
/// the trust call's own client (hostd for the phone) attached.
fn mac(label: &str) -> Mac {
    let fake = FakeAcpmux::start_with(
        label,
        Fixture { start_folder_trusted: Some(true), ..Fixture::default() },
    );
    let mux = mux_with(&fake, label);
    mux.set_agent_start_host(Arc::new(|| AgentStartHost::Allowed));
    let client = Client::connect(&mux, label);
    Mac { mux, fake, client }
}

/// A fresh canonical folder (macOS's `/tmp` is a symlink).
fn folder(label: &str) -> String {
    let path = PathBuf::from(format!("/tmp/cmux-trust-app-tab-{label}-{}", std::process::id()));
    std::fs::create_dir_all(&path).unwrap();
    std::fs::canonicalize(&path).unwrap().to_string_lossy().into_owned()
}

impl Mac {
    /// An agent tab recorded for `host`, as the Mac's New Tab page makes one.
    fn tab(&self, host: &str, session: Option<&str>) -> u64 {
        let (_, pane) = terminal_pane(&self.mux);
        request(
            &self.mux,
            json!({"cmd":"new-conversation-tab","pane":pane,
                   "agent_session":{"host":host,"harness":"claude","session":session}}),
        )["surface"]
            .as_u64()
            .unwrap()
    }

    fn trust(&mut self, fields: Value) -> Value {
        let mut trust = json!({"cmd":"agent-session-trust"});
        for (key, value) in fields.as_object().unwrap() {
            trust[key] = value.clone();
        }
        self.client.request(trust)
    }

    /// Every acpmux trust request the daemon sent, in order, until the fake goes quiet.
    fn trust_calls(&self) -> Vec<Value> {
        let mut frames = Vec::new();
        while let Ok(frame) = self.fake.frames.recv_timeout(Duration::from_millis(300)) {
            if frame["method"].as_str().is_some_and(|method| method.starts_with("acp.trust.")) {
                frames.push(frame);
            }
        }
        frames
    }
}

#[test]
fn identify_advertises_the_app_tab_trust() {
    let mac = mac("trust-app-cap");
    let identity = request(&mac.mux, json!({"cmd":"identify"}));
    assert!(
        identity["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|value| value == AGENT_SESSION_TRUST_APP_TAB_CAPABILITY),
        "{identity}"
    );
}

/// The app's own tab, unbound (the start the answer unblocks) or bound (the app's own send won):
/// both read and record the folder's trust in this daemon's acpmux.
#[test]
fn an_app_tab_reads_and_records_trust_with_its_app_host() {
    let mut mac = mac("trust-app-tab");
    let cwd = folder("tab");
    for session in [None, Some("acp_mac_won")] {
        let surface = mac.tab(APP, session);
        let read = mac.trust(json!({"surface": surface, "cwd": cwd, "app_host": APP}));
        assert_eq!(read["ok"], json!(true), "{read}");
        assert_eq!(read["data"]["level"], json!("trusted"), "{read}");
        let set =
            mac.trust(json!({"surface": surface, "cwd": cwd, "level": "trusted", "app_host": APP}));
        assert_eq!(set["ok"], json!(true), "{set}");
        let calls = mac.trust_calls();
        assert_eq!(calls.len(), 2, "{calls:?}");
        assert_eq!(calls[0]["method"], json!("acp.trust.get"));
        assert_eq!(calls[0]["params"], json!({"cwd": cwd}));
        assert_eq!(calls[1]["method"], json!("acp.trust.set"));
        assert_eq!(calls[1]["params"], json!({"cwd": cwd, "level": "trusted"}));
    }
}

/// Only that app's tab: another app's and a `registry:` tab are unknown with its `app_host`, a
/// malformed `app_host` is a bad request, and none reaches acpmux.
#[test]
fn a_mismatched_or_invalid_app_host_is_refused() {
    let mut mac = mac("trust-app-scope");
    let cwd = folder("scope");
    let other = mac.tab("install:another-mac", None);
    let store = store_host(&mac.mux);
    let registry = mac.tab(&store, None);
    for surface in [other, registry] {
        let refused = mac.trust(json!({"surface": surface, "cwd": cwd, "app_host": APP}));
        assert_code(&refused, "agent_session.unknown_tab");
    }
    let own = mac.tab(APP, None);
    for app_host in [json!("registry:x"), json!("install:"), json!("install:a b"), json!(7)] {
        let refused = mac.trust(json!({"surface": own, "cwd": cwd, "app_host": app_host}));
        assert_code(&refused, "agent_session.bad_request");
    }
    let long = format!("install:{}", "a".repeat(129));
    assert_code(
        &mac.trust(json!({"surface": own, "cwd": cwd, "app_host": long})),
        "agent_session.bad_request",
    );
    assert_eq!(mac.trust_calls(), Vec::<Value>::new());
}

/// Without `app_host` nothing changed: a tab of this store answers, the app's tab is unknown.
#[test]
fn a_registry_tab_is_unchanged() {
    let mut mac = mac("trust-registry");
    let cwd = folder("registry");
    let store = store_host(&mac.mux);
    let registry = mac.tab(&store, None);
    let read = mac.trust(json!({"surface": registry, "cwd": cwd}));
    assert_eq!(read["ok"], json!(true), "{read}");
    let app = mac.tab(APP, None);
    assert_code(&mac.trust(json!({"surface": app, "cwd": cwd})), "agent_session.unknown_tab");
    let calls = mac.trust_calls();
    assert_eq!(calls.len(), 1, "{calls:?}");
    assert_eq!(calls[0]["method"], json!("acp.trust.get"));
}

/// The folder rule still holds for an app tab: one click never trusts the whole home folder.
#[test]
fn an_app_tab_keeps_the_home_folder_rule() {
    let Some(home) = crate::platform::home_dir().and_then(|h| std::fs::canonicalize(h).ok()) else {
        return;
    };
    let home = home.to_string_lossy().into_owned();
    let mut mac = mac("trust-app-home");
    let surface = mac.tab(APP, None);
    let trusted = json!({"surface": surface, "cwd": home, "level": "trusted", "app_host": APP});
    assert_code(&mac.trust(trusted.clone()), "agent_session.home_unconfirmed");
    let mut confirmed = trusted;
    confirmed["home_confirmed"] = json!(true);
    let set = mac.trust(confirmed);
    assert_eq!(set["ok"], json!(true), "{set}");
}

/// A page never names an app's tab: `app_host` on the routed operations is a bad request.
#[test]
fn a_page_names_no_app_host() {
    let mac = mac("trust-app-page");
    let surface = mac.tab(APP, None);
    let params = json!({"surface": surface, "cwd": folder("page"), "app_host": APP});
    let Value::Object(params) = params else { unreachable!() };
    let refused = routed(&mac.mux, 0, "agent_session.trust.get", params).unwrap_err();
    assert_eq!(refused.details["extra"]["code"], json!("agent_session.bad_request"), "{refused:?}");
}

/// [`mac`], whose acpmux answers `_acpmux/trust_ask` with `asked`.
fn asking_mac(label: &str, asked: Option<bool>) -> Mac {
    let fixture =
        Fixture { start_folder_trusted: Some(false), trust_ask: asked, ..Fixture::default() };
    let fake = FakeAcpmux::start_with(label, fixture);
    let mux = mux_with(&fake, label);
    mux.set_agent_start_host(Arc::new(|| AgentStartHost::Allowed));
    let client = Client::connect(&mux, label);
    Mac { mux, fake, client }
}

/// Trust answered in the app on another Mac only asks the person at this one: nothing is
/// recorded, and a read says the ask waits.
#[test]
fn trust_from_another_mac_asks_here_and_records_nothing() {
    let mut mac = asking_mac("trust-ask", Some(true));
    let store = store_host(&mac.mux);
    let surface = mac.tab(&store, None);
    let cwd = folder("ask");
    let set = mac.trust(json!({"surface": surface, "cwd": cwd, "level": "trusted"}));
    assert_eq!(set["ok"], json!(true), "{set}");
    assert_eq!(set["data"], json!({"cwd": cwd, "level": "unknown", "asked": true}));
    assert_eq!(mac.trust_calls(), Vec::<Value>::new(), "trust was recorded with nobody asked");
    let read = mac.trust(json!({"surface": surface, "cwd": cwd}));
    assert_eq!(read["data"]["asked"], json!(true), "{read}");
    // Not trusting narrows: no person is needed.
    let set = mac.trust(json!({"surface": surface, "cwd": cwd, "level": "untrusted"}));
    assert_eq!(set["ok"], json!(true), "{set}");
    let methods: Vec<_> = mac.trust_calls().iter().map(|call| call["method"].clone()).collect();
    assert_eq!(methods, [json!("acp.trust.get"), json!("acp.trust.set")]);
}

/// A server has no card to show: the answer is recorded.
#[test]
fn trust_is_recorded_where_there_is_no_card_to_show() {
    let mut mac = asking_mac("trust-noask", Some(false));
    let store = store_host(&mac.mux);
    let surface = mac.tab(&store, None);
    let set = json!({"surface": surface, "cwd": folder("trust-noask"), "level": "trusted"});
    let set = mac.trust(set);
    assert_eq!(set["ok"], json!(true), "{set}");
    assert!(set["data"]["asked"].is_null(), "{set}");
    assert_eq!(mac.trust_calls().len(), 1);
}

/// An acpmux from before the question asks nobody: a Mac refuses the answer then, a server
/// records it.
#[test]
fn an_older_acpmux_on_a_mac_takes_no_trust_from_elsewhere() {
    let mut mac = asking_mac("trust-oldask", None);
    let store = store_host(&mac.mux);
    let surface = mac.tab(&store, None);
    let set = json!({"surface": surface, "cwd": folder("trust-oldask"), "level": "trusted"});
    let set = mac.trust(set);
    let here = cfg!(target_os = "macos");
    assert_eq!(set["ok"], json!(!here), "{set}");
    assert_eq!(mac.trust_calls().len(), usize::from(!here));
}

/// Only a proof says the answer was given here or on a paired phone: naming the app's tab does
/// not, a lane of this build's own mobile host does.
#[test]
fn naming_the_apps_tab_answers_nothing_but_the_mobile_hosts_lane_does() {
    let mut mac = asking_mac("trust-app-ask", Some(true));
    let surface = mac.tab(APP, None);
    let cwd = folder("app-ask");
    let answer = json!({"surface": surface, "cwd": cwd, "level": "trusted", "app_host": APP});
    let set = mac.trust(answer.clone());
    assert_eq!(set["data"]["asked"], json!(true), "{set}");
    assert_eq!(mac.trust_calls(), Vec::<Value>::new(), "a declared app tab trusted the folder");
    let clients: Vec<u64> =
        mac.mux.control_clients().state.lock().unwrap().clients.keys().copied().collect();
    for client in clients {
        crate::server::origin_gate::set_mobile_host_peer_for_test(&mac.mux, client);
    }
    let set = mac.trust(answer);
    assert_eq!(set["ok"], json!(true), "{set}");
    assert!(set["data"]["asked"].is_null(), "{set}");
    assert_eq!(mac.trust_calls().len(), 1);
}
