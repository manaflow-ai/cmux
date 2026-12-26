//! The settings only the person at this machine changes (schema `agent_refusal: person`): where a
//! cmux app can prove itself, `origin: "user"` or `"app"` from any other connection (a terminal,
//! another Mac's client through its circuit here) changes none of them. Every other setting stays
//! as free as it was.

use super::*;
use crate::mux::settings::SettingsPaths;

const PAIRING: &str = "mobile.autoApprovePhones";
/// User-only, and no security setting: `--origin user` still changes it.
const FREE: &str = "palette.pins";

struct Rig {
    mux: Arc<Mux>,
    dir: cmux_unix_socket::TestDir,
}

/// A daemon with its settings owner; with `app`, one a cmux app gave its install key.
fn rig(name: &str, app: bool) -> Rig {
    let dir = cmux_unix_socket::short_test_dir(&format!("ps-{name}"));
    let mux = test_mux();
    assert!(mux.start_settings_owner(SettingsPaths {
        config: dir.path().join("cmux-next.json"),
        seed: None,
        state_dir: Some(dir.path().to_path_buf()),
        reader: Box::new(cmux_config::managed::FixedManagedReader::default()),
        watch: false,
    }));
    if app {
        let key = FrontendKey::parse(&format!("cmuxik1 install-1 {}", "ab".repeat(32))).unwrap();
        assert!(install_frontend_key(&mux, key));
    }
    Rig { mux, dir }
}

struct Conn {
    client: u64,
    writer: MessageWriter,
    outbound: Arc<BoundedOutbound>,
    scheduler: Arc<ConnectionSurfaceScheduler>,
}

impl Rig {
    /// A local connection that proves nothing: a terminal, or another Mac's circuit.
    fn unproved(&self) -> Conn {
        let (writer, outbound) = captured_writer();
        let client = self.mux.control_clients().register(ClientTransport::Unix, writer.clone());
        let scheduler =
            Arc::new(ConnectionSurfaceScheduler::new(self.mux.surface_operation_admission.clone()));
        Conn { client, writer, outbound, scheduler }
    }

    fn app(&self) -> Conn {
        let conn = self.unproved();
        origin_gate::set_role_for_test(&self.mux, conn.client, "main");
        origin_gate::set_verified_app_for_test(&self.mux, conn.client, true);
        conn
    }

    fn send(&self, conn: &Conn, operation: &str, mut params: Value) -> Value {
        params["machine"] = json!("current");
        params["session"] = json!("current");
        let id = uuid::Uuid::new_v4().to_string();
        let line = json!({"protocol": "cmux.protocol/2", "type": "request", "id": id,
            "operation": operation, "idempotency_key": id, "params": params});
        assert!(handle_connection_message(
            &self.mux,
            conn.client,
            &line.to_string(),
            &conn.writer,
            &conn.scheduler
        ));
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(30);
        loop {
            if let Some(reply) = conn.outbound.try_pop() {
                return serde_json::from_str(&reply).unwrap();
            }
            assert!(std::time::Instant::now() < deadline, "no reply to {operation}");
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }

    fn file(&self) -> Value {
        let text = std::fs::read_to_string(self.dir.path().join("cmux-next.json"));
        // An undo of the first write leaves the file it began with: no text.
        match text.as_deref().map(str::trim) {
            Err(_) | Ok("") => json!({}),
            Ok(text) => serde_json::from_str(text).unwrap(),
        }
    }
}

fn refused(reply: &Value) {
    assert_eq!(reply["ok"], false, "{reply}");
    assert_eq!(reply["error"]["code"], "settings.agent_refused", "{reply}");
    assert_eq!(reply["error"]["details"]["reason"], "person", "{reply}");
    assert!(reply["error"]["message"].as_str().unwrap().contains("person at this machine"));
}

#[test]
fn a_caller_that_only_says_it_is_the_person_changes_no_security_setting() {
    let rig = rig("claimed", true);
    let terminal = rig.unproved();
    for origin in ["user", "app"] {
        for (operation, params) in [
            ("settings.set", json!({"key": PAIRING, "value": true})),
            ("settings.set", json!({"key": "updates.channel", "value": "canary"})),
            ("settings.reset", json!({"key": PAIRING})),
            (
                "settings.edit",
                json!({"edits": [
                    {"op": "set", "key": FREE, "value": ["a"]},
                    {"op": "set", "path": ["mobile", "autoApprovePhones"], "value": true},
                ]}),
            ),
        ] {
            let mut params = params;
            params["origin"] = json!(origin);
            refused(&rig.send(&terminal, operation, params));
        }
    }
    assert_eq!(rig.file(), json!({}), "a refused write changed the file");
    // Another setting of the person's stays as free as it was.
    let set = json!({"key": FREE, "value": ["a"], "origin": "user"});
    let reply = rig.send(&terminal, "settings.set", set);
    assert_eq!(reply["ok"], true, "{reply}");
}

/// Undo, restore, a group's reset, a reset of the object above the key and Reset All take a
/// security setting back or away too.
#[test]
fn no_other_write_reaches_a_security_setting() {
    let rig = rig("around", true);
    let (app, terminal) = (rig.app(), rig.unproved());
    let on = json!({"key": PAIRING, "value": true, "origin": "app"});
    let reply = rig.send(&app, "settings.set", on);
    assert_eq!(reply["ok"], true, "the app's own write: {reply}");
    let before = rig.file();
    refused(&rig.send(&terminal, "settings.undo", json!({"origin": "user"})));
    refused(&rig.send(&terminal, "settings.reset_all", json!({"origin": "user"})));
    for origin in ["user", "cli"] {
        let above = json!({"path": ["mobile"], "origin": origin});
        refused(&rig.send(&terminal, "settings.reset", above));
    }
    assert_eq!(rig.file(), before);
    let reply = rig.send(&app, "settings.undo", json!({"origin": "app"}));
    assert_eq!(reply["ok"], true, "the app's own undo: {reply}");
    assert_eq!(rig.file(), json!({}));
}

/// A server has no cmux app to prove the person: its terminal keeps the setting.
#[test]
fn a_machine_with_no_app_keeps_its_terminal() {
    let rig = rig("server", false);
    let terminal = rig.unproved();
    let on = json!({"key": PAIRING, "value": true, "origin": "user"});
    let reply = rig.send(&terminal, "settings.set", on);
    assert_eq!(reply["ok"], true, "{reply}");
}

/// The keys, each named: one more or one less is a decision, not an accident.
#[test]
fn the_security_settings_are_these() {
    let person: Vec<&str> = cmux_config::Schema::embedded()
        .rows
        .iter()
        .filter(|row| row.agent_refusal.as_deref() == Some("person"))
        .map(|row| row.key.as_str())
        .collect::<std::collections::BTreeSet<_>>()
        .into_iter()
        .collect();
    assert_eq!(
        person,
        [
            "agents.appControl",
            "agents.defaultPermissionMode",
            "agents.sandbox.mode",
            "agents.sandbox.network",
            "agents.trust.autoTrust",
            "agents.trust.ownOrgs",
            "agents.trust.projectRoots",
            "chief.permissionMode",
            "computerUse.allowForeground",
            "computerUse.allowOwnMachines",
            "computerUse.cursorTag",
            "computerUse.deniedApps",
            "computerUse.floatingPreview",
            "computerUse.livePreview",
            "computerUse.menus",
            "computerUse.mode",
            "computerUse.pauseOnTakeover",
            "computerUse.settle",
            "computerUse.showCursor",
            "computerUse.whileLocked",
            "deviceHub.url",
            "labs.machineJoin",
            "macScreen.onlyPersonStartsViewing",
            "macScreen.shareWithoutAsking",
            "mobile.allowIPhoneConnections",
            "mobile.autoApprovePhones",
            "mobile.phoneFolderAccess",
            "mobile.siteDataHandoff",
            "mobile.startFromPhone",
            "phone.cloudDesktop",
            "phone.cloudReplica",
            "remote.agentShareIdleMinutes",
            "remote.endSharingOnQuit",
            "sessions.allowFullAccess",
            "sessions.lockdown",
            "sessions.lockdownHarnesses",
            "sessions.lockdownModels",
            "updates.channel",
        ]
    );
}
