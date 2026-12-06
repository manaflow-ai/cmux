//! An incognito (ephemeral) workspace is never shown to, or acted on by, a
//! remote device's connection (#31210; design/spaces.md "Incognito": nothing
//! of the window shows outside it). A phone spliced onto this socket (the
//! Mac app's daemon lane, cmux-mobile-host) says `set-client-info
//! {remote: true}`; the Mac app's own connection does not.

use super::*;

type Conn = (u64, MessageWriter, Arc<BoundedOutbound>, Arc<ConnectionSurfaceScheduler>);

fn connect(mux: &Arc<Mux>) -> Conn {
    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    (client, writer, outbound, scheduler)
}

/// The Mac app's connection: role main.
fn app(mux: &Arc<Mux>) -> Conn {
    let conn = connect(mux);
    let peer_key = "token:999999301.1".to_string();
    origin_gate::set_peer_identity_at_accept(mux, conn.0, Some(peer_key.clone()), None);
    assert!(origin_gate::set_hello(
        mux,
        conn.0,
        crate::request_origin::HelloRole::Main,
        Some(peer_key),
        false,
        None
    ));
    conn
}

/// A phone on the daemon lane: the splice marks its `set-client-info`
/// `remote: true` with its device id.
fn phone(mux: &Arc<Mux>) -> Conn {
    let conn = connect(mux);
    let reply = line(
        mux,
        &conn,
        json!({"id": "info", "cmd": "set-client-info", "name": "iPhone", "kind": "ios",
               "device_id": "phone-1", "remote": true}),
    );
    assert_eq!(reply["ok"], true, "{reply}");
    conn
}

/// One request line through the connection path; its reply.
fn line(mux: &Arc<Mux>, (client, writer, outbound, scheduler): &Conn, request: Value) -> Value {
    assert!(handle_connection_message(mux, *client, &request.to_string(), writer, scheduler));
    pop_json(outbound)
}

fn create(mux: &Arc<Mux>, conn: &Conn, name: &str, ephemeral: bool) -> String {
    let mut params = json!({"machine": "current", "session": "current", "name": name,
                            "initial_content": "empty"});
    if ephemeral {
        params["ephemeral"] = json!(true);
    }
    let key = format!("create-{name}");
    let request = resource_request(&key, "workspace.create", params, Some(key.as_str()));
    assert!(handle_connection_message(mux, conn.0, &request, &conn.1, &conn.3));
    let response = pop_json(&conn.2);
    assert_eq!(response["ok"], true, "{response}");
    response["result"]["value"]["workspace_id"]
        .as_str()
        .or_else(|| response["result"]["workspace_id"].as_str())
        .unwrap_or_else(|| panic!("no workspace id: {response}"))
        .to_string()
}

/// The `list-workspaces` rows `conn` is answered, by resource id.
fn listed(mux: &Arc<Mux>, conn: &Conn) -> Vec<Value> {
    let reply = line(mux, conn, json!({"id": "list", "cmd": "list-workspaces"}));
    assert_eq!(reply["ok"], true, "{reply}");
    reply["data"]["workspaces"].as_array().unwrap().clone()
}

fn row<'a>(rows: &'a [Value], resource_id: &str) -> Option<&'a Value> {
    rows.iter().find(|row| row["resource_id"] == resource_id)
}

#[test]
fn a_remote_device_never_sees_an_incognito_workspace_and_cannot_act_on_it() {
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);

    // The Mac app itself still lists both.
    let local = listed(&mux, &app);
    let private_row = row(&local, &private).expect("the app lists its incognito workspace").clone();
    assert!(row(&local, &normal).is_some());
    let private_id = private_row["id"].as_u64().unwrap();
    let private_key = private_row["key"].as_str().unwrap().to_string();

    let phone = phone(&mux);
    let remote = listed(&mux, &phone);
    assert!(row(&remote, &normal).is_some(), "a normal workspace reaches the phone: {remote:?}");
    assert!(
        row(&remote, &private).is_none(),
        "an incognito workspace must not reach the phone: {remote:?}"
    );
    let text = serde_json::to_string(&remote).unwrap();
    assert!(!text.contains("private-space"), "{text}");

    // `ids` leaves its objects out too.
    let ids = line(&mux, &phone, json!({"id": "ids", "cmd": "ids"}));
    assert!(
        !ids["data"]["ids"].as_array().unwrap().iter().any(|row| row["id"] == private_id),
        "{ids}"
    );
    // A resource read the Mac app sends is answered for the phone too (T45),
    // without the incognito workspace.
    let request = resource_request(
        "wl",
        "workspace.list",
        json!({"machine": "current", "session": "current"}),
        None,
    );
    assert!(handle_connection_message(&mux, phone.0, &request, &phone.1, &phone.3));
    let answered = pop_json(&phone.2);
    assert_eq!(answered["ok"], true, "{answered}");
    let text = answered.to_string();
    assert!(text.contains(&normal), "the phone's workspace.list lists the normal one: {text}");
    assert!(!text.contains(&private), "an incognito workspace reached the phone: {text}");
    assert!(!text.contains("private-space"), "{text}");

    // Acting on it by id or key is refused as if it did not exist.
    for request in [
        json!({"id": "r1", "cmd": "rename-workspace", "workspace": private_id, "name": "seen"}),
        json!({"id": "r2", "cmd": "rename-workspace", "key": private_key, "name": "seen"}),
        json!({"id": "c1", "cmd": "close-workspace", "workspace": private_id}),
        json!({"id": "s1", "cmd": "new-screen", "workspace": private_id}),
        json!({"id": "n1", "cmd": "rename-workspace", "workspace": "private-space", "name": "x"}),
    ] {
        let reply = line(&mux, &phone, request.clone());
        assert_eq!(reply["ok"], false, "{request} must be refused: {reply}");
        // The refusal tells the phone nothing it did not send.
        let error = reply["error"].as_str().unwrap_or_default();
        assert!(!error.contains(&private), "{error}");
        if request["workspace"] != "private-space" {
            assert!(!error.contains("private-space"), "{error}");
        }
    }
    let local = listed(&mux, &app);
    let still = row(&local, &private).expect("the phone did not close the incognito workspace");
    assert_eq!(still["name"], "private-space");

    // The phone still acts on a normal workspace.
    let normal_id = row(&local, &normal).unwrap()["id"].as_u64().unwrap();
    let reply = line(
        &mux,
        &phone,
        json!({"id": "r3", "cmd": "rename-workspace", "workspace": normal_id, "name": "renamed"}),
    );
    assert_eq!(reply["ok"], true, "{reply}");
}

#[test]
fn a_remote_devices_tree_events_leave_out_incognito_workspaces() {
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);
    let local = listed(&mux, &app);
    let private_id = row(&local, &private).unwrap()["id"].as_u64().unwrap();
    let normal_id = row(&local, &normal).unwrap()["id"].as_u64().unwrap();

    let phone = phone(&mux);
    let reply =
        line(&mux, &phone, json!({"id": "sub", "cmd": "subscribe", "tree_events": "deltas"}));
    assert_eq!(reply["ok"], true, "{reply}");
    let _ = drain_json(&phone.2);

    // The app renames its incognito workspace, then a normal one.
    for (workspace, name) in [(private_id, "secret-plans"), (normal_id, "visible-name")] {
        let reply = line(
            &mux,
            &app,
            json!({"id": "rename", "cmd": "rename-workspace", "workspace": workspace, "name": name}),
        );
        assert_eq!(reply["ok"], true, "{reply}");
    }
    // Events arrive in order: once the normal rename is in, the incognito
    // one would have been too.
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut seen = Vec::new();
    while !seen.iter().any(|message: &String| message.contains("visible-name")) {
        assert!(Instant::now() < deadline, "the normal rename never reached the phone: {seen:?}");
        match phone.2.try_pop() {
            Some(message) => seen.push(message),
            None => std::thread::sleep(Duration::from_millis(2)),
        }
    }
    for message in &seen {
        assert!(
            !message.contains("secret-plans"),
            "an incognito rename reached the phone: {message}"
        );
        assert!(!message.contains(&private), "an incognito workspace reached the phone: {message}");
    }
}

#[test]
fn an_incognito_workspace_closed_before_the_phone_hears_of_it_never_reaches_it() {
    let mux = test_mux();
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    let phone = phone(&mux);
    let reply =
        line(&mux, &phone, json!({"id": "sub", "cmd": "subscribe", "tree_events": "deltas"}));
    assert_eq!(reply["ok"], true, "{reply}");

    // The app opens an incognito workspace, renames it and closes it while
    // the phone's events may still be queued.
    let private = create(&mux, &app, "secret-plans", true);
    let local = listed(&mux, &app);
    let private_id = row(&local, &private).unwrap()["id"].as_u64().unwrap();
    for request in [
        json!({"id": "rn", "cmd": "rename-workspace", "workspace": private_id, "name": "secret-two"}),
        json!({"id": "cl", "cmd": "close-workspace", "workspace": private_id}),
    ] {
        let reply = line(&mux, &app, request);
        assert_eq!(reply["ok"], true, "{reply}");
    }
    let normal_id = row(&listed(&mux, &app), &normal).unwrap()["id"].as_u64().unwrap();
    let reply = line(
        &mux,
        &app,
        json!({"id": "rename", "cmd": "rename-workspace", "workspace": normal_id, "name": "visible-name"}),
    );
    assert_eq!(reply["ok"], true, "{reply}");

    let deadline = Instant::now() + Duration::from_secs(5);
    let mut seen = Vec::new();
    while !seen.iter().any(|message: &String| message.contains("visible-name")) {
        assert!(Instant::now() < deadline, "the normal rename never reached the phone: {seen:?}");
        match phone.2.try_pop() {
            Some(message) => seen.push(message),
            None => std::thread::sleep(Duration::from_millis(2)),
        }
    }
    for message in &seen {
        assert!(
            !message.contains("secret-"),
            "an incognito workspace reached the phone: {message}"
        );
        assert!(!message.contains(&private), "an incognito workspace reached the phone: {message}");
    }
}

#[test]
fn a_remote_device_never_sees_or_reopens_an_incognito_workspaces_saved_group() {
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);
    let private_id = mux.with_state(|state| {
        state.workspaces.iter().find(|w| w.public_id.as_str() == private).unwrap().id
    });
    let opened = line(
        &mux,
        &app,
        json!({"id": "ns", "cmd": "new-screen", "workspace": private_id, "cols": 60, "rows": 8,
               "shell_args": ["-c", "sleep 30"], "env": {"SHELL": "/bin/sh"}}),
    );
    assert_eq!(opened["ok"], true, "{opened}");
    let screen = mux.with_state(|state| {
        state.workspaces.iter().find(|w| w.id == private_id).unwrap().screens[0].id
    });
    let created = line(
        &mux,
        &app,
        json!({"id": "g", "cmd": "create-screen-group", "screens": [screen],
               "name": "secret-group"}),
    );
    assert_eq!(created["ok"], true, "{created}");
    let group = created["data"]["group"]["id"].as_str().unwrap().to_string();
    let saved = line(&mux, &app, json!({"id": "s", "cmd": "save-screen-group", "group": group}));
    assert_eq!(saved["ok"], true, "{saved}");
    let saved = saved["data"]["saved"].as_str().unwrap().to_string();
    let local = line(&mux, &app, json!({"id": "l", "cmd": "list-saved-screen-groups"}));
    assert!(local.to_string().contains(&saved), "the app lists its saved group: {local}");

    let phone = phone(&mux);
    let normal_id = row(&listed(&mux, &app), &normal).unwrap()["id"].as_u64().unwrap();
    let check = |when: &str| {
        let remote = line(&mux, &phone, json!({"id": "l", "cmd": "list-saved-screen-groups"}));
        assert_eq!(remote["ok"], true, "{remote}");
        let text = remote.to_string();
        assert!(!text.contains(&saved) && !text.contains("secret-group"), "{when}: {text}");
        for request in [
            json!({"id": "r", "cmd": "reopen-saved-screen-group", "saved": saved,
                   "workspace": normal_id}),
            json!({"id": "d", "cmd": "delete-saved-screen-group", "saved": saved}),
        ] {
            let reply = line(&mux, &phone, request.clone());
            assert_eq!(reply["ok"], false, "{when}: {request} must be refused: {reply}");
        }
    };
    check("while the workspace is open");
    let closed =
        line(&mux, &app, json!({"id": "c", "cmd": "close-workspace", "workspace": private_id}));
    assert_eq!(closed["ok"], true, "{closed}");
    check("after the workspace closed");
    let local = line(&mux, &app, json!({"id": "l", "cmd": "list-saved-screen-groups"}));
    assert!(local.to_string().contains(&saved), "the phone did not delete it: {local}");
    mux.shutdown();
}

/// One `cmux.protocol/2` line from `conn`; its response.
fn v2(mux: &Arc<Mux>, conn: &Conn, operation: &str, mut params: Value, key: &str) -> Value {
    params["machine"] = json!("current");
    params["session"] = json!("current");
    let request = resource_request(key, operation, params, Some(key));
    assert!(handle_connection_message(mux, conn.0, &request, &conn.1, &conn.3));
    pop_json(&conn.2)
}

#[test]
fn a_remote_devices_resource_replies_leave_out_incognito_workspaces() {
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);
    let made = v2(&mux, &app, "workspace_group.create", json!({"name": "Work"}), "work");
    assert_eq!(made["ok"], true, "{made}");
    let group = made["result"]["value"]["id"].as_str().unwrap().to_string();
    for (workspace, key) in [(&private, "place-private"), (&normal, "place-normal")] {
        let placed =
            v2(&mux, &app, "workspace.place", json!({"workspace": workspace, "group": group}), key);
        assert_eq!(placed["ok"], true, "{placed}");
    }

    // The phone deletes the group: both workspaces are ungrouped, and the
    // answer names only the normal one.
    let phone = phone(&mux);
    let deleted =
        v2(&mux, &phone, "workspace_group.delete", json!({"workspace_group": group}), "delete");
    assert_eq!(deleted["ok"], true, "{deleted}");
    let text = deleted.to_string();
    assert!(!text.contains(&private), "an incognito workspace reached the phone: {text}");
    assert!(!text.contains("private-space"), "{text}");
    mux.shutdown();
}

/// The `sidebar.get` document `conn` is answered.
fn sidebar_doc(mux: &Arc<Mux>, conn: &Conn, key: &str) -> Value {
    // A read carries no idempotency key.
    let params = json!({"machine": "current", "session": "current"});
    let request = resource_request(key, "sidebar.get", params, None);
    assert!(handle_connection_message(mux, conn.0, &request, &conn.1, &conn.3));
    let reply = pop_json(&conn.2);
    assert_eq!(reply["ok"], true, "{reply}");
    let result = &reply["result"];
    let doc = if result["value"]["items"].is_array() { &result["value"] } else { result };
    assert!(doc["items"].is_array(), "no sidebar items: {reply}");
    doc.clone()
}

/// The sidebar item of `workspace` in `doc`.
fn sidebar_item(doc: &Value, workspace: &str) -> Option<Value> {
    doc["items"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|item| {
            item["body"]["type"] == "workspace" && item["body"].to_string().contains(workspace)
        })
        .cloned()
}

#[test]
fn a_remote_device_sends_any_operation_but_never_reaches_an_incognito_sidebar_item() {
    // T45: the phone sends every `cmux.protocol/2` operation the Mac app does
    // (no phone-only allowlist); an incognito workspace's sidebar item stays
    // out of what it reads and out of reach of what it moves.
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);
    let (registry_id, _) = mux.registry_identity();
    let doc = sidebar_doc(&mux, &app, "get-app");
    let missing: Vec<Value> = [&private, &normal]
        .into_iter()
        .filter(|workspace| sidebar_item(&doc, workspace).is_none())
        .map(|workspace| json!({"session_id": registry_id, "workspace_id": workspace}))
        .collect();
    if !missing.is_empty() {
        let adopted = v2(&mux, &app, "sidebar.adopt", json!({"refs": missing}), "adopt");
        assert_eq!(adopted["ok"], true, "{adopted}");
    }
    let doc = sidebar_doc(&mux, &app, "get-app-2");
    let private_item = sidebar_item(&doc, &private).expect("the app's sidebar has its item");
    let normal_item = sidebar_item(&doc, &normal).expect("the app's sidebar has the normal item");
    let private_id = private_item["id"].as_str().unwrap().to_string();
    assert!(private_id.starts_with("itm_w_"), "a workspace item id: {private_item}");

    let phone = phone(&mux);
    // A read the phone's splices used to drop: answered, the incognito item left out.
    let seen = sidebar_doc(&mux, &phone, "get-phone");
    let text = seen.to_string();
    assert!(sidebar_item(&seen, &normal).is_some(), "the phone sees the normal item: {text}");
    assert!(!text.contains(&private), "an incognito workspace reached the phone: {text}");
    assert!(!text.contains(&private_id), "an incognito sidebar item reached the phone: {text}");

    // Moving the incognito item by its id is refused as an unknown object.
    let to = json!({"section": private_item["section"], "index": 0});
    let moved =
        v2(&mux, &phone, "sidebar.move", json!({"items": [private_id], "to": to}), "move-private");
    assert_eq!(moved["ok"], false, "the phone moved an incognito item: {moved}");
    assert!(!moved.to_string().contains("private-space"), "{moved}");
    let at = |doc: &Value| {
        let items = doc["items"].as_array().cloned().unwrap_or_default();
        items.iter().position(|item| item["id"] == json!(private_id))
    };
    let after = sidebar_doc(&mux, &app, "get-app-3");
    assert_eq!(at(&after), at(&doc), "the incognito item moved: {after}");
    let still = sidebar_item(&after, &private).unwrap_or_default();
    assert_eq!(still["section"], private_item["section"], "{after}");

    // A normal item moves, as it would from the Mac app.
    let to = json!({"section": normal_item["section"], "index": 0});
    let moved = v2(
        &mux,
        &phone,
        "sidebar.move",
        json!({"items": [normal_item["id"]], "to": to}),
        "move-normal",
    );
    assert_eq!(moved["ok"], true, "{moved}");
    mux.shutdown();
}

/// A read with no idempotency key; its reply.
fn read(mux: &Arc<Mux>, conn: &Conn, operation: &str, key: &str) -> Value {
    let params = json!({"machine": "current", "session": "current"});
    let request = resource_request(key, operation, params, None);
    assert!(handle_connection_message(mux, conn.0, &request, &conn.1, &conn.3));
    pop_json(&conn.2)
}

#[test]
fn a_remote_device_reads_an_unpruned_operation_only_while_no_workspace_is_incognito() {
    // T45: no phone-only allowlist; a read whose answer this module does not
    // prune (`held_while_incognito`) is answered to the phone as to the Mac
    // app, but held while a workspace is incognito, so none reaches it.
    let mux = test_mux();
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    let phone = phone(&mux);
    let open = read(&mux, &phone, "session.snapshot", "snapshot-open");
    assert_eq!(open["ok"], true, "no workspace is incognito: {open}");
    assert!(open.to_string().contains(&normal), "{open}");
    let private = create(&mux, &app, "private-space", true);
    for operation in [
        "session.snapshot",
        "client.list",
        "conversation.list",
        "session.journal.restore.preview",
        "session.journal.checkpoint.list",
        "session.journal.segment.list",
        "participant.avatar.get",
        "chief.profile.list",
    ] {
        let held = read(&mux, &phone, operation, &format!("{operation}-held"));
        assert_eq!(held["ok"], false, "{operation}: {held}");
        assert_eq!(held["error"]["details"]["reason"], "incognito_unpruned", "{operation}: {held}");
        assert!(!held.to_string().contains(&private), "{operation}: {held}");
        assert!(!held.to_string().contains("private-space"), "{operation}: {held}");
    }
    let mac = read(&mux, &app, "session.snapshot", "snapshot-app");
    assert_eq!(mac["ok"], true, "the Mac app's read: {mac}");
    mux.shutdown();
}

/// T45 (review of #75512): every operation of the catalog, from a phone,
/// while a workspace is incognito. Each one the connection's own handler
/// answers without pruning is refused `incognito_unpruned`
/// (`held_while_incognito`); the rest are answered as to the Mac app, and no
/// answer names the incognito workspace.
#[test]
fn a_remote_device_walks_every_catalog_operation_and_never_reaches_an_incognito_workspace() {
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);
    let catalog: Value =
        serde_json::from_str(crate::packed_catalogs::RESOURCE_OPERATIONS_V2).unwrap();
    let operations = catalog["operations"].as_object().expect("the catalog's operations");
    let mut held = Vec::new();
    let mut replies = HashMap::new();
    for (name, spec) in operations {
        let parsed = serde_json::from_value::<ResourceOperation>(json!(name));
        let operation = parsed.unwrap_or_else(|e| panic!("{name} is no operation: {e}"));
        let phone = phone(&mux);
        let id = format!("walk-{name}");
        let key = (spec["idempotency"] == "required").then_some(id.as_str());
        let params = json!({"machine": "current", "session": "current"});
        let request = resource_request(&id, name, params, key);
        handle_connection_message(&mux, phone.0, &request, &phone.1, &phone.3);
        let reply = pop_json(&phone.2);
        let text = reply.to_string();
        assert!(!text.contains(&private), "{name} named the incognito workspace: {text}");
        assert!(!text.contains("private-space"), "{name} named the incognito workspace: {text}");
        let refused = reply["error"]["details"]["reason"] == "incognito_unpruned";
        if crate::server::incognito_remote::held_while_incognito(operation) {
            assert!(refused && reply["ok"] == false, "{name} was answered: {text}");
            held.push(name.as_str());
        } else {
            assert!(!refused, "{name} was held: {text}");
        }
        replies.insert(name.as_str(), reply);
    }
    for operation in [
        "session.events",
        "session.journal.restore.preview",
        "session.journal.checkpoint.list",
        "session.journal.segment.list",
        "sidebar_view.attach",
        "client.list",
        "conversation.history",
        "participant.avatar.get",
        "chief.profile.list",
    ] {
        assert!(held.contains(&operation), "{operation} is not held: {held:?}");
    }
    for operation in ["terminal.attach", "client.sizing.set", "conversation.send"] {
        assert!(!held.contains(&operation), "{operation} is held");
    }
    // An operation that names no target acts on the current workspace, the incognito one: it is
    // refused as an unknown workspace, and named, the normal one is the phone's to act on.
    let refused = &replies["pane.create"];
    assert_eq!(refused["error"]["code"], "selector.not_found", "{refused}");
    let phone = phone(&mux);
    let made = v2(&mux, &phone, "pane.create", json!({"workspace": normal}), "walk-pane-normal");
    assert_eq!(made["ok"], true, "{made}");
    // The walk reached the router: a pruned read is answered, the normal workspace in it.
    let listed = read(&mux, &phone, "workspace.list", "walk-list");
    assert_eq!(listed["ok"], true, "{listed}");
    assert!(listed.to_string().contains(&normal), "{listed}");
    mux.shutdown();
}

#[test]
fn a_remote_device_never_lists_an_incognito_workspaces_notification_or_pins_it() {
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);
    for (workspace, title, key) in
        [(&private, "secret-note", "n-private"), (&normal, "shown-note", "n-normal")]
    {
        let made = v2(
            &mux,
            &app,
            "notification.create",
            json!({"title": title, "body": "", "workspace_id": workspace}),
            key,
        );
        assert_eq!(made["ok"], true, "{made}");
    }
    let local = line(&mux, &app, json!({"id": "n", "cmd": "list-notifications"}));
    assert!(local.to_string().contains("secret-note"), "the app lists it: {local}");

    let phone = phone(&mux);
    let remote = line(&mux, &phone, json!({"id": "n", "cmd": "list-notifications"}));
    assert_eq!(remote["ok"], true, "{remote}");
    let text = remote.to_string();
    assert!(text.contains("shown-note"), "{text}");
    assert!(!text.contains("secret-note"), "an incognito notification reached the phone: {text}");

    // Pinning the incognito workspace through the sidebar layout is refused,
    // and the layout is unchanged.
    // A ref value is `<session>:ws_...`, opaque to the store.
    let qualified = format!("main:{private}");
    let pin = v2(
        &mux,
        &phone,
        "sidebar_layout.update",
        json!({"op": {"kind": "item.add", "section": "sec_bottom", "index": 0,
                      "item": {"id": "itm_private",
                               "ref": {"kind": "workspace", "value": qualified}}}}),
        "pin",
    );
    assert_eq!(pin["ok"], false, "{pin}");
    assert!(!pin.to_string().contains("private-space"), "{pin}");
    let layout = v2(&mux, &app, "sidebar_layout.get", json!({}), "layout");
    assert!(!layout.to_string().contains("itm_private"), "the phone pinned it: {layout}");
    mux.shutdown();
}

#[test]
fn a_queued_remote_command_is_judged_again_when_it_runs() {
    let mux = test_mux();
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    let normal_index = mux.with_state(|state| {
        state.workspaces.iter().position(|w| w.public_id.as_str() == normal).unwrap()
    });
    let selected =
        line(&mux, &app, json!({"id": "s", "cmd": "select-workspace", "index": normal_index}));
    assert_eq!(selected["ok"], true, "{selected}");
    let phone = phone(&mux);
    // A target-less command arrives while the current workspace is normal,
    // and is still queued when the Mac opens and selects an incognito one.
    let message = json!({"id": "t", "cmd": "new-tab"}).to_string();
    let mut request = serde_json::from_str::<Request>(&message).unwrap();
    request.remote_line = super::super::incognito_remote::line_to_recheck(&mux, phone.0, &message);
    let private = create(&mux, &app, "private-space", true);
    let private_index = mux.with_state(|state| {
        state.workspaces.iter().position(|w| w.public_id.as_str() == private).unwrap()
    });
    let selected =
        line(&mux, &app, json!({"id": "s", "cmd": "select-workspace", "index": private_index}));
    assert_eq!(selected["ok"], true, "{selected}");
    let tabs = |mux: &Arc<Mux>| mux.with_state(|state| state.surfaces.len());
    let before = tabs(&mux);
    assert!(handle_request(&mux, phone.0, request, &phone.1));
    let reply = pop_json(&phone.2);
    assert_eq!(
        reply["ok"], false,
        "the queued new-tab must not open in the incognito workspace: {reply}"
    );
    assert_eq!(tabs(&mux), before, "no tab opened");
    mux.shutdown();
}

#[test]
fn an_incognito_workspace_named_like_a_key_never_stops_the_phones_typing() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "enter", true);
    let normal = create(&mux, &app, "normal-space", false);
    let normal_id = mux.with_state(|state| {
        state.workspaces.iter().find(|w| w.public_id.as_str() == normal).unwrap().id
    });
    let opened = line(
        &mux,
        &app,
        json!({"id": "ns", "cmd": "new-screen", "workspace": normal_id, "cols": 60, "rows": 8,
               "shell_args": ["-c", "sleep 30"], "env": {"SHELL": "/bin/sh"}}),
    );
    assert_eq!(opened["ok"], true, "{opened}");
    let surface = mux.with_state(|state| {
        let workspace = state.workspaces.iter().find(|w| w.id == normal_id).unwrap();
        let pane = workspace.screens[0].active_pane;
        state.panes[&pane].tabs[0]
    });
    let phone = phone(&mux);
    let typed = line(
        &mux,
        &phone,
        json!({"id": "k", "cmd": "send-key", "surface": surface, "keys": ["enter"]}),
    );
    assert_eq!(typed["ok"], true, "the phone's Enter must reach a normal terminal: {typed}");
    mux.shutdown();
}

/// A chat names its workspace by `CMUX_WORKSPACE_ID`, maybe uppercase or
/// without dashes; the phone's chat relay still finds it incognito
/// (`mobile_chat::hides_workspace`).
#[cfg(unix)]
#[test]
fn the_chat_relay_hides_an_incognito_workspace_in_any_key_spelling() {
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);
    let key = |resource: &str| {
        let rows = listed(&mux, &app);
        row(&rows, resource).unwrap()["key"].as_str().unwrap().to_string()
    };
    let private_key = key(&private);
    let normal_key = key(&normal);
    for spelling in [
        private_key.clone(),
        private_key.to_uppercase(),
        private_key.replace('-', ""),
        private_key.replace('-', "").to_uppercase(),
    ] {
        assert!(mobile_chat::hides_workspace(&mux, &spelling), "{spelling}");
    }
    assert!(!mobile_chat::hides_workspace(&mux, &normal_key));
    assert!(!mobile_chat::hides_workspace(&mux, &normal_key.to_uppercase()));
}

/// A phone's Cloud carrier channel (hostd's `cloud_mobile_handshake`) declares
/// `cloud-mobile-chat-v1` without `remote: true`. It is held as a remote device all the same:
/// no incognito workspace is listed to it, and no chat of one can be attached.
#[cfg(unix)]
#[test]
fn a_cloud_phones_channel_is_a_remote_device_without_saying_so() {
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);
    let private_id = mux.with_state(|state| {
        state.workspaces.iter().find(|w| w.public_id.as_str() == private).unwrap().id
    });
    let opened = line(
        &mux,
        &app,
        json!({"id": "ns", "cmd": "new-screen", "workspace": private_id, "cols": 60, "rows": 8,
               "shell_args": ["-c", "sleep 30"], "env": {"SHELL": "/bin/sh"}}),
    );
    assert_eq!(opened["ok"], true, "{opened}");
    let surface = mux.with_state(|state| {
        let workspace = state.workspaces.iter().find(|w| w.id == private_id).unwrap();
        let pane = workspace.screens[0].active_pane;
        state.panes[&pane].tabs[0]
    });

    let cloud_phone = connect(&mux);
    let declared = line(
        &mux,
        &cloud_phone,
        json!({"id": "cloud-mobile-host", "cmd": "set-client-info", "kind": "ios",
               "device_kind": "iphone",
               "capabilities": ["cloud-mobile-chat-v1", "conversation-tabs-v1",
                                "agent-session-tabs-v1"]}),
    );
    assert_eq!(declared["ok"], true, "{declared}");
    assert!(crate::server::incognito_remote::is_remote_device(&mux, cloud_phone.0));

    let remote = listed(&mux, &cloud_phone);
    assert!(row(&remote, &normal).is_some(), "{remote:?}");
    assert!(
        row(&remote, &private).is_none(),
        "an incognito workspace reached the phone: {remote:?}"
    );
    assert!(!serde_json::to_string(&remote).unwrap().contains("private-space"));
    for request in [
        json!({"id": "a", "cmd": "agent-session-attach", "surface": surface, "limit": 10}),
        json!({"id": "o", "cmd": "agent-session-of", "surface": surface}),
    ] {
        let reply = line(&mux, &cloud_phone, request.clone());
        assert_eq!(reply["ok"], false, "{request} must be refused: {reply}");
        assert!(!reply.to_string().contains("private-space"), "{reply}");
    }
    mux.shutdown();
}

/// `list-workspaces` with `known` from `conn`: its `data`.
fn listed_since(mux: &Arc<Mux>, conn: &Conn, known: Value) -> Value {
    let reply = line(mux, conn, json!({"id": "since", "cmd": "list-workspaces", "known": known}));
    assert_eq!(reply["ok"], true, "{reply}");
    reply["data"].clone()
}

fn known_of(data: &Value) -> Value {
    json!({
        "registry_id": data["registry_id"],
        "generation": data["generation"],
        "workspace_revision": data["workspace_revision"],
        "pane_revision": data["pane_revision"],
        "terminal_revision": data["terminal_revision"],
        "tree_revision": data["tree_revision"],
    })
}

#[test]
fn screen_device_identity_changes_keep_the_workspace_tree_cached() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "visible-space", false);
    let first = listed_since(&mux, &app, json!({}));
    let known = known_of(&first);
    for device in [Some("screen-device".to_string()), None] {
        mux.emit(MuxEvent::ScreenDeviceChanged(device));
        let after = listed_since(&mux, &app, known.clone());
        assert_eq!(after["unchanged"], true, "identity is not a workspace field: {after}");
        assert_eq!(after["tree_revision"], known["tree_revision"]);
    }
    mux.shutdown();
}

#[test]
fn a_remote_devices_known_never_moves_with_an_incognito_workspace() {
    // hq#8813: the daemon's tree revision counts every change, so a phone
    // that held it would see an incognito workspace's changes as a revision
    // that moved while its rows did not.
    let mux = test_mux();
    let app = app(&mux);
    let private = create(&mux, &app, "private-space", true);
    let normal = create(&mux, &app, "normal-space", false);
    let local = listed(&mux, &app);
    let private_id = row(&local, &private).unwrap()["id"].as_u64().unwrap();
    let normal_id = row(&local, &normal).unwrap()["id"].as_u64().unwrap();
    let rename = |workspace: u64, name: &str| {
        let reply = line(
            &mux,
            &app,
            json!({"id": "rename", "cmd": "rename-workspace", "workspace": workspace, "name": name}),
        );
        assert_eq!(reply["ok"], true, "{reply}");
    };

    let phone = phone(&mux);
    let first = listed_since(&mux, &phone, json!({}));
    assert!(!first.to_string().contains(&private), "{first}");
    let known = known_of(&first);
    let again = listed_since(&mux, &phone, known.clone());
    assert_eq!(again["unchanged"], true, "{again}");
    assert_eq!(again["tree_revision"], known["tree_revision"]);

    // The Mac renames its incognito workspace: nothing the phone may see changed.
    let app_known = known_of(&listed_since(&mux, &app, json!({})));
    rename(private_id, "secret-plans");
    let app_after = listed_since(&mux, &app, app_known);
    assert!(app_after.get("unchanged").is_none(), "the app sees its own rename: {app_after}");
    let after = listed_since(&mux, &phone, known.clone());
    assert_eq!(after["unchanged"], true, "an incognito rename moved the phone's tree: {after}");
    assert_eq!(after["tree_revision"], known["tree_revision"]);
    // The daemon's counters moved with the rename; the phone's answer carries
    // none of them, only what it holds, so it never learns of the edit.
    let counters = ["workspace_revision", "pane_revision", "terminal_revision"];
    let daemon = line(&mux, &app, json!({"id": "d", "cmd": "list-workspaces"}))["data"].clone();
    assert!(
        counters.iter().any(|counter| daemon[*counter] != known[*counter]),
        "the incognito rename moved no daemon counter, so this test proves nothing: {daemon}"
    );
    for counter in counters {
        assert_eq!(
            after[counter], known[counter],
            "{counter} moved with an incognito edit: {after}"
        );
    }

    // A normal rename does.
    rename(normal_id, "visible-name");
    let renamed = listed_since(&mux, &phone, known.clone());
    assert!(renamed.get("unchanged").is_none(), "{renamed}");
    assert!(renamed.to_string().contains("visible-name"), "{renamed}");
    assert!(!renamed.to_string().contains(&private), "{renamed}");
    assert_ne!(renamed["tree_revision"], known["tree_revision"]);
}

#[test]
fn a_remote_devices_first_screen_counts_and_fills_with_what_it_may_see() {
    // hq#8813: `limit` takes the first N of the workspaces the phone may see,
    // and `total` counts only those, so neither the page nor the count says
    // that an incognito workspace exists.
    let mux = test_mux();
    let app = app(&mux);
    let first_private = create(&mux, &app, "private-first", true);
    let visible = ["one", "two", "three"].map(|name| create(&mux, &app, name, false));
    let second_private = create(&mux, &app, "private-second", true);
    let all = listed(&mux, &app).len();

    let phone = phone(&mux);
    let whole = listed(&mux, &phone);
    let seen = whole.len();
    assert_eq!(seen, all - 2, "{whole:?}");
    let first_ids = |page: &Value| -> Vec<Value> {
        page["workspaces"]
            .as_array()
            .unwrap()
            .iter()
            .map(|row| row["resource_id"].clone())
            .collect()
    };
    let whole_ids: Vec<Value> = whole.iter().map(|row| row["resource_id"].clone()).collect();
    // The sidebar order of what the phone may see: every row of its whole list.
    let all_page =
        line(&mux, &phone, json!({"id": "all", "cmd": "list-workspaces", "limit": seen + 5}));
    let order = first_ids(&all_page["data"]);
    let (mut sorted_order, mut sorted_whole) = (order.clone(), whole_ids.clone());
    sorted_order.sort_by_key(Value::to_string);
    sorted_whole.sort_by_key(Value::to_string);
    assert_eq!(sorted_order, sorted_whole, "{all_page}");
    for limit in [1, 2, seen, seen + 5] {
        let reply =
            line(&mux, &phone, json!({"id": "first", "cmd": "list-workspaces", "limit": limit}));
        assert_eq!(reply["ok"], true, "{reply}");
        let page = &reply["data"];
        assert_eq!(page["total"], json!(seen), "limit {limit}: {page}");
        assert_eq!(first_ids(page), order[..limit.min(seen)], "limit {limit}: {page}");
        let text = page.to_string();
        assert!(!text.contains(&first_private) && !text.contains(&second_private), "{text}");
    }
    for name in visible {
        assert!(whole_ids.contains(&json!(name.clone())), "{name} missing: {whole_ids:?}");
    }
    // The Mac still counts and lists every workspace.
    let reply = line(&mux, &app, json!({"id": "first", "cmd": "list-workspaces", "limit": 1}));
    assert_eq!(reply["data"]["total"], json!(all), "{reply}");

    // With `known`, a part never carries a revision; the whole one does, and is unchanged next.
    let reply =
        line(&mux, &phone, json!({"id": "k", "cmd": "list-workspaces", "known": {}, "limit": 1}));
    assert!(reply["data"].get("tree_revision").is_none(), "{reply}");
    let reply = line(
        &mux,
        &phone,
        json!({"id": "k", "cmd": "list-workspaces", "known": {}, "limit": seen}),
    );
    let page = &reply["data"];
    assert_eq!(page["total"], json!(seen), "{page}");
    assert!(page["tree_revision"].is_string(), "{page}");
    let known = json!({"registry_id": page["registry_id"], "tree_revision": page["tree_revision"]});
    let again = line(
        &mux,
        &phone,
        json!({"id": "k", "cmd": "list-workspaces", "known": known, "limit": 1}),
    );
    assert_eq!(again["data"]["unchanged"], true, "{again}");
}

#[test]
fn a_remote_devices_known_moves_with_the_sidebar_order_it_sees() {
    // hq#8813: a `limit` page is taken in sidebar order, so the digest a
    // phone holds moves when the sidebar order of what it may see moves,
    // although no row of the tree changed.
    let mux = test_mux();
    let app = app(&mux);
    let _private = create(&mux, &app, "private-order", true);
    let names = ["first", "second", "third"].map(|name| create(&mux, &app, name, false));
    let (registry_id, _) = mux.registry_identity();
    let item_of = |doc: &Value, workspace: &str| -> Option<Value> {
        doc["items"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|item| {
                item["body"]["type"] == "workspace" && item["body"].to_string().contains(workspace)
            })
            .cloned()
    };
    let sidebar = |key: &str| -> Value {
        // A read carries no idempotency key.
        let params = json!({"machine": "current", "session": "current"});
        let request = resource_request(key, "sidebar.get", params, None);
        assert!(handle_connection_message(&mux, app.0, &request, &app.1, &app.3));
        let reply = pop_json(&app.2);
        assert_eq!(reply["ok"], true, "{reply}");
        let result = &reply["result"];
        let doc = if result["value"]["items"].is_array() { &result["value"] } else { result };
        assert!(doc["items"].is_array(), "no sidebar items: {reply}");
        doc.clone()
    };
    let doc = sidebar("get-1");
    let missing: Vec<Value> = names
        .iter()
        .filter(|name| item_of(&doc, name).is_none())
        .map(|name| json!({"session_id": registry_id, "workspace_id": name}))
        .collect();
    if !missing.is_empty() {
        let adopted = v2(&mux, &app, "sidebar.adopt", json!({"refs": missing}), "adopt");
        assert_eq!(adopted["ok"], true, "{adopted}");
    }

    let phone = phone(&mux);
    let held = listed_since(&mux, &phone, json!({}));
    let known = known_of(&held);
    let again = listed_since(&mux, &phone, known.clone());
    assert_eq!(again["unchanged"], true, "{again}");

    // The Mac drags a workspace that is not the phone's first row to the top
    // of its section (new workspaces may already list first by default).
    let page = line(&mux, &phone, json!({"id": "p0", "cmd": "list-workspaces", "limit": 1}));
    let top = page["data"]["workspaces"][0]["resource_id"].clone();
    let target = names.iter().find(|name| json!(name) != top).expect("a row below the top");
    let doc = sidebar("get-2");
    let last = item_of(&doc, target).unwrap_or_else(|| panic!("no item: {doc}"));
    let moved = v2(
        &mux,
        &app,
        "sidebar.move",
        json!({"items": [last["id"]], "to": {"section": last["section"], "index": 0}}),
        "move",
    );
    assert_eq!(moved["ok"], true, "{moved}");
    let page = line(&mux, &phone, json!({"id": "p", "cmd": "list-workspaces", "limit": 1}));
    assert_eq!(page["data"]["workspaces"][0]["resource_id"], json!(target), "{page}");

    let after = listed_since(&mux, &phone, known.clone());
    assert!(
        after.get("unchanged").is_none(),
        "a sidebar reorder left the phone unchanged: {after}"
    );
    assert_ne!(after["tree_revision"], known["tree_revision"], "{after}");
    mux.shutdown();
}

#[test]
fn a_remote_devices_page_counts_with_the_view_its_rows_were_read_with() {
    // hq#8813 review: a workspace that turns incognito while a page is read
    // is read again with the new view, never left out of the rows by a later
    // prune but still counted in `total`.
    let mux = test_mux();
    let app = app(&mux);
    let _first = create(&mux, &app, "page-first", false);
    let phone = phone(&mux);
    let mut reads = 0;
    let reply = crate::server::incognito_remote::list_with_one_view(&mux, phone.0, |view| {
        reads += 1;
        if reads == 1 {
            // After the view was read, before the rows are.
            create(&mux, &app, "page-private", true);
        }
        Ok(list_workspaces_reply_first(&mux, 50, 0, view)?.0)
    })
    .unwrap();
    assert_eq!(reads, 2, "the page was not read again with the new view: {reply}");
    assert!(!reply.to_string().contains("page-private"), "{reply}");
    let rows = reply["workspaces"].as_array().unwrap();
    assert_eq!(reply["total"], json!(rows.len()), "{reply}");

    // Through the socket: the page and `total` agree on what the phone sees.
    let page = line(&mux, &phone, json!({"id": "p", "cmd": "list-workspaces", "limit": 50}));
    let rows = page["data"]["workspaces"].as_array().unwrap();
    assert!(!page.to_string().contains("page-private"), "{page}");
    assert_eq!(page["data"]["total"], json!(rows.len()), "{page}");
    mux.shutdown();
}

#[test]
fn a_remote_devices_unchanged_reply_leaves_out_counters_it_did_not_send() {
    // `Tree` declares the counters optional, not nullable: a `known` with only
    // the registry and tree revision is answered without them, never null.
    let mux = test_mux();
    let app = app(&mux);
    let _private = create(&mux, &app, "private-partial", true);
    let phone = phone(&mux);
    let held = listed_since(&mux, &phone, json!({}));
    let known = json!({"registry_id": held["registry_id"], "tree_revision": held["tree_revision"]});
    let again = listed_since(&mux, &phone, known);
    assert_eq!(again["unchanged"], true, "{again}");
    for counter in ["workspace_revision", "pane_revision", "terminal_revision"] {
        assert!(again.get(counter).is_none(), "{counter} must be left out, not null: {again}");
    }
    mux.shutdown();
}
