//! Helper app access (server/origin_gate/helper_control.rs): every operation
//! and command has a class, a helper gets what its grant allows as the grant
//! is at that request, and what only a person may do is refused at every
//! level.

use std::collections::BTreeSet;

use serde_json::{Value, json};

use super::*;
use crate::resource::ResourceOperation;
use crate::server::origin_gate::{
    connection_actor, set_local_peer_for_test, set_peer_key_for_test, set_role_for_test,
    set_verified_app_for_test,
};
use crate::server::*;

struct Conn {
    client: u64,
    writer: MessageWriter,
    outbound: Arc<BoundedOutbound>,
    scheduler: Arc<ConnectionSurfaceScheduler>,
}

fn mux(label: &str) -> Arc<Mux> {
    Mux::new_for_test(format!("helper-{label}"), crate::SurfaceOptions::default())
}

fn connect(mux: &Arc<Mux>) -> Conn {
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    Conn { client, writer, outbound, scheduler }
}

/// The verified cmux app's connection.
fn app(mux: &Arc<Mux>) -> Conn {
    let conn = connect(mux);
    set_role_for_test(mux, conn.client, "main");
    set_peer_key_for_test(mux, conn.client, "token:20.1");
    set_verified_app_for_test(mux, conn.client, true);
    conn
}

fn send(mux: &Arc<Mux>, conn: &Conn, request: &Value) -> Value {
    assert!(handle_connection_message(
        mux,
        conn.client,
        &request.to_string(),
        &conn.writer,
        &conn.scheduler
    ));
    let message = conn.outbound.try_pop().expect("a synchronous reply");
    serde_json::from_str(&message).unwrap()
}

/// The helper check alone on one line (legacy commands and other wires): the
/// refusal it wrote, or None when it lets the line through to its owner.
fn gate(mux: &Arc<Mux>, conn: &Conn, line: &Value) -> Option<Value> {
    let keep_open = refuse_line(mux, conn.client, &line.to_string(), &conn.writer)?;
    assert!(keep_open, "a refusal keeps its connection: {line}");
    let message = conn.outbound.try_pop().expect("a refusal");
    Some(serde_json::from_str(&message).unwrap())
}

/// The check of a catalog operation for the helper `key`, as the gate runs
/// it once the actor is resolved.
fn allowed(mux: &Arc<Mux>, key: &str, operation: ResourceOperation) -> bool {
    check_operation(mux, &crate::Actor::Helper { id: key.to_string() }, operation).is_ok()
}

/// A terminal write, a terminal screen read and a chat read: what a `see`
/// helper never gets and a `control` helper does.
const CONTENT_OPERATIONS: [ResourceOperation; 3] = [
    ResourceOperation::TerminalInputWrite,
    ResourceOperation::TerminalScreenRead,
    ResourceOperation::ConversationHistory,
];

/// A `cmux.protocol/2` request; `credential` rides the envelope.
fn v2(operation: &str, mut params: Value, credential: Option<&str>) -> Value {
    params["machine"] = json!("current");
    params["session"] = json!("current");
    let mut request = json!({
        "protocol": "cmux.protocol/2",
        "type": "request",
        "id": "h1",
        "operation": operation,
        "params": params,
    });
    if let Some(credential) = credential {
        request["credential"] = json!(credential);
    }
    request
}

fn legacy(cmd: &str, credential: &str) -> Value {
    json!({"id": 7, "cmd": cmd, "credential": credential})
}

/// The app sets the helper's level; the reply.
fn grant(mux: &Arc<Mux>, app: &Conn, key: &str, access: &str) -> Value {
    send(mux, app, &v2("credential.mint", json!({"helper": key, "access": access}), None))
}

/// The app grants `access` and hands back the helper's credential.
fn granted(mux: &Arc<Mux>, app: &Conn, key: &str, access: &str) -> String {
    let reply = grant(mux, app, key, access);
    assert_eq!(reply["ok"], true, "{reply}");
    assert_eq!(reply["result"]["helper"], key, "{reply}");
    assert_eq!(reply["result"]["access"], access, "{reply}");
    reply["result"]["credential"].as_str().expect("a credential").to_string()
}

/// The helper refusal word of a reply (v2 or legacy), if it is one.
fn refusal(reply: &Value) -> Option<&'static str> {
    let words = [HELPER_ACCESS, PERSON_ONLY];
    if let Some(text) = reply["error"].as_str() {
        return words.into_iter().find(|word| text.starts_with(&format!("{word}: ")));
    }
    if reply["error"]["code"] != "origin.forbidden" {
        return None;
    }
    let reason = reply["error"]["details"]["reason"].as_str()?;
    let word = words.into_iter().find(|word| *word == reason)?;
    let message = reply["error"]["message"].as_str().unwrap_or_default();
    assert!(message.starts_with(&format!("{word}: ")), "the message names the word: {reply}");
    Some(word)
}

fn create(key: &str, credential: Option<&str>) -> Value {
    let mut request = v2("workspace.create", json!({"initial_content": "empty"}), credential);
    request["idempotency_key"] = json!(key);
    request
}

fn list(credential: &str) -> Value {
    v2("workspace.list", json!({}), Some(credential))
}

/// A terminal write, a terminal screen read and a chat read: what a `see`
/// helper never gets and a `control` helper does.
fn content_requests(credential: &str) -> [Value; 3] {
    [
        v2("terminal.input.write", json!({"terminal": "current", "text": "x"}), Some(credential)),
        v2("terminal.screen.read", json!({"terminal": "current"}), Some(credential)),
        v2("conversation.history", json!({"conversation": "c"}), Some(credential)),
    ]
}

/// What only a person may do, as `cmux.protocol/2` requests the helper check
/// is the first to refuse.
fn never_requests(credential: &str) -> Vec<Value> {
    let c = Some(credential);
    vec![
        v2("credential.verify", json!({"credential": credential}), c),
        v2("settings.set", json!({"key": "agents.appControl", "value": "change"}), c),
        v2("settings.reset_all", json!({}), c),
        v2("pairing_request.resolve", json!({"decision": "accept"}), c),
        v2("pairing_request.list", json!({}), c),
        v2("session.shutdown", json!({}), c),
    ]
}

/// The same for requests an older gate may refuse first (the owner gate of
/// mint and rotate, the user-only operations, the app's own): refused
/// either way.
fn guarded_never_requests(credential: &str) -> Vec<Value> {
    let c = Some(credential);
    vec![
        v2("credential.mint", json!({"helper": "other", "access": "control"}), c),
        v2("credential.mint", json!({"acp_session": "acp-1"}), c),
        v2("credential.rotate", json!({}), c),
        v2("origin.confirmation.issue", json!({}), c),
        v2("workspace.agent_folder.set", json!({}), c),
        v2("browser_import.read", json!({}), c),
        v2("git.review.post", json!({}), c),
        v2("cloud.vm.agent_key_create", json!({}), c),
        v2("cloud.machine.chat_secrets", json!({}), c),
        v2("cloud.owner.github_clone_token", json!({}), c),
        v2("terminal.renderer_grant.create", json!({}), c),
        v2("frontend_projection.put", json!({}), c),
    ]
}

const NEVER_COMMANDS: [&str; 12] = [
    "shutdown-daemon",
    "vault-env",
    "page-credential",
    "pairing-response",
    "conversation-agent-token",
    "conversation-bind",
    "cloud-session-set",
    "computer-use-approvals",
    "ws-listen",
    "sidebar-plugin",
    "set-terminal-command-history",
    "mint-terminal-renderer",
];

fn catalog_operations() -> BTreeSet<String> {
    let catalog: Value = serde_json::from_str(crate::packed_catalogs::RESOURCE_OPERATIONS_V2)
        .expect("the checked-in catalog");
    catalog["operations"].as_object().expect("operations").keys().cloned().collect()
}

/// Every legacy command's wire name, read from the exhaustive `wire_name`
/// match (a new `Command` variant does not compile until it has an arm
/// there).
fn legacy_commands() -> BTreeSet<String> {
    let source = include_str!("../connection_frame/command_names.rs");
    let names: BTreeSet<String> = source
        .split("=> \"")
        .skip(1)
        .filter_map(|rest| rest.split_once('"').map(|(name, _)| name.to_string()))
        .collect();
    assert!(names.len() > 300 && names.contains("identify") && names.contains("scroll-surface"));
    names
}

fn assert_lists(see: &[&str], never: &[&str], control: &[&str], all: &BTreeSet<String>) {
    for list in [see, never, control] {
        assert!(list.windows(2).all(|pair| pair[0] < pair[1]), "a list is not sorted and unique");
    }
    let listed: Vec<&str> = see.iter().chain(never).chain(control).copied().collect();
    let unique: BTreeSet<&str> = listed.iter().copied().collect();
    assert_eq!(unique.len(), listed.len(), "a name is in two lists");
    let stale: Vec<&&str> = unique.iter().filter(|name| !all.contains(**name)).collect();
    assert!(stale.is_empty(), "listed but gone: {stale:?}");
}

#[test]
fn every_v2_operation_has_a_helper_class() {
    let all = catalog_operations();
    let unclassified: Vec<&String> =
        all.iter().filter(|name| class_of_operation(name).is_none()).collect();
    assert!(
        unclassified.is_empty(),
        "classify these in server/origin_gate/helper_control/operations.rs (see, control or \
         never; until then every helper is refused them): {unclassified:?}"
    );
    assert_lists(&operations::SEE, &operations::NEVER, &operations::CONTROL, &all);
    assert_eq!(class_of_operation("no.such.operation"), None);
}

#[test]
fn every_legacy_command_has_a_helper_class() {
    let all = legacy_commands();
    let unclassified: Vec<&String> =
        all.iter().filter(|name| class_of_command(name).is_none()).collect();
    assert!(
        unclassified.is_empty(),
        "classify these in server/origin_gate/helper_control/commands.rs (see, control or \
         never; until then every helper is refused them): {unclassified:?}"
    );
    assert_lists(&commands::SEE, &commands::NEVER, &commands::CONTROL, &all);
    assert_eq!(class_of_command("no-such-command"), None);
    // The `apps-*` and `script-*` doors are no `Command`: they have no class.
    assert_eq!(class_of_command("apps-install"), None);
}

#[test]
fn a_credential_word_in_a_name_is_never_whatever_its_list_says() {
    for name in [
        "workspace.cookie.get",
        "browser.cookies.list",
        "terminal.password_fill",
        "pane.passkey.create",
        "session.secret",
        "tab.token.mint",
        "workspace.credential.read",
        "browser.keychain.unlock",
        "vault-env",
        "conversation-agent-token",
        "page-credential",
        "cloud.owner.github_clone_token",
    ] {
        assert!(names_credential(name), "{name}");
        assert_eq!(class_of_operation(name), Some(HelperClass::Never), "{name}");
        assert_eq!(class_of_command(name), Some(HelperClass::Never), "{name}");
    }
    // A word inside a longer segment is no credential word.
    for name in ["terminal.input.keys", "keybindings.set", "send-key", "workspace.list"] {
        assert!(!names_credential(name), "{name}");
    }
    // No listed see or control name has such a word (the guard would hide it).
    for name in operations::SEE.iter().chain(&operations::CONTROL) {
        assert!(!names_credential(name), "{name}");
    }
    for name in commands::SEE.iter().chain(&commands::CONTROL) {
        assert!(!names_credential(name), "{name}");
    }
}

#[test]
fn what_already_needs_the_person_is_never_a_helpers() {
    let all = catalog_operations();
    for name in crate::request_origin::USER_ONLY_OPERATIONS {
        if all.contains(name) {
            assert_eq!(class_of_operation(name), Some(HelperClass::Never), "{name}");
        }
    }
    for name in ["credential.mint", "credential.rotate", "credential.verify"] {
        assert_eq!(class_of_operation(name), Some(HelperClass::Never), "{name}");
    }
    // See is reads of the layout only: no mutation but the caller's own
    // connection housekeeping.
    for name in operations::SEE {
        let operation: crate::resource::ResourceOperation =
            serde_json::from_value(json!(name)).expect("a catalog operation");
        assert!(!operation.is_mutation(), "{name} is a mutation");
    }
}

#[test]
fn decide_follows_the_level() {
    let grant = |access| HelperGrant { access, name: None };
    let (see, control) = (grant(HelperAccess::See), grant(HelperAccess::Control));
    assert_eq!(decide(Some(&see), Some(HelperClass::See)), Ok(()));
    assert_eq!(decide(Some(&control), Some(HelperClass::See)), Ok(()));
    assert_eq!(decide(Some(&control), Some(HelperClass::Control)), Ok(()));
    let low = decide(Some(&see), Some(HelperClass::Control)).unwrap_err();
    assert_eq!(low.word(), HELPER_ACCESS);
    assert_eq!(
        low.text("terminal.input.write"),
        "helper_access: terminal.input.write needs control; this helper has see"
    );
    for grant in [&see, &control] {
        let never = decide(Some(grant), Some(HelperClass::Never)).unwrap_err();
        assert_eq!(never, Refusal::PersonOnly);
        assert_eq!(
            never.text("credential.mint"),
            "person_only: credential.mint: only a person in cmux can do this"
        );
        assert_eq!(decide(Some(grant), None).unwrap_err().word(), HELPER_ACCESS);
    }
    for class in
        [None, Some(HelperClass::See), Some(HelperClass::Control), Some(HelperClass::Never)]
    {
        let none = decide(None, class).unwrap_err();
        assert_eq!(none.word(), HELPER_ACCESS, "{class:?}");
        assert!(none.text("x").ends_with("this helper has no access"), "{}", none.text("x"));
    }
}

#[test]
fn a_helper_with_no_grant_is_refused_a_read_and_a_write() {
    let mux = mux("no-grant");
    let app = app(&mux);
    let credential = granted(&mux, &app, "hk-none", "see");
    let removed = grant(&mux, &app, "hk-none", "none");
    assert_eq!(removed["ok"], true, "{removed}");
    assert_eq!(removed["result"]["credential"], Value::Null, "{removed}");
    assert_eq!(removed["result"]["access"], "none", "{removed}");
    assert_eq!(mux.helper_grant("hk-none"), None);

    let helper = connect(&mux);
    let before = mux.workspace_registry.lock().unwrap().resource_mutation_count_for_test().unwrap();
    assert_eq!(refusal(&send(&mux, &helper, &list(&credential))), Some(HELPER_ACCESS));
    let write = send(&mux, &helper, &create("no-grant-create", Some(&credential)));
    assert_eq!(refusal(&write), Some(HELPER_ACCESS), "{write}");
    assert!(write["error"]["message"].as_str().unwrap().contains("no access"), "{write}");
    for line in [legacy("list-workspaces", &credential), legacy("new-workspace", &credential)] {
        let reply = gate(&mux, &helper, &line).expect("a refusal");
        assert_eq!(refusal(&reply), Some(HELPER_ACCESS), "{line}: {reply}");
    }
    let after = mux.workspace_registry.lock().unwrap().resource_mutation_count_for_test().unwrap();
    assert_eq!(before, after, "a refused helper request committed");
    mux.shutdown();
}

#[test]
fn a_see_helper_reads_the_layout_and_nothing_else() {
    let mux = mux("see");
    let app = app(&mux);
    let credential = granted(&mux, &app, "hk-see", "see");
    let helper = connect(&mux);

    let listed = send(&mux, &helper, &list(&credential));
    assert_eq!(listed["ok"], true, "{listed}");
    let ping = send(&mux, &helper, &v2("session.ping", json!({}), Some(&credential)));
    assert_eq!(ping["ok"], true, "{ping}");
    for operation in [
        ResourceOperation::ScreenList,
        ResourceOperation::PaneList,
        ResourceOperation::TabList,
        ResourceOperation::TerminalList,
        ResourceOperation::TerminalGet,
        ResourceOperation::AgentList,
        ResourceOperation::SessionEvents,
    ] {
        assert!(allowed(&mux, "hk-see", operation), "{}", operation.wire_name());
    }
    for cmd in ["identify", "ping", "list-workspaces", "list-terminals", "list-agents"] {
        let refused = gate(&mux, &helper, &legacy(cmd, &credential));
        assert_eq!(refused, None, "{cmd}");
    }

    // A see helper cannot write to a terminal through the daemon, read a
    // terminal's screen or a chat, or change the layout.
    for request in content_requests(&credential) {
        let reply = send(&mux, &helper, &request);
        assert_eq!(refusal(&reply), Some(HELPER_ACCESS), "{request}: {reply}");
        let message = reply["error"]["message"].as_str().unwrap();
        assert!(message.ends_with("needs control; this helper has see"), "{message}");
    }
    for operation in CONTENT_OPERATIONS {
        assert!(!allowed(&mux, "hk-see", operation), "{}", operation.wire_name());
    }
    let change = send(&mux, &helper, &create("see-create", Some(&credential)));
    assert_eq!(refusal(&change), Some(HELPER_ACCESS), "{change}");
    for cmd in ["send", "read-screen", "read-scrollback", "conversation-history", "new-workspace"] {
        let reply = gate(&mux, &helper, &legacy(cmd, &credential)).expect("a refusal");
        assert_eq!(refusal(&reply), Some(HELPER_ACCESS), "{cmd}: {reply}");
        assert_eq!(reply["id"], 7, "{reply}");
    }
    let stored = mux.workspace_registry.lock().unwrap();
    assert_eq!(stored.resource_mutation_actor_for_test("see-create").unwrap(), None);
    drop(stored);
    mux.shutdown();
}

#[test]
fn a_control_helper_does_what_the_command_line_can_and_is_recorded_as_the_helper() {
    let mux = mux("control");
    let app = app(&mux);
    let credential = granted(&mux, &app, "hk-control", "control");
    let helper = connect(&mux);

    let created = send(&mux, &helper, &create("control-create", Some(&credential)));
    assert_eq!(created["ok"], true, "{created}");
    let stored = mux.workspace_registry.lock().unwrap();
    assert_eq!(
        stored.resource_mutation_actor_for_test("control-create").unwrap().as_deref(),
        Some("helper:hk-control")
    );
    drop(stored);
    // The check lets terminal and chat requests through (what they answer
    // is their owner's).
    for operation in CONTENT_OPERATIONS {
        assert!(allowed(&mux, "hk-control", operation), "{}", operation.wire_name());
    }
    assert_eq!(send(&mux, &helper, &list(&credential))["ok"], true);
    for cmd in ["list-workspaces", "send", "read-screen", "new-workspace", "subscribe"] {
        assert_eq!(gate(&mux, &helper, &legacy(cmd, &credential)), None, "{cmd}");
    }
    mux.shutdown();
}

#[test]
fn what_only_a_person_may_do_is_refused_at_every_level() {
    let mux = mux("never");
    let app = app(&mux);
    let helper = connect(&mux);
    for (key, level) in [("hk-never-see", "see"), ("hk-never-control", "control")] {
        let credential = granted(&mux, &app, key, level);
        for request in never_requests(&credential) {
            let reply = send(&mux, &helper, &request);
            assert_eq!(refusal(&reply), Some(PERSON_ONLY), "{level} {request}: {reply}");
        }
        for request in guarded_never_requests(&credential) {
            let reply = send(&mux, &helper, &request);
            assert_eq!(reply["error"]["code"], "origin.forbidden", "{level} {request}: {reply}");
            let operation: ResourceOperation =
                serde_json::from_value(request["operation"].clone()).unwrap();
            assert!(!allowed(&mux, key, operation), "{level} {request}");
        }
        for cmd in NEVER_COMMANDS {
            let reply = gate(&mux, &helper, &legacy(cmd, &credential)).expect("a refusal");
            assert_eq!(refusal(&reply), Some(PERSON_ONLY), "{level} {cmd}: {reply}");
        }
        // The helper's own entry is as the app set it.
        assert_eq!(mux.helper_grant(key).map(|grant| grant.access.wire()), Some(level));
        assert_eq!(mux.helper_grant("other"), None, "a helper granted a helper");
    }
    mux.shutdown();
}

#[test]
fn only_the_app_sets_a_helpers_level() {
    let mux = mux("self-grant");
    let app = app(&mux);
    let credential = granted(&mux, &app, "hk-self", "see");
    let raise = |credential: Option<&str>| {
        v2("credential.mint", json!({"helper": "hk-self", "access": "control"}), credential)
    };
    // The helper itself, on a plain connection and on the app's.
    let plain = connect(&mux);
    for conn in [&plain, &app] {
        let reply = send(&mux, conn, &raise(Some(&credential)));
        assert_eq!(reply["error"]["code"], "origin.forbidden", "{reply}");
    }
    // A plain local connection without a credential.
    let reply = send(&mux, &plain, &raise(None));
    assert_eq!(reply["error"]["details"]["reason"], "credential_owner_only", "{reply}");
    // A process in a terminal, with and without a terminal's credential.
    let surface = mux
        .new_workspace_as(&crate::Actor::Daemon, None, Some((80, 24)))
        .expect("a terminal workspace");
    let terminal = surface.terminal_public_id().expect("the terminal id");
    let terminal_credential = mux.mint_terminal_credential(&terminal).expect("a credential");
    let in_terminal = connect(&mux);
    set_local_peer_for_test(
        &mux,
        in_terminal.client,
        crate::request_origin::LocalPeer::Terminal(terminal.as_str().to_string()),
    );
    for credential in [None, Some(terminal_credential.as_str())] {
        let reply = send(&mux, &in_terminal, &raise(credential));
        assert_eq!(reply["error"]["details"]["reason"], "credential_owner_only", "{reply}");
    }
    assert_eq!(mux.helper_grant("hk-self").map(|grant| grant.access), Some(HelperAccess::See));
    mux.shutdown();
}

#[test]
fn narrowing_and_removing_hold_from_the_next_request() {
    let mux = mux("revoke");
    let app = app(&mux);
    let credential = granted(&mux, &app, "hk-revoke", "control");
    let helper = connect(&mux);
    assert_eq!(send(&mux, &helper, &create("revoke-1", Some(&credential)))["ok"], true);

    // Control to see: the same credential, the next request.
    let lowered = granted(&mux, &app, "hk-revoke", "see");
    let change = send(&mux, &helper, &create("revoke-2", Some(&credential)));
    assert_eq!(refusal(&change), Some(HELPER_ACCESS), "{change}");
    assert_eq!(send(&mux, &helper, &list(&credential))["ok"], true);
    assert_eq!(send(&mux, &helper, &list(&lowered))["ok"], true);

    // Removed: nothing, also not a read, on v2 and on a legacy line.
    assert_eq!(grant(&mux, &app, "hk-revoke", "none")["ok"], true);
    for credential in [&credential, &lowered] {
        assert_eq!(refusal(&send(&mux, &helper, &list(credential))), Some(HELPER_ACCESS));
        let reply = gate(&mux, &helper, &legacy("list-workspaces", credential)).expect("refused");
        assert_eq!(refusal(&reply), Some(HELPER_ACCESS), "{reply}");
    }

    // Granted again: the old credential names the same helper.
    granted(&mux, &app, "hk-revoke", "control");
    assert_eq!(send(&mux, &helper, &create("revoke-3", Some(&credential)))["ok"], true);
    mux.shutdown();
}

#[test]
fn a_line_with_no_class_is_refused_and_one_with_no_credential_is_unchanged() {
    let mux = mux("no-class");
    let app = app(&mux);
    let credential = granted(&mux, &app, "hk-class", "control");
    let helper = connect(&mux);
    // A routed namespace, a command that is no `Command`, another wire.
    let routed = v2("no.such.operation", json!({}), Some(&credential));
    assert_eq!(refusal(&send(&mux, &helper, &routed)), Some(HELPER_ACCESS));
    let door = gate(&mux, &helper, &legacy("apps-install", &credential)).expect("refused");
    assert_eq!(refusal(&door), Some(HELPER_ACCESS), "{door}");
    let other = json!({"id": 7, "kind": "another wire", "credential": credential});
    let other = gate(&mux, &helper, &other).expect("refused");
    assert_eq!(refusal(&other), Some(HELPER_ACCESS), "{other}");

    // No credential: the connection's own actor, as before helpers existed.
    assert_eq!(send(&mux, &helper, &create("no-credential", None))["ok"], true);
    let stored = mux.workspace_registry.lock().unwrap();
    assert_eq!(
        stored.resource_mutation_actor_for_test("no-credential").unwrap().as_deref(),
        Some("user:user_local")
    );
    drop(stored);
    // A terminal's credential is not a helper's: this check lets it through.
    let line = json!({"id": 7, "cmd": "new-workspace", "credential": "cmuxlc1.k.e30.x"});
    assert_eq!(gate(&mux, &helper, &line), None);
    assert_eq!(gate(&mux, &helper, &bare("new-workspace")), None);
    mux.shutdown();
}

#[test]
fn the_grant_request_names_exactly_one_subject() {
    let mux = mux("mint-shape");
    let app = app(&mux);
    let mint = |params: Value| send(&mux, &app, &v2("credential.mint", params, None));
    for params in [
        json!({}),
        json!({"helper": "hk", "acp_session": "acp-1", "access": "see"}),
        json!({"helper": "hk"}),
        json!({"helper": "hk", "access": "everything"}),
        json!({"helper": "bad key", "access": "see"}),
        json!({"helper": "hk", "access": "see", "agent": "agent_x"}),
        json!({"acp_session": "acp-1", "access": "see"}),
    ] {
        let reply = mint(params.clone());
        assert_eq!(reply["error"]["code"], "validation.invalid", "{params}: {reply}");
    }
    assert_eq!(mux.helper_grant("hk"), None);
    let named = mint(json!({"helper": "hk", "access": "see", "name": " My\u{7} helper\n "}));
    assert_eq!(named["ok"], true, "{named}");
    assert_eq!(named["result"]["actor"], "helper:hk", "{named}");
    assert_eq!(mux.helper_grant("hk").and_then(|grant| grant.name).as_deref(), Some("My helper"));
    let acp = mint(json!({"acp_session": "acp-1"}));
    assert_eq!(acp["result"]["actor"], "acp_session:acp-1", "{acp}");
    // `credential.verify` names the helper (the app may check what it holds).
    let credential = named["result"]["credential"].as_str().unwrap();
    let verified =
        send(&mux, &app, &v2("credential.verify", json!({"credential": credential}), None));
    assert_eq!(verified["result"]["actor"], "helper:hk", "{verified}");
    mux.shutdown();
}

/// The line a helper app's `cmux` sends first on a connection.
fn bind_line(credential: &str) -> Value {
    json!({"id": HELPER_BIND_COMMAND, "cmd": HELPER_BIND_COMMAND, "credential": credential})
}

/// A legacy command with no credential of its own.
fn bare(cmd: &str) -> Value {
    json!({"id": 7, "cmd": cmd})
}

#[test]
fn a_bound_connection_is_the_helpers_for_every_line() {
    let mux = mux("bound");
    let app = app(&mux);
    let credential = granted(&mux, &app, "hk-bound", "see");
    let helper = connect(&mux);
    let bound = send(&mux, &helper, &bind_line(&credential));
    assert_eq!(bound["ok"], true, "{bound}");
    assert_eq!(bound["data"]["helper"], "hk-bound", "{bound}");
    assert_eq!(connection_actor(&mux, helper.client).wire(), "helper:hk-bound");

    // Lines with no credential of their own: the honest path of a legacy
    // command. A see helper cannot write to a terminal through the daemon.
    for cmd in ["identify", "list-workspaces"] {
        assert_eq!(gate(&mux, &helper, &bare(cmd)), None, "{cmd}");
    }
    for cmd in ["send", "read-screen", "new-workspace", "subscribe", "apps-install"] {
        let reply = send(&mux, &helper, &bare(cmd));
        assert_eq!(refusal(&reply), Some(HELPER_ACCESS), "{cmd}: {reply}");
    }
    assert_eq!(refusal(&send(&mux, &helper, &bare("shutdown-daemon"))), Some(PERSON_ONLY));
    let junk = gate(&mux, &helper, &json!("not a request")).expect("refused");
    assert_eq!(refusal(&junk), Some(HELPER_ACCESS), "{junk}");
    let change = send(&mux, &helper, &create("bound-see", None));
    assert_eq!(refusal(&change), Some(HELPER_ACCESS), "{change}");
    let other = send(&mux, &helper, &json!({"id": 7, "kind": "another wire"}));
    assert_eq!(refusal(&other), Some(HELPER_ACCESS), "{other}");
    assert_eq!(send(&mux, &helper, &v2("workspace.list", json!({}), None))["ok"], true);

    // Raised to control: the next line, on the same connection, with or
    // without the credential in the envelope.
    granted(&mux, &app, "hk-bound", "control");
    for (key, credential) in [("bound-1", None), ("bound-2", Some(credential.as_str()))] {
        let created = send(&mux, &helper, &create(key, credential));
        assert_eq!(created["ok"], true, "{created}");
        let stored = mux.workspace_registry.lock().unwrap();
        assert_eq!(
            stored.resource_mutation_actor_for_test(key).unwrap().as_deref(),
            Some("helper:hk-bound")
        );
    }
    for request in [
        v2("credential.mint", json!({"helper": "hk-bound", "access": "control"}), None),
        v2("settings.set", json!({"key": "agents.appControl", "value": "change"}), None),
    ] {
        let reply = send(&mux, &helper, &request);
        assert_eq!(reply["error"]["code"], "origin.forbidden", "{reply}");
    }
    // Removed: nothing on the bound connection.
    assert_eq!(grant(&mux, &app, "hk-bound", "none")["ok"], true);
    let reply = gate(&mux, &helper, &bare("list-workspaces")).expect("refused");
    assert_eq!(refusal(&reply), Some(HELPER_ACCESS), "{reply}");
    mux.shutdown();
}

#[test]
fn a_bound_connection_stays_its_helpers() {
    let mux = mux("bound-stays");
    let app = app(&mux);
    let credential = granted(&mux, &app, "hk-one", "control");
    let other = granted(&mux, &app, "hk-two", "control");
    let helper = connect(&mux);
    assert_eq!(send(&mux, &helper, &bind_line(&credential))["ok"], true);
    // Bound again to itself: fine. To another helper: refused.
    assert_eq!(send(&mux, &helper, &bind_line(&credential))["ok"], true);
    assert!(!handle_connection_message(
        &mux,
        helper.client,
        &bind_line(&other).to_string(),
        &helper.writer,
        &helper.scheduler
    ));
    let reply: Value = serde_json::from_str(&helper.outbound.try_pop().unwrap()).unwrap();
    assert_eq!(refusal(&reply), Some(HELPER_ACCESS), "{reply}");
    assert_eq!(connection_actor(&mux, helper.client).wire(), "helper:hk-one");

    // No other credential makes its request anyone else's.
    let surface = mux
        .new_workspace_as(&crate::Actor::Daemon, None, Some((80, 24)))
        .expect("a terminal workspace");
    let terminal = surface.terminal_public_id().expect("the terminal id");
    let terminal_credential = mux.mint_terminal_credential(&terminal).expect("a credential");
    for foreign in [other.as_str(), terminal_credential.as_str()] {
        let reply = send(&mux, &helper, &create("bound-foreign", Some(foreign)));
        assert_eq!(reply["error"]["code"], "validation.invalid", "{reply}");
        assert_eq!(reply["error"]["details"]["reason"], "credential_not_this_helper", "{reply}");
    }

    // The connection ends: its id is nobody's.
    #[cfg(unix)]
    crate::server::takeover::forget(&mux, helper.client);
    #[cfg(not(unix))]
    mux.forget_helper_connection(helper.client);
    assert_eq!(mux.helper_connection(helper.client), None);
    mux.shutdown();
}

#[test]
fn only_a_helpers_credential_binds_a_connection() {
    let mux = mux("bind-refused");
    let surface = mux
        .new_workspace_as(&crate::Actor::Daemon, None, Some((80, 24)))
        .expect("a terminal workspace");
    let terminal = surface.terminal_public_id().expect("the terminal id");
    let terminal_credential = mux.mint_terminal_credential(&terminal).expect("a credential");
    for line in [
        bind_line(&terminal_credential),
        bind_line("cmuxlc1.k.e30.x"),
        json!({"id": 1, "cmd": HELPER_BIND_COMMAND, "credential": 7}),
    ] {
        let conn = connect(&mux);
        let keep_open = handle_connection_message(
            &mux,
            conn.client,
            &line.to_string(),
            &conn.writer,
            &conn.scheduler,
        );
        assert!(!keep_open, "a refused bind keeps its connection: {line}");
        let reply: Value = serde_json::from_str(&conn.outbound.try_pop().unwrap()).unwrap();
        assert_eq!(reply["ok"], false, "{reply}");
        assert_eq!(mux.helper_connection(conn.client), None);
        assert_eq!(connection_actor(&mux, conn.client).wire(), "user:user_local");
    }
    mux.shutdown();
}

/// The client side over a real socket: the bind a helper app's `cmux` sends
/// when it connects, then a legacy command with no credential of its own.
#[cfg(unix)]
#[test]
fn a_helper_process_binds_its_connection_over_the_socket() {
    use std::io::{BufRead, BufReader, Write};
    let dir = cmux_unix_socket::short_test_dir("helper-bind");
    let mux = mux("socket");
    let socket = dir.path().join("s.sock");
    serve(mux.clone(), Some(socket.clone())).unwrap();
    let credential = mux
        .grant_helper("hk-socket", Some(HelperAccess::See), Some("Socket"), None)
        .expect("a grant")["credential"]
        .as_str()
        .expect("a credential")
        .to_string();

    let connect = || {
        let stream = std::os::unix::net::UnixStream::connect(&socket).unwrap();
        stream.set_read_timeout(Some(std::time::Duration::from_secs(20))).unwrap();
        stream
    };
    let mut stream = connect();
    crate::launch_credential::bind_connection(&mut stream, &credential).expect("bound");
    let mut reader = BufReader::new(stream);
    let mut ask = |cmd: &str| {
        let line = format!("{}\n", bare(cmd));
        reader.get_mut().write_all(line.as_bytes()).unwrap();
        let mut reply = String::new();
        reader.read_line(&mut reply).unwrap();
        serde_json::from_str::<Value>(&reply).unwrap()
    };
    let listed = ask("list-workspaces");
    assert_eq!(listed["ok"], true, "{listed}");
    let typed = ask("send");
    assert_eq!(refusal(&typed), Some(HELPER_ACCESS), "{typed}");
    assert!(typed["error"].as_str().unwrap().contains("needs control; this helper has see"));

    // A credential the session does not accept: the connection is not used.
    let mut stream = connect();
    let refused = crate::launch_credential::bind_connection(&mut stream, "cmuxlc1.k.e30.x");
    assert_eq!(refused.unwrap_err().kind(), std::io::ErrorKind::PermissionDenied);
    mux.shutdown();
}

/// The cmux app names the helper's process with the grant: a connection of
/// that process, or of one it started, is the helper's with no credential
/// and no bind, the way a process in a cmux terminal is that terminal's.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn a_connection_of_the_helpers_process_is_the_helpers() {
    let mux = mux("process");
    let app = app(&mux);
    let me = std::process::id();
    let mint = |params: Value| send(&mux, &app, &v2("credential.mint", params, None));
    let dead = mint(json!({"helper": "hk-proc", "access": "see", "pid": 0}));
    assert_eq!(dead["error"]["details"]["reason"], "no_such_process", "{dead}");
    let bad = mint(json!({"helper": "hk-proc", "access": "see", "pid": "seven"}));
    assert_eq!(bad["error"]["code"], "validation.invalid", "{bad}");
    assert_eq!(mux.helper_grant("hk-proc"), None);
    let granted = mint(json!({"helper": "hk-proc", "access": "see", "pid": me}));
    assert_eq!(granted["ok"], true, "{granted}");

    // This process stands for the helper: its connection, at accept.
    let helper = connect(&mux);
    mux.bind_helper_process_connection(helper.client, me);
    assert_eq!(connection_actor(&mux, helper.client).wire(), "helper:hk-proc");
    assert_eq!(gate(&mux, &helper, &bare("list-workspaces")), None);
    let typed = gate(&mux, &helper, &bare("send")).expect("refused");
    assert_eq!(refusal(&typed), Some(HELPER_ACCESS), "{typed}");
    let change = send(&mux, &helper, &create("process-see", None));
    assert_eq!(refusal(&change), Some(HELPER_ACCESS), "{change}");

    // Access removed: the process is still the helper's, with no access. It
    // never falls back to the local user.
    assert_eq!(mint(json!({"helper": "hk-proc", "access": "none"}))["ok"], true);
    let later = connect(&mux);
    mux.bind_helper_process_connection(later.client, me);
    assert_eq!(connection_actor(&mux, later.client).wire(), "helper:hk-proc");
    let read = gate(&mux, &later, &bare("list-workspaces")).expect("refused");
    assert_eq!(refusal(&read), Some(HELPER_ACCESS), "{read}");
    mux.shutdown();
}

#[test]
fn a_helpers_process_is_found_among_a_connections_ancestors() {
    use crate::launch_credential::HelperConnections;
    use crate::process_resources::ProcessStart;
    let connections = HelperConnections::default();
    // 500 started 400, which started 300 (the helper), which launchd (1) started.
    let parent_of = |pid: u32| match pid {
        500 => Some(400),
        400 => Some(300),
        300 | 700 => Some(1),
        _ => None,
    };
    let start_of = |pid: u32| (pid >= 300).then_some(ProcessStart(u64::from(pid) * 10));
    assert_eq!(connections.helper_of_process(500, parent_of, start_of), None, "no process named");
    assert!(!connections.set_process("hk-a", 299, start_of, true), "no such process");
    assert!(!connections.set_process("hk-a", 1, start_of, true));
    assert!(connections.set_process("hk-a", 300, start_of, true));
    for pid in [300, 400, 500] {
        let found = connections.helper_of_process(pid, parent_of, start_of);
        assert_eq!(found.as_deref(), Some("hk-a"), "{pid}");
    }
    assert_eq!(connections.helper_of_process(700, parent_of, start_of), None, "another process");
    // A later process with the helper's id is not the helper.
    let restarted = |pid: u32| (pid >= 300).then_some(ProcessStart(u64::from(pid) * 10 + 1));
    assert_eq!(connections.helper_of_process(500, parent_of, restarted), None);
    // A chain with no end is read a bounded number of times.
    let looped = |pid: u32| Some(if pid == 900 { 901 } else { 900 });
    assert_eq!(connections.helper_of_process(900, looped, start_of), None);
}
