//! `agent-session-start` of the Mac app's own tab (`app_host`, `agent-session-start-app-tab-v1`):
//! a phone's first prompt to any unbound agent tab of the Mac starts its chat on this machine,
//! as the Mac's own first send would, with no Mac app attached at all.

use super::agent_session_attach_tests::{
    Client, FakeAcpmux, Fixture, SESSION, assert_code, mux_with, run, terminal_pane,
};
use super::*;
use crate::server::AgentStartHost;
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::time::Duration;

const APP: &str = "install:mac-app-1";

struct Mac {
    mux: Arc<Mux>,
    fake: FakeAcpmux,
    client: Client,
}

/// A Mac daemon whose acpmux answers a start (`trusted`: the folder's trust answer). No app is
/// attached: only the start's own client (hostd for the phone) talks to the daemon.
fn mac(label: &str, trusted: bool) -> Mac {
    let fake = FakeAcpmux::start_with(
        label,
        Fixture { start_folder_trusted: Some(trusted), ..Fixture::default() },
    );
    let mux = mux_with(&fake, label);
    mux.set_agent_start_host(Arc::new(|| AgentStartHost::Allowed));
    let client = Client::connect(&mux, label);
    Mac { mux, fake, client }
}

/// A fresh canonical folder (macOS's `/tmp` is a symlink).
fn folder(label: &str) -> String {
    let path = PathBuf::from(format!("/tmp/cmux-app-tab-{label}-{}", std::process::id()));
    std::fs::create_dir_all(&path).unwrap();
    std::fs::canonicalize(&path).unwrap().to_string_lossy().into_owned()
}

impl Mac {
    /// An unbound agent tab recorded for `host`, as the Mac's New Tab page makes one.
    fn tab(&self, host: &str, harness: &str, session: Option<&str>) -> u64 {
        let (_, pane) = terminal_pane(&self.mux);
        run(
            &self.mux,
            json!({"cmd":"new-conversation-tab","pane":pane,
                   "agent_session":{"host":host,"harness":harness,"session":session}}),
        )["surface"]
            .as_u64()
            .unwrap()
    }

    fn start(&mut self, fields: Value) -> Value {
        let mut start = json!({"cmd":"agent-session-start","app_host":APP});
        for (key, value) in fields.as_object().unwrap() {
            start[key] = value.clone();
        }
        self.client.request(start)
    }

    /// Every acpmux request the daemon sent, in order, until the fake goes quiet.
    fn sent(&self) -> Vec<Value> {
        let mut frames = Vec::new();
        while let Ok(frame) = self.fake.frames.recv_timeout(Duration::from_millis(300)) {
            if frame["method"].is_string() && frame["method"] != "_acpmux/watch" {
                frames.push(frame);
            }
        }
        frames
    }

    fn bound_session(&self, surface: u64) -> Option<String> {
        let runtime = self.mux.surface(surface)?;
        match self.mux.conversation_tab_of(&runtime)? {
            crate::state::conversation_tabs_store::ConversationTabRecord::AgentSession {
                session,
                ..
            } => session,
            _ => None,
        }
    }
}

fn session_new(frames: &[Value]) -> Value {
    frames.iter().find(|frame| frame["method"] == "session/new").cloned().unwrap_or_else(|| {
        panic!("no session/new in {frames:?}");
    })
}

#[test]
fn identify_advertises_the_app_tab_start() {
    let mac = mac("app-tab-cap", true);
    let identity = run(&mac.mux, json!({"cmd":"identify"}));
    assert!(
        identity["capabilities"].as_array().unwrap().iter().any(|value| value
            == agent_session_attach::agent_session_start::AGENT_SESSION_START_APP_TAB_CAPABILITY),
        "{identity}"
    );
}

/// A tab the Mac never opened a chat in, with no app attached: the start makes the session as
/// the Mac's send would (no policy, no mode table, no mode settle) and binds it.
#[test]
fn a_never_opened_app_tab_starts_as_the_macs_first_send_with_no_policy() {
    let mut mac = mac("app-tab-start", true);
    let surface = mac.tab(APP, "claude", None);
    let cwd = folder("start");
    let started = mac.start(json!({"surface": surface, "cwd": cwd}));
    assert_eq!(started["ok"], json!(true), "{started}");
    assert_eq!(started["data"]["session"], json!(SESSION));
    assert_eq!(started["data"]["surface"], json!(surface));
    assert_eq!(started["data"]["harness"], json!("claude"));
    assert!(started["data"]["timings_ms"].is_object(), "{started}");
    assert_eq!(mac.bound_session(surface).as_deref(), Some(SESSION));
    let frames = mac.sent();
    let new = session_new(&frames);
    assert_eq!(new["params"]["cwd"], json!(cwd));
    assert_eq!(new["params"]["mcpServers"], json!([]));
    let meta = &new["params"]["_meta"]["acpmux"];
    assert!(meta.get("policy").is_none(), "the Mac's start names no policy: {meta}");
    assert!(meta.get("mode").is_none(), "{meta}");
    assert_eq!(meta["harness"], json!("claude"));
    let methods: Vec<&str> = frames.iter().filter_map(|f| f["method"].as_str()).collect();
    assert!(!methods.contains(&"_acpmux/web_modes"), "{methods:?}");
    assert!(!methods.contains(&"session/set_mode"), "{methods:?}");
    assert!(!methods.contains(&"_acpmux/kill"), "{methods:?}");
}

/// A start that names no agent runs the tab's own (its record's `harness`).
#[test]
fn an_app_tab_start_takes_the_tabs_own_agent() {
    let mut mac = mac("app-tab-harness", true);
    let surface = mac.tab(APP, "codex", None);
    let started = mac.start(json!({"surface": surface, "cwd": folder("harness")}));
    assert_eq!(started["ok"], json!(true), "{started}");
    let new = session_new(&mac.sent());
    assert_eq!(new["params"]["_meta"]["acpmux"]["harness"], json!("codex"));
}

/// No folder named: the store's answer for the tab's workspace (its agent folder here).
#[test]
fn an_app_tab_start_with_no_folder_starts_in_the_workspaces_folder() {
    let mut mac = mac("app-tab-folder", true);
    let surface = mac.tab(APP, "claude", None);
    let cwd = folder("workspace");
    let workspace = mac
        .mux
        .ordinary_workspace_selectors(mac.mux.surface_workspace(surface).unwrap())
        .unwrap()
        .workspace
        .unwrap();
    let envelope = json!({
        "protocol": "cmux.protocol/2", "type": "request", "id": "agent-folder",
        "operation": "workspace.agent_folder.set", "idempotency_key": "agent-folder-1",
        "params": {"machine": "current", "session": "current", "workspace": workspace, "path": cwd},
    });
    let set =
        crate::resource_router::handle_resource_message(&mac.mux, &envelope.to_string()).unwrap();
    assert_eq!(set["ok"], json!(true), "{set}");
    assert_eq!(
        agent_session_attach::agent_session_start::surface_agent_start(&mac.mux, surface, None)
            .unwrap()["cwd"],
        json!(cwd)
    );
    let started = mac.start(json!({"surface": surface}));
    assert_eq!(started["ok"], json!(true), "{started}");
    assert_eq!(session_new(&mac.sent())["params"]["cwd"], json!(cwd));
}

/// Only the app's own tab: another app's, a `registry:` tab, and a bound tab never start; the
/// bound one names its session, which the caller attaches to instead.
#[test]
fn an_app_tab_start_takes_only_an_unbound_tab_of_that_app() {
    let mut mac = mac("app-tab-scope", true);
    let cwd = folder("scope");
    let other = mac.tab("install:another-mac", "claude", None);
    assert_code(&mac.start(json!({"surface": other, "cwd": cwd})), "agent_session.unknown_tab");
    let store = agent_session_attach::agent_session_start::store_host(&mac.mux);
    let registry = mac.tab(&store, "claude", None);
    assert_code(&mac.start(json!({"surface": registry, "cwd": cwd})), "agent_session.unknown_tab");
    let bound = mac.tab(APP, "claude", Some("acp_mac_won"));
    let refused = mac.start(json!({"surface": bound, "cwd": cwd}));
    assert_code(&refused, "agent_session.bound");
    assert_eq!(refused["data"]["session"], json!("acp_mac_won"), "{refused}");
    // Without `app_host` the app's tab stays out of a store start, as before.
    let fresh = mac.tab(APP, "claude", None);
    let plain = mac
        .client
        .request(json!({"cmd":"agent-session-start","surface":fresh,"cwd":cwd,"harness":"claude"}));
    assert_code(&plain, "agent_session.unknown_tab");
    let methods: Vec<String> =
        mac.sent().iter().filter_map(|f| f["method"].as_str().map(str::to_owned)).collect();
    assert!(!methods.contains(&"session/new".to_owned()), "{methods:?}");
}

/// An untrusted folder says which, so the phone asks the person and answers `acp.trust.set`.
#[test]
fn an_untrusted_folder_names_the_folder_and_starts_nothing() {
    let mut mac = mac("app-tab-untrusted", false);
    let surface = mac.tab(APP, "claude", None);
    let cwd = folder("untrusted");
    let refused = mac.start(json!({"surface": surface, "cwd": cwd}));
    assert_code(&refused, "agent_session.untrusted_folder");
    assert_eq!(refused["data"]["cwd"], json!(cwd), "{refused}");
    let methods: Vec<String> =
        mac.sent().iter().filter_map(|f| f["method"].as_str().map(str::to_owned)).collect();
    assert!(!methods.contains(&"session/new".to_owned()), "{methods:?}");
    assert_eq!(mac.bound_session(surface), None);
}

/// The home folder is the person's answer, as the Mac's pane asks it.
#[test]
fn the_home_folder_needs_the_persons_answer() {
    let Some(home) = platform::home_dir().and_then(|h| std::fs::canonicalize(h).ok()) else {
        return;
    };
    let home = home.to_string_lossy().into_owned();
    let mut mac = mac("app-tab-home", true);
    let surface = mac.tab(APP, "claude", None);
    let refused = mac.start(json!({"surface": surface, "cwd": home}));
    assert_code(&refused, "agent_session.home_unconfirmed");
    assert_eq!(refused["data"]["cwd"], json!(home), "{refused}");
    let started = mac.start(json!({"surface": surface, "cwd": home, "home_confirmed": true}));
    assert_eq!(started["ok"], json!(true), "{started}");
}

/// The Mac's own send carries none of the Cloud start's params.
#[test]
fn an_app_tab_start_refuses_cloud_only_params() {
    let mut mac = mac("app-tab-foreign", true);
    let surface = mac.tab(APP, "claude", None);
    let cwd = folder("foreign");
    for extra in [
        json!({"claude_team_route": true}),
        json!({"hosted_mcp_servers": ["x"]}),
        json!({"require_person_key": true}),
    ] {
        let mut fields = json!({"surface": surface, "cwd": cwd});
        for (key, value) in extra.as_object().unwrap() {
            fields[key] = value.clone();
        }
        assert_code(&mac.start(fields), "agent_session.bad_request");
    }
    let bad = mac.client.request(json!({"cmd":"agent-session-start","surface":surface,
        "cwd":cwd,"app_host":"registry:x"}));
    assert_code(&bad, "agent_session.bad_request");
}

/// The agent-home folder a start makes for a workspace with no folder carries the made-by-cmux
/// marker, as the app's `AgentHome.made` writes it, so acpmux trusts it by construction: without
/// it the phone's first prompt in such a workspace was refused as an untrusted folder. A folder
/// already there without one gets it; one already there is kept; a symlink gets none.
#[test]
fn an_agent_home_folder_the_start_makes_is_marked_as_made_by_cmux() {
    use std::os::unix::fs::PermissionsExt as _;
    let marker = acpmux::trust::AGENT_HOME_MARKER;
    let base = PathBuf::from(folder("agent-home-marker"));
    let made = base.join("0b8c6f3e-workspace");
    let _ = std::fs::remove_dir_all(&made);
    agent_session_attach::agent_session_start::make_agent_home(&made).unwrap();
    assert_eq!(std::fs::metadata(&made).unwrap().permissions().mode() & 0o777, 0o700);
    let meta = std::fs::symlink_metadata(made.join(marker)).unwrap();
    assert!(meta.file_type().is_file(), "marked as made by cmux");
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);

    // Made by an earlier daemon with no marker: the next start marks it.
    let unmarked = base.join("unmarked-workspace");
    std::fs::create_dir_all(&unmarked).unwrap();
    agent_session_attach::agent_session_start::make_agent_home(&unmarked).unwrap();
    assert!(unmarked.join(marker).is_file());

    // A marker already there is kept as it is.
    std::fs::write(made.join(marker), "kept").unwrap();
    agent_session_attach::agent_session_start::make_agent_home(&made).unwrap();
    assert_eq!(std::fs::read_to_string(made.join(marker)).unwrap(), "kept");

    // A link in the workspace's place is no folder cmux made: nothing is written through it.
    let elsewhere = base.join("elsewhere");
    std::fs::create_dir_all(&elsewhere).unwrap();
    let link = base.join("linked-workspace");
    let _ = std::fs::remove_file(&link);
    std::os::unix::fs::symlink(&elsewhere, &link).unwrap();
    agent_session_attach::agent_session_start::make_agent_home(&link).unwrap();
    assert!(!elsewhere.join(marker).exists());
    let _ = std::fs::remove_dir_all(&base);
}
