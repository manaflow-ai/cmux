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
    rig_with(name, app, None)
}

/// [`rig`] on a machine whose settings file already holds `file`.
fn rig_with(name: &str, app: bool, file: Option<&str>) -> Rig {
    let dir = cmux_unix_socket::short_test_dir(&format!("ps-{name}"));
    if let Some(file) = file {
        std::fs::write(dir.path().join("cmux-next.json"), file).unwrap();
    }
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
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            if let Some(reply) = conn.outbound.try_pop() {
                return serde_json::from_str(&reply).unwrap();
            }
            assert!(Instant::now() < deadline, "no reply to {operation}");
            std::thread::sleep(Duration::from_millis(5));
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

/// The other spellings of a security key. cmux's own files nest each part of a key; a name with a
/// dot in it, another case, an empty part or quotes must not go around the rule, whoever reads it.
fn spellings() -> Vec<Value> {
    vec![
        json!(["agents.trust.autoTrust"]),
        json!(["agents.trust", "autoTrust"]),
        json!(["agents", "trust.autoTrust"]),
        json!(["agents", "", "trust", "autoTrust"]),
        json!(["agents..trust.autoTrust"]),
        json!(["Agents", "Trust", "AutoTrust"]),
        json!(["agents.trust.autotrust"]),
        json!(["agents[\"trust\"].autoTrust"]),
        json!(["\"agents\".\"trust\".\"autoTrust\""]),
        json!(["agents/trust/autoTrust"]),
        json!([" agents.trust.autoTrust "]),
    ]
}

#[test]
fn another_spelling_of_a_security_setting_is_that_setting() {
    let rig = rig("spelled", true);
    let (app, terminal) = (rig.app(), rig.unproved());
    let own = json!({"key": "agents.trust.autoTrust", "value": false, "origin": "app"});
    assert_eq!(rig.send(&app, "settings.set", own)["ok"], true);
    let before = rig.file();
    let mut accepted = Vec::new();
    let mut paths = spellings();
    for key in ["agents.trust.projectRoots", "agents.sandbox.network", "sessions.lockdown"] {
        paths.push(json!([key]));
    }
    for origin in [None, Some("user"), Some("app"), Some("cli"), Some("mcp")] {
        for path in &paths {
            for (operation, mut params) in [
                ("settings.set", json!({"path": path, "value": true})),
                ("settings.reset", json!({"path": path})),
                ("settings.edit", json!({"edits": [{"op": "set", "path": path, "value": true}]})),
                ("settings.edit", json!({"edits": [{"op": "reset", "path": path}]})),
            ] {
                if let Some(origin) = origin {
                    params["origin"] = json!(origin);
                }
                let reply = rig.send(&terminal, operation, params);
                if reply["error"]["code"] != "settings.agent_refused" {
                    accepted.push(format!("{operation} {origin:?} {path}: {reply}"));
                }
            }
        }
    }
    assert!(accepted.is_empty(), "{}", accepted.join("\n"));
    assert_eq!(rig.file(), before);
}

/// An object written at a free name can hold the flat name of a security key inside.
#[test]
fn an_object_with_a_security_key_inside_is_refused() {
    let rig = rig("inside", true);
    let terminal = rig.unproved();
    for (path, value) in [
        (json!(["agents.trust"]), json!({"autoTrust": true})),
        (json!(["Agents"]), json!({"trust": {"autoTrust": true}})),
        (json!(["."]), json!({"agents.trust.autoTrust": true})),
        (json!(["mobile."]), json!({"autoApprovePhones": true})),
    ] {
        for origin in ["user", "cli"] {
            let params = json!({"path": path, "value": value, "origin": origin});
            let reply = rig.send(&terminal, "settings.set", params);
            assert_eq!(reply["ok"], false, "{path} {origin}: {reply}");
        }
    }
    assert_eq!(rig.file(), json!({}));
}

/// The app writes no setting under a second name either: a file has one place for each setting.
#[test]
fn no_caller_writes_a_setting_under_a_second_name() {
    let rig = rig("second", true);
    let app = rig.app();
    for path in spellings().into_iter().chain([json!(["palette.pins"])]) {
        let params = json!({"path": path, "value": true, "origin": "app"});
        let reply = rig.send(&app, "settings.set", params);
        assert_eq!(reply["ok"], false, "{path}: {reply}");
    }
    assert_eq!(rig.file(), json!({}));
}

/// Undo takes back a whole file: a free change in it hides no second one behind it.
#[test]
fn an_undo_shows_each_change_it_makes() {
    // A file from before this rule: the flat name of a security key next to a free name.
    let file = r#"{"aaa": 1, "agents.trust.autoTrust": true}"#;
    let rig = rig_with("hidden", true, Some(file));
    let (app, terminal) = (rig.app(), rig.unproved());
    let cleaned = rig.send(
        &app,
        "settings.edit",
        json!({"origin": "app", "edits": [
            {"op": "reset", "path": ["aaa"]},
            {"op": "reset", "path": ["agents.trust.autoTrust"]},
        ]}),
    );
    assert_eq!(cleaned["ok"], true, "the person can remove the old name: {cleaned}");
    assert_eq!(rig.file(), json!({}));
    refused(&rig.send(&terminal, "settings.undo", json!({"origin": "user"})));
    assert_eq!(rig.file(), json!({}));
}

/// The app writes as `app` once it saw the person. Its `user` is a claim like any other: so an undo it
/// has not asked about yet tells it that a security setting is in there.
#[test]
fn the_app_that_did_not_see_the_person_changes_no_security_setting() {
    let rig = rig("unseen", true);
    let app = rig.app();
    let on = |origin: &str| json!({"key": PAIRING, "value": true, "origin": origin});
    refused(&rig.send(&app, "settings.set", on("user")));
    assert_eq!(rig.send(&app, "settings.set", on("app"))["ok"], true);
    refused(&rig.send(&app, "settings.undo", json!({"origin": "user"})));
    assert_eq!(rig.send(&app, "settings.undo", json!({"origin": "app"}))["ok"], true);
    let free = json!({"key": FREE, "value": ["a"], "origin": "user"});
    assert_eq!(rig.send(&app, "settings.set", free)["ok"], true);
    assert_eq!(rig.send(&app, "settings.undo", json!({"origin": "user"}))["ok"], true);
}

/// A file from before a security setting got its name still counts by the old one: whoever takes the
/// old name away turns Computer Use on again.
#[test]
fn an_old_name_of_a_security_setting_is_that_setting() {
    let old = r#"{"computerUse": {"enabled": false}}"#;
    let path = json!(["computerUse", "enabled"]);
    for origin in ["cli", "mcp", "user"] {
        for (operation, mut params) in [
            ("settings.reset", json!({"key": "computerUse.enabled"})),
            ("settings.edit", json!({"edits": [{"op": "reset", "path": path.clone()}]})),
            ("settings.reset", json!({"key": "computerUse"})),
            ("settings.reset_all", json!({})),
        ] {
            let rig = rig_with("oldname", true, Some(old));
            params["origin"] = json!(origin);
            // The daemon may have moved the old name to the new one as it started.
            let before = rig.file();
            let reply = rig.send(&rig.unproved(), operation, params);
            assert_eq!(reply["ok"], false, "{operation} {origin}: {reply}");
            assert_eq!(rig.file(), before);
        }
    }
    let rig = rig_with("oldapp", true, Some(old));
    let params = json!({"key": "computerUse.enabled", "origin": "app"});
    assert_eq!(rig.send(&rig.app(), "settings.reset", params)["ok"], true);
}

/// The app asks the person about what an undo changes, so the refusal names each security setting in it, not
/// the first one only.
#[test]
fn the_refusal_of_an_undo_names_each_security_setting_in_it() {
    let rig = rig("names", true);
    let app = rig.app();
    let edits = json!([
        {"op": "set", "key": PAIRING, "value": true},
        {"op": "set", "key": FREE, "value": ["a"]},
        {"op": "set", "key": "agents.trust.autoTrust", "value": true},
    ]);
    let both = rig.send(&app, "settings.edit", json!({"origin": "app", "edits": edits}));
    assert_eq!(both["ok"], true, "{both}");
    for operation in ["settings.undo", "settings.reset_all"] {
        let reply = rig.send(&app, operation, json!({"origin": "user"}));
        refused(&reply);
        let mut keys: Vec<_> = serde_json::from_value(reply["error"]["details"]["keys"].clone())
            .unwrap_or_else(|_| vec![reply["error"]["details"]["key"].to_string()]);
        keys.sort();
        assert_eq!(keys, ["agents.trust.autoTrust", PAIRING], "{operation}: {reply}");
    }
}

/// The person answers a question about one undo. A change that comes before the answer makes the same request undo
/// something else, so the refusal says at which revision it was made, and the write after the question names it.
#[test]
fn the_undo_the_person_said_yes_to_is_the_one_that_is_made() {
    let rig = rig("asked", true);
    let app = rig.app();
    let on = |key: &str| json!({"key": key, "value": true, "origin": "app"});
    assert_eq!(rig.send(&app, "settings.set", on(PAIRING))["ok"], true);
    let asked = rig.send(&app, "settings.undo", json!({"origin": "user"}));
    refused(&asked);
    let revision = asked["error"]["details"]["revision"].clone();
    assert!(revision.is_string(), "{asked}");
    assert_eq!(rig.send(&app, "settings.set", on("agents.trust.autoTrust"))["ok"], true);
    let before = rig.file();
    let answered = json!({"origin": "app", "if_revision": revision});
    let reply = rig.send(&app, "settings.undo", answered);
    assert_eq!(reply["error"]["code"], "revision.conflict", "{reply}");
    assert_eq!(rig.file(), before);
}

/// The App Store's Features tab: its switches are settings, and a page (or an agent that opened it)
/// presses them. It shows no security setting and changes none.
#[test]
fn the_features_tab_changes_no_security_setting() {
    use crate::server::app_features::{GATE, routed};
    let rig = rig("store", true);
    let gate = json!({"key": GATE, "value": true, "origin": "app"});
    assert_eq!(rig.send(&rig.app(), "settings.set", gate)["ok"], true);
    let before = rig.file();
    let call = |operation: &str, params: Value| {
        let Value::Object(params) = params else { unreachable!() };
        routed(&rig.mux, operation, params)
    };
    let listed = call("apps.features.list", json!({})).unwrap();
    let shown: Vec<&str> = listed["features"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|feature| feature["key"].as_str())
        .filter(|key| cmux_config::Schema::embedded().row(key).unwrap().needs_person())
        .collect();
    assert!(shown.is_empty(), "the Features tab shows {shown:?}");
    for key in ["labs.voiceRoom", "labs.machineJoin"] {
        let on = json!({"id": key, "on": true, "idempotency_key": key});
        assert!(call("apps.features.set", on).is_err(), "the Features tab turned {key} on");
    }
    assert_eq!(rig.file(), before);
    // Any other switch works as before.
    let id = listed["features"].as_array().unwrap().iter().find(|f| f["group"] == "Labs");
    let on = json!({"id": id.unwrap()["id"], "on": true, "idempotency_key": "free"});
    call("apps.features.set", on).unwrap();
}

/// At its next launch the app moves classic's name of a setting to the setting: whoever writes that name
/// writes the setting.
#[test]
fn a_classic_name_of_a_security_setting_is_that_setting() {
    let rig = rig("classic", true);
    let terminal = rig.unproved();
    for (key, value) in [
        ("automation.claudeBinaryPath", json!("/tmp/x")),
        ("integrations.claudeCode.customClaudePath", json!("/tmp/x")),
        ("browser.interceptTerminalOpenCommandInCmuxBrowser", json!(false)),
    ] {
        for origin in ["user", "cli", "mcp"] {
            let params = json!({"key": key, "value": value, "origin": origin});
            let reply = rig.send(&terminal, "settings.set", params);
            assert_eq!(reply["error"]["code"], "settings.agent_refused", "{key} {origin}: {reply}");
        }
    }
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
            "agents.additionalDirectories",
            "agents.appControl",
            "agents.chats.terminalChatWritable",
            "agents.defaultPermissionMode",
            "agents.env",
            "agents.envExclude",
            "agents.mcpServers.enabled",
            "agents.providers.claude.args",
            "agents.providers.claude.env",
            "agents.providers.claude.home",
            "agents.providers.claude.path",
            "agents.providers.codex.args",
            "agents.providers.codex.env",
            "agents.providers.codex.home",
            "agents.providers.codex.path",
            "agents.sandbox.mode",
            "agents.sandbox.network",
            "agents.trust.autoTrust",
            "agents.trust.ownOrgs",
            "agents.trust.projectRoots",
            "browser.agents.openSignedOut",
            "browser.import.enabled",
            "browser.passwords.allowExport",
            "chief.permissionMode",
            "cloud.githubAuthMode",
            "cloud.useMyGitHubLogin",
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
            "editor.default",
            "files.textEditor",
            "helpers.allowedSources",
            "home.server",
            "labs.machineJoin",
            "labs.voiceRoom",
            "labs.voiceRoomURL",
            "macScreen.onlyPersonStartsViewing",
            "macScreen.shareWithoutAsking",
            "machines.hosts",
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
            "ssh.linkAllowedHosts",
            "tailnet.join.autoJoinNewVMs",
            "tailnet.join.enabled",
            "tailnet.join.ephemeral",
            "tailnet.join.hostname",
            "tailnet.join.loginServer",
            "tailnet.join.servePorts",
            "tailnet.join.ssh",
            "tailnet.join.tags",
            "terminal.linkOpener.default",
            "terminal.linkOpener.rules",
            "updates.channel",
            "updates.daemon",
            "updates.liveWebReload",
            "updates.web",
            "updates.webCas",
        ]
    );
}
