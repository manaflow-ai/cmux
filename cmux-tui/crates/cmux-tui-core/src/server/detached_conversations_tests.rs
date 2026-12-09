//! `detached-conversations-v1` at the command boundary: a chat with no tab
//! here is made under the client's id (again: the same one), its surface
//! cannot attach until `agent-session-start` binds a session in this
//! machine's acpmux (the fake), and then it attaches like a chat tab. This is
//! the daemon half of a chat started from another computer's pane: the chat
//! runs on this daemon's machine.

use super::super::agent_session_attach_tests::{
    Client, FakeAcpmux, Fixture, PhoneFloor, SESSION, assert_code, mux_with, run,
};
use super::*;
use crate::server::AgentStartHost;
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
use crate::state::detached_conversations::DETACHED_CONVERSATION_SURFACE_BASE;

const ID: &str = "00112233445566778899aabbccddeeff";

fn fake_mux(label: &str) -> (FakeAcpmux, Arc<Mux>) {
    let floor = PhoneFloor {
        strict: true,
        family: "claude",
        mode: Arc::new(Mutex::new("default".to_owned())),
        stuck: false,
        table_gate: None,
    };
    let fake = FakeAcpmux::start_with(
        label,
        Fixture { start_folder_trusted: Some(true), phone: Some(floor), ..Default::default() },
    );
    let mux = mux_with(&fake, label);
    mux.set_agent_start_host(Arc::new(|| AgentStartHost::OwnerCloud));
    (fake, mux)
}

#[test]
fn new_detached_conversation_is_idempotent_by_id() {
    let (_fake, mux) = fake_mux("detached-idempotent");
    let made = run(&mux, json!({"cmd":"new-detached-conversation","id":ID,"harness":"claude"}));
    assert_eq!(made["id"], ID, "{made}");
    assert_eq!(made["replayed"], json!(false), "{made}");
    assert!(made["session"].is_null(), "{made}");
    let surface = made["surface"].as_u64().unwrap();
    assert!(surface > DETACHED_CONVERSATION_SURFACE_BASE, "{made}");
    assert!(surface < 1 << 53, "a JSON client keeps it exact");
    let again = run(&mux, json!({"cmd":"new-detached-conversation","id":ID}));
    assert_eq!(again["replayed"], json!(true), "{again}");
    assert_eq!(again["surface"], made["surface"], "{again}");
    let read = run(&mux, json!({"cmd":"detached-conversation","id":ID}));
    assert_eq!(read, json!({"id":ID,"surface":surface,"session":null,"harness":"claude"}));
    // No workspace, pane or tab lists it.
    let tree = run(&mux, json!({"cmd":"list-workspaces"}));
    assert!(!tree.to_string().contains(&format!("\"surface\":{surface}")), "{tree}");
    mux.shutdown();
}

#[test]
fn malformed_and_unknown_ids_are_refused() {
    let (_fake, mux) = fake_mux("detached-refused");
    let command = |request: Value| -> anyhow::Result<Value> {
        let command: Command = serde_json::from_value(request)?;
        let outbound = Arc::new(BoundedOutbound::default());
        let writer = MessageWriter::new(QueuedSink { outbound, control: None });
        use crate::server::remote_relay::MuxRemoteRelayTestExt;
        handle_command(&mux, mux.local_test_client(0), command, &writer)
    };
    assert!(command(json!({"cmd":"new-detached-conversation","id":"not-hex"})).is_err());
    assert!(command(json!({"cmd":"detached-conversation","id":ID})).is_err());
    mux.shutdown();
}

/// A pending conversation refuses attach; `agent-session-start` on its
/// surface starts the chat in this machine's acpmux and binds it once, after
/// which it reads its session and attaches.
#[test]
fn a_detached_conversation_starts_here_and_then_attaches() {
    let label = "detached-start";
    let (fake, mux) = fake_mux(label);
    let made = run(&mux, json!({"cmd":"new-detached-conversation","id":ID,"harness":"claude"}));
    let surface = made["surface"].as_u64().unwrap();
    let mut client = Client::connect(&mux, label);
    let stamped = client.request(json!({"cmd":"carrier-role","vmk":"owner"}));
    assert_eq!(stamped["ok"], json!(true), "{stamped}");

    let pending = client.request(json!({"cmd":"agent-session-attach","surface":surface,
                                        "limit":400,"kinds":["transcript"]}));
    assert_code(&pending, "agent_session.unknown_tab");

    let directory = PathBuf::from(format!("/tmp/cmux-{label}-{}", std::process::id()));
    std::fs::create_dir_all(&directory).unwrap();
    let started = client.request(json!({"cmd":"agent-session-start","surface":surface,
        "cwd":directory.to_string_lossy(),"harness":"claude","vm_kind":"owner"}));
    assert_eq!(started["ok"], json!(true), "{started}");
    assert_eq!(started["data"]["session"], SESSION, "{started}");
    let mut new_sessions = 0;
    while let Ok(frame) = fake.frames.recv_timeout(Duration::from_millis(300)) {
        if frame["method"] == json!("session/new") {
            new_sessions += 1;
        }
    }
    assert_eq!(new_sessions, 1, "the chat started in this machine's acpmux");

    let read = run(&mux, json!({"cmd":"detached-conversation","id":ID}));
    assert_eq!(read["session"], SESSION, "{read}");
    let again = client.request(json!({"cmd":"agent-session-start","surface":surface,
        "cwd":directory.to_string_lossy(),"harness":"claude","vm_kind":"owner"}));
    assert_code(&again, "agent_session.bound");

    let attached = client.request(json!({"cmd":"agent-session-attach","surface":surface,
                                         "limit":400,"kinds":["transcript"]}));
    assert_eq!(attached["ok"], json!(true), "{attached}");
    mux.shutdown();
}
