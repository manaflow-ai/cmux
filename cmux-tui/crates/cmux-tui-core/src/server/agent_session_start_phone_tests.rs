//! A phone's chat start (`cloud-mobile-chat-v1` on the Cloud carrier, hq#8003 step 2): the
//! person's paired phone starts a chat as the person's app does (Aziz with Lawrence and Leo,
//! 2026-12-05: pairing is the phone's only gate). No phone floor, mode table or refused family:
//! the chat keeps whatever mode its harness starts in.

use super::agent_session_attach_tests::{
    Client, FakeAcpmux, Fixture, KeyedRun, PhoneFloor, SESSION, assert_code, mux_with, run,
    terminal_pane,
};
use super::*;
use crate::server::AgentStartHost;
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
use serde_json::{Value, json};

struct Phone {
    mux: Arc<Mux>,
    fake: FakeAcpmux,
    client: Client,
    surface: u64,
    cwd: String,
    mode: Arc<Mutex<String>>,
}

/// A carrier stream of the owner (stamped), declared a phone's when `phone`, with a fresh agent
/// tab in this machine's store; acpmux starts `family` sessions in `mode`.
fn connect(
    label: &str,
    phone: bool,
    strict: bool,
    family: &'static str,
    mode: &str,
    stuck: bool,
) -> Phone {
    let mode = Arc::new(Mutex::new(mode.to_owned()));
    let floor = PhoneFloor { strict, family, mode, stuck, table_gate: None };
    connect_with(label, phone, floor)
}

fn connect_with(label: &str, phone: bool, floor: PhoneFloor) -> Phone {
    connect_fixture(label, phone, floor, Fixture::default())
}

/// [`connect_with`], with `extra`'s catalog timing (`catalog_after`, `catalog_hang_ups`).
fn connect_fixture(label: &str, phone: bool, floor: PhoneFloor, extra: Fixture) -> Phone {
    connect_host(label, phone, floor, extra, AgentStartHost::OwnerCloud)
}

/// [`connect_fixture`] on `on`; an SSH host ([`AgentStartHost::Allowed`]) has no carrier role.
fn connect_host(
    label: &str,
    phone: bool,
    floor: PhoneFloor,
    extra: Fixture,
    on: AgentStartHost,
) -> Phone {
    let ssh = matches!(on, AgentStartHost::Allowed);
    let (family, mode) = (floor.family, floor.mode.clone());
    let fake = FakeAcpmux::start_with(
        label,
        Fixture { start_folder_trusted: Some(true), phone: Some(floor), ..extra },
    );
    let mux = mux_with(&fake, label);
    mux.set_agent_start_host(Arc::new(move || on));
    let (_, pane) = terminal_pane(&mux);
    let host = agent_session_attach::agent_session_start::store_host(&mux);
    let surface = run(
        &mux,
        json!({"cmd":"new-conversation-tab","pane":pane,
               "agent_session":{"host":host,"harness":family}}),
    )["surface"]
        .as_u64()
        .unwrap();
    let mut client = Client::connect(&mux, label);
    if !ssh {
        let stamped = client.request(json!({"cmd":"carrier-role","vmk":"owner"}));
        assert_eq!(stamped["ok"], json!(true), "{stamped}");
    }
    if phone {
        let info = client.request(json!({"cmd":"set-client-info","kind":"ios",
            "capabilities":["cloud-mobile-chat-v1","conversation-tabs-v1","agent-session-tabs-v1"]}));
        assert_eq!(info["ok"], json!(true), "{info}");
    }
    // The chat's folder: anywhere below the home folder's parent but the home folder itself.
    let directory = PathBuf::from(format!("/tmp/cmux-phone-{label}-{}", std::process::id()));
    std::fs::create_dir_all(&directory).unwrap();
    let cwd = directory.to_string_lossy().into_owned();
    Phone { mux, fake, client, surface, cwd, mode }
}

impl Phone {
    fn start(&mut self) -> Value {
        let start = json!({"cmd":"agent-session-start","surface":self.surface,"cwd":self.cwd,
            "harness":"claude","vm_kind":"owner"});
        self.client.request(start)
    }

    /// The methods the daemon sent acpmux, in order, until the fake goes quiet.
    fn methods(&self) -> Vec<String> {
        let mut methods = Vec::new();
        while let Ok(frame) = self.fake.frames.recv_timeout(Duration::from_millis(300)) {
            if let Some(method) = frame["method"].as_str()
                && method != "_acpmux/watch"
            {
                methods.push(method.to_owned());
            }
        }
        methods
    }
}

/// The phone's start keeps the harness's own mode, as the owner's start does: no move to a
/// phone mode, nothing ended.
#[test]
fn a_phone_start_keeps_its_harness_mode_as_the_owners_does() {
    for (label, family, mode) in [
        ("phone-keeps-mode", "claude", "acceptEdits"),
        ("phone-bypass", "claude", "bypassPermissions"),
        ("phone-codex", "codex", "auto"),
    ] {
        let mut phone = connect(label, true, true, family, mode, false);
        let start = json!({"cmd":"agent-session-start","surface":phone.surface,"cwd":phone.cwd,
            "harness":family,"vm_kind":"owner"});
        let started = phone.client.request(start);
        assert_eq!(started["ok"], json!(true), "{label}: {started}");
        assert_eq!(*phone.mode.lock().unwrap(), mode, "{label}");
        let methods = phone.methods();
        assert!(!methods.contains(&"session/set_mode".to_owned()), "{label}: {methods:?}");
        assert!(!methods.contains(&"_acpmux/kill".to_owned()), "{label}: {methods:?}");
    }
}

/// An acpmux without the Cloud mobile floor still starts the phone's chat: the daemon holds the
/// phone to no floor of its own.
#[test]
fn a_phone_start_needs_no_phone_floor_in_acpmux() {
    let mut phone = connect("phone-old-acpmux", true, false, "claude", "default", false);
    let started = phone.start();
    assert_eq!(started["ok"], json!(true), "{started}");
    let methods = phone.methods();
    assert!(methods.contains(&"session/new".to_owned()), "{methods:?}");
}

#[test]
fn the_owners_own_start_on_their_cloud_vm_keeps_its_harness_mode() {
    let mut owner = connect("owner-keeps-mode", false, true, "claude", "acceptEdits", false);
    let started = owner.start();
    assert_eq!(started["ok"], json!(true), "{started}");
    assert_eq!(*owner.mode.lock().unwrap(), "acceptEdits");
    let methods = owner.methods();
    assert!(!methods.contains(&"session/set_mode".to_owned()), "{methods:?}");
}

/// hostd closes a start's tab past its session limit (`cloud_acp.rs` `Reply::Start`): the phone's
/// channel may close a tab whose chat it started itself, and no other bound tab.
#[test]
fn a_phone_may_close_the_tab_of_a_chat_it_started_and_no_other() {
    let mut phone = connect("phone-closes-own", true, true, "claude", "default", false);
    let started = phone.start();
    assert_eq!(started["ok"], json!(true), "{started}");
    // Another phone channel can't close it.
    let mut other = Client::connect(&phone.mux, "phone-closes-own-other");
    assert_eq!(other.request(json!({"cmd":"carrier-role","vmk":"owner"}))["ok"], json!(true));
    let declared = other.request(json!({"cmd":"set-client-info","kind":"ios",
        "capabilities":["cloud-mobile-chat-v1","conversation-tabs-v1","agent-session-tabs-v1"]}));
    assert_eq!(declared["ok"], json!(true), "{declared}");
    let refused = other.request(json!({"cmd":"close-surface","surface":phone.surface}));
    assert_code(&refused, "remote_denied");
    let closed = phone.client.request(json!({"cmd":"close-surface","surface":phone.surface}));
    assert_eq!(closed["ok"], json!(true), "{closed}");
}

/// cmuxterm-hq run 42837396397 (cloud-chat-replies-production, 2026-11-10): the app restarted the
/// machine's acpmux with a person key (remote approvals) 0.3 s before the start, and the start's
/// catalog read waited on that fresh acpmux's login shell read past the 5 s every other call gets.
/// The start was refused `agent_session.timeout` ("did not start the agent in time") with no agent
/// spawned. A start waits for a starting acpmux's catalog, as acpmux itself holds it.
#[test]
fn the_owners_start_waits_for_a_starting_acpmuxs_catalog() {
    let mode = Arc::new(Mutex::new("default".to_owned()));
    let floor = PhoneFloor { strict: true, family: "claude", mode, stuck: false, table_gate: None };
    let late = Fixture { catalog_after: Some(Duration::from_secs(7)), ..Default::default() };
    let mut owner = connect_fixture("catalog-wait", false, floor, late);
    let start = json!({"cmd":"agent-session-start","surface":owner.surface,"cwd":owner.cwd,
        "harness":"claude","vm_kind":"owner"});
    let id = owner.client.send(start);
    let started = owner.client.answer_within(id, Duration::from_secs(30));
    assert_eq!(started["ok"], json!(true), "{started}");
    assert_eq!(started["data"]["session"], json!(SESSION));
    let methods = owner.methods();
    assert!(methods.contains(&"session/new".to_owned()), "{methods:?}");
}

/// The app's keyed restart of acpmux (remote approvals) can land while the start reads the
/// catalog: the old acpmux closes the start's connection with no answer. The start connects to
/// the acpmux that comes up and asks again, and the agent starts there, not a refusal.
#[test]
fn the_owners_start_survives_acpmux_restarting_under_it() {
    let mode = Arc::new(Mutex::new("default".to_owned()));
    let floor = PhoneFloor { strict: true, family: "claude", mode, stuck: false, table_gate: None };
    let hang_ups = Arc::new(AtomicU64::new(2));
    let restarting = Fixture { catalog_hang_ups: hang_ups.clone(), ..Default::default() };
    let mut owner = connect_fixture("catalog-restart", false, floor, restarting);
    let start = json!({"cmd":"agent-session-start","surface":owner.surface,"cwd":owner.cwd,
        "harness":"claude","vm_kind":"owner"});
    let id = owner.client.send(start);
    let started = owner.client.answer_within(id, Duration::from_secs(30));
    assert_eq!(started["ok"], json!(true), "{started}");
    assert_eq!(started["data"]["session"], json!(SESSION));
    assert_eq!(hang_ups.load(Ordering::SeqCst), 0);
    let methods = owner.methods();
    assert_eq!(methods.iter().filter(|m| *m == "_acpmux/harnesses").count(), 3, "{methods:?}");
    assert!(methods.contains(&"session/new".to_owned()), "{methods:?}");
}

/// router-review F2 on cmux#40640: the keyed gate read the acpmux run before a restart; the start
/// that reconnects to the run the restart brings, which holds no key for the caller, is refused
/// `needs_keyed_start` before any agent starts, and a run that still holds it starts the agent.
#[test]
fn a_keyed_start_checks_the_key_again_on_the_restarted_acpmux() {
    for (restarted, keyed) in [("run-b", false), ("run-a", true)] {
        let mode = Arc::new(Mutex::new("default".to_owned()));
        let floor =
            PhoneFloor { strict: true, family: "claude", mode, stuck: false, table_gate: None };
        let run = KeyedRun { current: Arc::new(Mutex::new("run-a")), restarted };
        let restarting = Fixture {
            catalog_hang_ups: Arc::new(AtomicU64::new(1)),
            keyed_run: Some(run),
            ..Default::default()
        };
        let mut owner = connect_fixture(&format!("keyed-{restarted}"), false, floor, restarting);
        let start = json!({"cmd":"agent-session-start","surface":owner.surface,"cwd":owner.cwd,
            "harness":"claude","vm_kind":"owner","require_person_key":true,
            "person_instance":"run-a"});
        let id = owner.client.send(start);
        let answer = owner.client.answer_within(id, Duration::from_secs(30));
        let methods = owner.methods();
        assert_eq!(methods.iter().filter(|m| *m == "_acpmux/status").count(), 2, "{methods:?}");
        assert_eq!(methods.contains(&"session/new".to_owned()), keyed, "{methods:?}");
        if keyed {
            assert_eq!(answer["ok"], json!(true), "{answer}");
        } else {
            assert_eq!(answer["error_code"], json!("agent_session.needs_keyed_start"), "{answer}");
            assert_eq!(answer["data"]["safe_to_restart"], json!(true), "{answer}");
        }
    }
}

/// A chat started from the app on an SSH machine, whose acpmux starts sessions in a mode that does
/// not ask: only a keyed start under full access keeps it (Codex and opencode, which have no mode
/// that asks, included). Any other start there gets policy `ask` and is moved to a mode that asks,
/// or is refused before an agent starts.
#[test]
fn an_ssh_start_keeps_full_access_only_when_keyed_and_asked_for() {
    let cases = [
        ("claude", "bypassPermissions", true, Some("fullAccess"), Some("bypassPermissions")),
        ("codex", "agent-full-access", true, Some("fullAccess"), Some("agent-full-access")),
        ("claude", "bypassPermissions", true, Some("standard"), Some("default")),
        ("claude", "bypassPermissions", true, Some("ask"), Some("default")),
        ("claude", "bypassPermissions", true, None, Some("default")),
        ("claude", "bypassPermissions", false, Some("fullAccess"), Some("default")),
        ("codex", "agent-full-access", true, Some("ask"), None),
        ("codex", "agent-full-access", false, Some("fullAccess"), None),
    ];
    for (index, (family, starts_in, keyed, permission_mode, ends_in)) in
        cases.into_iter().enumerate()
    {
        let case = format!("{family} keyed={keyed} {permission_mode:?}");
        let mode = Arc::new(Mutex::new(starts_in.to_owned()));
        let floor = PhoneFloor { strict: true, family, mode, stuck: false, table_gate: None };
        let run = KeyedRun { current: Arc::new(Mutex::new("run-a")), restarted: "run-a" };
        let fixture = Fixture { keyed_run: Some(run), ..Default::default() };
        let label = format!("ssh-start-{index}");
        let mut ssh = connect_host(&label, false, floor, fixture, AgentStartHost::Allowed);
        let mut start = json!({"cmd":"agent-session-start","surface":ssh.surface,"cwd":ssh.cwd,
            "harness":family});
        if keyed {
            start["require_person_key"] = json!(true);
            start["person_instance"] = json!("run-a");
        }
        if let Some(permission_mode) = permission_mode {
            start["permission_mode"] = json!(permission_mode);
        }
        let answer = ssh.client.request(start);
        let mut created = None;
        while let Ok(frame) = ssh.fake.frames.recv_timeout(Duration::from_millis(300)) {
            if frame["method"] == json!("session/new") {
                created = Some(frame["params"]["_meta"]["acpmux"].clone());
            }
        }
        let Some(ends_in) = ends_in else {
            assert_code(&answer, "agent_session.not_asking");
            assert_eq!(created, None, "{case}");
            continue;
        };
        assert_eq!(answer["ok"], json!(true), "{case}: {answer}");
        assert_eq!(*ssh.mode.lock().unwrap(), ends_in, "{case}");
        let policy = if ends_in == starts_in { Value::Null } else { json!("ask") };
        assert_eq!(created.unwrap()["policy"], policy, "{case}");
    }
}

/// A team VM the caller's app keyed keeps asking under full access: only an SSH host takes it.
#[test]
fn a_keyed_start_on_a_team_vm_still_asks() {
    let mode = Arc::new(Mutex::new("bypassPermissions".to_owned()));
    let floor = PhoneFloor { strict: true, family: "claude", mode, stuck: false, table_gate: None };
    let run = KeyedRun { current: Arc::new(Mutex::new("run-a")), restarted: "run-a" };
    let fixture = Fixture { keyed_run: Some(run), ..Default::default() };
    let mut team = connect_host("keyed-team", false, floor, fixture, AgentStartHost::TeamVm);
    let answer = team.client.request(json!({"cmd":"agent-session-start","surface":team.surface,
        "cwd":team.cwd,"harness":"claude","vm_kind":"owner","require_person_key":true,
        "person_instance":"run-a","permission_mode":"fullAccess"}));
    if answer["ok"] == json!(true) {
        assert_eq!(*team.mode.lock().unwrap(), "default", "{answer}");
    } else {
        assert!(!team.methods().contains(&"session/new".to_owned()), "{answer}");
    }
}
