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
        "session.journal.restore.preview",
        "session.journal.checkpoint.list",
        "session.journal.segment.list",
    ] {
        let held = read(&mux, &phone, operation, &format!("{operation}-held"));
        assert_eq!(held["ok"], false, "{operation}: {held}");
        assert_eq!(held["error"]["details"]["reason"], "incognito_unpruned", "{operation}: {held}");
        assert!(!held.to_string().contains(&private), "{operation}: {held}");
        assert!(!held.to_string().contains("private-space"), "{operation}: {held}");
    }
    let mac = read(&mux, &app, "session.snapshot", "snapshot-app");
    assert_eq!(mac["ok"], true, "the Mac app's read: {mac}");
    // A client's snapshot, the session's and a conversation list are pruned instead, as
    // `list-clients` is.
    for operation in ["client.list", "session.snapshot", "conversation.list"] {
        let answered = read(&mux, &phone, operation, &format!("{operation}-answered"));
        assert_eq!(answered["ok"], true, "{operation}: {answered}");
        assert!(!answered.to_string().contains(&private), "{operation}: {answered}");
    }
    let snapshot = read(&mux, &phone, "session.snapshot", "snapshot-normal");
    assert!(snapshot.to_string().contains(&normal), "{snapshot}");
    mux.shutdown();
}

/// The rows `operation` lists to `conn` in workspace `workspace`.
fn rows_in(mux: &Arc<Mux>, conn: &Conn, operation: &str, workspace: &str) -> Vec<Value> {
    let params = json!({"machine": "current", "session": "current", "workspace": workspace});
    let key = format!("rows-{operation}-{workspace}");
    let request = resource_request(&key, operation, params, None);
    assert!(handle_connection_message(mux, conn.0, &request, &conn.1, &conn.3));
    let reply = pop_json(&conn.2);
    let result = &reply["result"];
    let rows = [&result["value"], &result["items"], &result["value"]["items"], result];
    rows.into_iter().find_map(Value::as_array).cloned().unwrap_or_default()
}

/// The ids of workspace `workspace` and of every screen, pane, tab, terminal
/// and browser in it, as `conn` reads them.
fn objects_of(mux: &Arc<Mux>, conn: &Conn, workspace: &str) -> Vec<String> {
    let mut objects = vec![workspace.to_string()];
    for operation in ["screen.list", "pane.list", "tab.list", "terminal.list", "browser.list"] {
        let rows = rows_in(mux, conn, operation, workspace);
        objects.extend(rows.iter().filter_map(|row| row["id"].as_str()).map(str::to_string));
    }
    objects
}

/// A terminal of workspace `workspace` and the tab, pane and screen that hold
/// it, each inside the one before; None of them when it has no terminal.
fn nested_in(mux: &Arc<Mux>, conn: &Conn, workspace: &str) -> HashMap<&'static str, String> {
    let mut objects = HashMap::from([("workspace", workspace.to_string())]);
    let find = |operation: &str, id: &Value| {
        rows_in(mux, conn, operation, workspace).into_iter().find(|row| &row["id"] == id)
    };
    let terminals = rows_in(mux, conn, "terminal.list", workspace);
    let Some(terminal) = terminals.into_iter().find(|row| row["tab_id"].is_string()) else {
        return objects;
    };
    let tab = find("tab.list", &terminal["tab_id"]).unwrap_or_default();
    let pane = find("pane.list", &tab["pane_id"]).unwrap_or_default();
    let chain = [
        ("terminal", &terminal["id"]),
        ("tab", &terminal["tab_id"]),
        ("pane", &tab["pane_id"]),
        ("screen", &pane["screen_id"]),
    ];
    for (kind, id) in chain {
        if let Some(id) = id.as_str() {
            objects.insert(kind, id.to_string());
        }
    }
    objects
}

/// The normal workspace's objects as the Mac app reads them now, for the next
/// operation of the walk: a fresh normal workspace, with a second pane, when
/// an operation before closed or emptied the last one. (A browser tab needs
/// the app's engine, which a test session has not.)
fn walk_targets(
    mux: &Arc<Mux>,
    app: &Conn,
    normal: &mut String,
    round: usize,
) -> HashMap<&'static str, String> {
    let objects = nested_in(mux, app, normal);
    if ["screen", "pane", "tab", "terminal"].iter().all(|kind| objects.contains_key(kind)) {
        return objects;
    }
    *normal = create(mux, app, &format!("normal-{round}"), false);
    let made = v2(mux, app, "pane.create", json!({"workspace": *normal}), &format!("pane-{round}"));
    assert_eq!(made["ok"], true, "{made}");
    nested_in(mux, app, normal)
}

/// A well-formed value of catalog type `ty`, naming `targets` where it names
/// an object: what the walk sends in a required field, so an operation gets
/// past validation to its handler.
fn sample(types: &Value, ty: &Value, targets: &HashMap<&str, String>, depth: usize) -> Value {
    let object = |kind: &Value| {
        kind.as_str().and_then(|kind| targets.get(kind)).map_or(json!("current"), |id| json!(id))
    };
    match ty["kind"].as_str().unwrap_or_default() {
        "primitive" => match ty["name"].as_str().unwrap_or_default() {
            "boolean" => json!(false),
            "int32" | "uint32" | "uint16" => json!(ty["minimum"].as_u64().unwrap_or(1).max(1)),
            "float64" => json!(1.0),
            "decimal" => json!("1"),
            "base64" => json!("eA=="),
            "json" => json!({}),
            _ => json!("x".repeat(ty["min_length"].as_u64().unwrap_or(1).max(1) as usize)),
        },
        "enum" => ty["values"][0].clone(),
        "array" => Value::Array(
            (0..ty["min_items"].as_u64().unwrap_or(0))
                .map(|_| sample(types, &ty["items"], targets, depth + 1))
                .collect(),
        ),
        "resource_id" | "selector" => object(&ty["resource"]),
        "ref" if depth < 8 => {
            let name = ty["name"].as_str().unwrap_or_default();
            sample(types, &types[name], targets, depth + 1)
        }
        "union" => sample(types, &ty["variants"][0], targets, depth + 1),
        "object" => Value::Object(
            ty["fields"]
                .as_object()
                .into_iter()
                .flatten()
                .filter(|(_, field)| field["required"] == true)
                .map(|(name, field)| {
                    (name.clone(), sample(types, &field["type"], targets, depth + 1))
                })
                .collect(),
        ),
        "map" => json!({}),
        _ => Value::Null,
    }
}

/// Every line `outbound` holds within `wait`.
fn drain(outbound: &BoundedOutbound, wait: Duration) -> Vec<Value> {
    let deadline = Instant::now() + wait;
    let mut lines = Vec::new();
    while Instant::now() < deadline {
        match outbound.try_pop() {
            Some(line) => lines.push(serde_json::from_str(&line).expect("outbound JSON")),
            None => std::thread::sleep(Duration::from_millis(5)),
        }
    }
    lines
}

/// What a phone is refused while a workspace is incognito, by family: the
/// operations the connection's own handler answers from the session's state
/// without `prune_reply` (the journal's reads and writes) and the rendered
/// sidebar, which cannot leave a row out. None was answered to a phone before
/// T45 (the old remote allowlist named seven operations, none of them). Named
/// here, so the walk does not judge the refusal by its own predicate.
const HELD_FAMILIES: [&str; 2] = ["session.journal.", "sidebar_view.attach"];

/// Answered to a phone while a workspace is incognito, though in a held
/// family or the connection's own: each acts on what it names, filters its
/// stream item by item or has its reply pruned. The seven operations the old
/// remote allowlist named come first: none may be held.
const ANSWERED_WHILE_INCOGNITO: [&str; 25] = [
    "notification.clear",
    "sidebar_layout.get",
    "sidebar_layout.update",
    "workspace_group.create",
    "workspace_group.update",
    "workspace_group.delete",
    "workspace.place",
    "session.snapshot",
    // Services that read no workspace.
    "chief.engine.get",
    "chief.stop",
    "chief.profile.list",
    "cloud.vm.networks",
    "participant.avatar.get",
    "language_packs.ensure",
    "session.events",
    "session.journal.subscribe",
    "conversation.events",
    "conversation.list",
    "conversation.history",
    "conversation.send",
    "conversation.typing",
    "conversation.draft",
    "terminal.attach",
    "terminal.renderer_grant.create",
    "client.list",
];

/// T45 (reviews of #75512): every operation of the catalog, from a fresh
/// phone, while a workspace is incognito, with its required fields filled and
/// its selectors naming the normal workspace's own objects, so it reaches its
/// handler. No reply and no stream item names any object of the incognito
/// workspace (its screens, panes, tabs and terminals as the Mac app reads
/// them); only operations of the [`HELD_FAMILIES`] are refused for it, and
/// none of [`ANSWERED_WHILE_INCOGNITO`].
#[test]
fn a_remote_device_walks_every_catalog_operation_and_never_reaches_an_incognito_workspace() {
    let mux = test_mux();
    mux.configure_sidebar_plugin(Some(SidebarPluginOptions {
        command: vec!["/bin/cat".to_string()],
        cwd: None,
    }));
    let app = app(&mux);
    let ensured = v2(&mux, &app, "sidebar_view.ensure", json!({"cols": 20, "rows": 4}), "ensure");
    assert_eq!(ensured["ok"], true, "{ensured}");
    let private = create(&mux, &app, "private-space", true);
    let made = v2(&mux, &app, "pane.create", json!({"workspace": private}), "private-pane");
    assert_eq!(made["ok"], true, "{made}");
    let secrets = objects_of(&mux, &app, &private);
    assert!(secrets.len() >= 5, "the incognito workspace's objects: {secrets:?}");
    let mut normal = String::new();
    let catalog: Value =
        serde_json::from_str(crate::packed_catalogs::RESOURCE_OPERATIONS_V2).unwrap();
    let types = &catalog["types"];
    let mut operations: Vec<_> = catalog["operations"].as_object().unwrap().iter().collect();
    // What closes or resets the walk's own objects goes last; the session's shutdown not at all.
    let last = |name: &str| ["close", "delete", "detach", "reset"].iter().any(|w| name.contains(w));
    operations.retain(|(name, _)| name.as_str() != "session.shutdown");
    operations.sort_by_key(|(name, _)| (last(name), name.to_string()));
    let (mut held, mut unresolved, mut handled, mut phones) = (vec![], vec![], 0, vec![]);
    for (index, (name, spec)) in operations.into_iter().enumerate() {
        let targets = walk_targets(&mux, &app, &mut normal, index);
        let phone = phone(&mux);
        let id = format!("walk-{name}");
        let mut params = json!({});
        for (selector, need) in spec["params"]["selectors"].as_object().into_iter().flatten() {
            let value = match (targets.get(selector.as_str()), selector.as_str()) {
                (Some(id), _) => json!(id),
                (None, "stream") => json!(format!("stream_{:032}", 90_000 + index)),
                (None, _) if need == "required" => json!("current"),
                _ => continue,
            };
            params[selector.as_str()] = value;
        }
        for (field, spec) in spec["params"]["fields"].as_object().into_iter().flatten() {
            let value = match field.as_str() {
                "stream_id" => json!(format!("stream_{:032}", index + 1)),
                field if field.ends_with("timeout_ms") => json!("1"),
                _ if spec["required"] == true => sample(types, &spec["type"], &targets, 0),
                _ => continue,
            };
            params[field.as_str()] = value;
        }
        let key = (spec["idempotency"] == "required").then_some(id.as_str());
        let request = resource_request(&id, name, params, key);
        handle_connection_message(&mux, phone.0, &request, &phone.1, &phone.3);
        let lines = drain(&phone.2, Duration::from_millis(20));
        let reply = lines.iter().find(|line| line["id"] == id.as_str()).cloned();
        let text = serde_json::to_string(&lines).unwrap();
        for secret in &secrets {
            assert!(!text.contains(secret.as_str()), "{name} named {secret}: {text}");
        }
        assert!(!text.contains("private-space"), "{name} named the incognito workspace: {text}");
        let Some(reply) = reply else {
            phones.push((name.clone(), phone));
            continue;
        };
        let code = reply["error"]["code"].as_str().unwrap_or_default();
        if reply["error"]["details"]["reason"] == "incognito_unpruned" {
            held.push(name.as_str());
        } else if code.starts_with("selector.") {
            unresolved.push(name.as_str());
        } else {
            // Answered, or refused by the operation's own checks of a sampled field.
            handled += 1;
        }
        phones.push((name.clone(), phone));
    }
    // What streams and late replies sent since.
    std::thread::sleep(Duration::from_millis(300));
    for (name, phone) in &phones {
        let text = serde_json::to_string(&drain(&phone.2, Duration::ZERO)).unwrap();
        for secret in &secrets {
            assert!(!text.contains(secret.as_str()), "{name} later named {secret}: {text}");
        }
    }
    let family = |name: &str| HELD_FAMILIES.iter().any(|family| name.starts_with(family));
    for name in &held {
        assert!(family(name), "{name} is held: {held:?}");
    }
    for name in ANSWERED_WHILE_INCOGNITO {
        assert!(!held.contains(&name), "{name} is held");
    }
    for family in HELD_FAMILIES {
        assert!(held.iter().any(|name| name.starts_with(family)), "nothing of {family} is held");
    }
    // A test session has no browser engine (a browser tab is the app's), no split to name and no
    // frontend projection: those operations alone stop at their selector.
    let no_object = |name: &&str| {
        name.starts_with("browser.")
            || name.starts_with("frontend_projection.")
            || ["column.update", "pane.split_ratio.set"].contains(name)
    };
    assert!(unresolved.iter().all(no_object), "unresolved selectors: {unresolved:?}");
    assert!(handled >= 280, "only {handled} operations were answered: {unresolved:?}");
    // An operation that names no target acts on the current workspace; the incognito one is
    // refused as an unknown workspace.
    let focused = v2(&mux, &app, "workspace.focus", json!({"workspace": private}), "focus-private");
    assert_eq!(focused["ok"], true, "{focused}");
    let phone = phone(&mux);
    let refused = v2(&mux, &phone, "pane.create", json!({}), "walk-pane-current");
    assert_eq!(refused["error"]["code"], "selector.not_found", "{refused}");
    mux.shutdown();
}

/// Finding 1 of the second review of #75512: a stream a phone opened before a
/// workspace turned incognito never carries it. `session.events` and the
/// journal leave its rows out item by item and keep sending the normal
/// workspaces' changes; a rendered sidebar, which cannot leave a row out,
/// ends before its next frame.
#[test]
fn a_remote_devices_open_streams_never_carry_a_workspace_that_turns_incognito() {
    let mux = test_mux();
    mux.configure_sidebar_plugin(Some(SidebarPluginOptions {
        command: vec!["/bin/cat".to_string()],
        cwd: None,
    }));
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    let ensured = v2(&mux, &app, "sidebar_view.ensure", json!({"cols": 20, "rows": 4}), "ensure");
    assert_eq!(ensured["ok"], true, "{ensured}");
    let sidebar = ensured["result"]["value"]["id"].as_str().unwrap().to_string();
    let phone = phone(&mux);
    let open = |operation: &str, stream: &str, extra: Value| {
        let mut params = json!({"machine": "current", "session": "current", "stream_id": stream});
        params.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        let request = resource_request(&format!("open-{operation}"), operation, params, None);
        assert!(handle_connection_message(&mux, phone.0, &request, &phone.1, &phone.3));
    };
    let events = "stream_00000000000000000000000000000071";
    let journal = "stream_00000000000000000000000000000072";
    let rendered = "stream_00000000000000000000000000000073";
    open("session.events", events, json!({}));
    open("session.journal.subscribe", journal, json!({"follow": true}));
    open("sidebar_view.attach", rendered, json!({"sidebar_view": sidebar}));
    let opened = drain(&phone.2, Duration::from_millis(300));
    for operation in ["session.events", "session.journal.subscribe", "sidebar_view.attach"] {
        let reply = opened.iter().find(|line| line["id"] == format!("open-{operation}"));
        assert!(reply.is_some_and(|reply| reply["ok"] == true), "{operation}: {opened:?}");
    }
    // The Mac opens an incognito workspace with a pane, then a normal one.
    let private = create(&mux, &app, "private-space", true);
    let made = v2(&mux, &app, "pane.create", json!({"workspace": private}), "private-pane");
    assert_eq!(made["ok"], true, "{made}");
    let secrets = objects_of(&mux, &app, &private);
    let later = create(&mux, &app, "later-space", false);
    let renamed =
        v2(&mux, &app, "workspace.rename", json!({"workspace": normal, "name": "renamed"}), "rn");
    assert_eq!(renamed["ok"], true, "{renamed}");
    // The sidebar program draws again.
    mux.sidebar_plugin_surface().expect("the sidebar program").write_bytes(b"x\n").unwrap();
    let lines = drain(&phone.2, Duration::from_millis(1500));
    let text = serde_json::to_string(&lines).unwrap();
    for secret in &secrets {
        assert!(!text.contains(secret.as_str()), "a stream named {secret}: {text}");
    }
    assert!(!text.contains("private-space"), "a stream named the incognito workspace: {text}");
    let on = |stream: &'static str| lines.iter().filter(move |line| line["stream_id"] == stream);
    assert!(on(events).any(|line| line.to_string().contains(&later)), "no later change: {text}");
    assert!(on(events).any(|line| line.to_string().contains("renamed")), "no rename: {text}");
    let end = on(rendered).find(|line| line["type"] == "stream_end");
    assert!(end.is_some_and(|end| end["reason"] == "closed"), "the sidebar kept going: {text}");
    mux.shutdown();
}

/// A stream reads its pages on its own reader, without the registry lock, so it can read a
/// new incognito workspace's rows after the create committed and before the workspace reached
/// the tree (its tree revision has not moved yet). The create noted the workspace first, so
/// the stream's filter reads its hidden set again, and that read waits for the creator.
#[test]
fn a_stream_that_reads_a_new_incognito_workspace_before_its_tree_event_leaves_it_out() {
    let root = std::env::temp_dir()
        .join(format!("cmux-incognito-race-{}", crate::workspace_registry::new_uuid_v4()));
    let registry =
        crate::workspace_registry::WorkspaceRegistry::open(&root, "incognito-race").unwrap();
    let mux = Mux::from_workspace_registry(
        "incognito-race".to_owned(),
        SurfaceOptions::default(),
        registry,
        crate::mux::ProviderWorkspaceState::default(),
        true,
    )
    .unwrap();
    let app = app(&mux);
    create(&mux, &app, "normal-space", false);
    let phone = phone(&mux);
    let mut filter = crate::server::incognito_remote::StreamFilter::start(&mux, phone.0);
    assert!(filter.remote());
    // The filter read its view while no workspace was incognito.
    filter.prune(&mux, &mut json!({}));
    let (reader, generation) = mux.resource_event_reader().unwrap().expect("an on-disk reader");
    let (read_tx, read_rx) = std::sync::mpsc::channel::<bool>();
    let (item_tx, item_rx) = std::sync::mpsc::channel::<Value>();
    let item_rx = Arc::new(Mutex::new(item_rx));
    // What the hook saw: the page carried the new workspace, and an item that came before the
    // tree event.
    let seen = Arc::new(Mutex::new(None::<(bool, Option<Value>)>));
    let worker_mux = mux.clone();
    let (hook_rx, hook_seen) = (item_rx.clone(), seen.clone());
    mux.set_workspace_committed_hook_for_test(move || {
        std::thread::spawn(move || {
            let page = reader.resource_events_after(&generation, 0).unwrap();
            let changes = page.batches.iter().flat_map(|batch| {
                batch.changes.as_array().cloned().unwrap_or_default().into_iter()
            });
            let mut item = json!({"kind": "delta", "changes": changes.collect::<Vec<_>>()});
            let _ = read_tx.send(item.to_string().contains("private-space"));
            filter.prune(&worker_mux, &mut item);
            let _ = item_tx.send(item);
        });
        // The rows were read while this creator holds the registry lock. The filter waits for
        // it, so no item comes before the tree event.
        let carried = read_rx.recv().unwrap_or(false);
        let early = hook_rx.lock().unwrap().recv_timeout(Duration::from_millis(300)).ok();
        *hook_seen.lock().unwrap() = Some((carried, early));
    });
    let private = create(&mux, &app, "private-space", true);
    let (carried, early) = seen.lock().unwrap().take().expect("the hook did not run");
    assert!(carried, "the page read before the tree event did not carry the new workspace");
    assert!(early.is_none(), "the filter answered before the create's tree event: {early:?}");
    let item = item_rx.lock().unwrap().recv_timeout(Duration::from_secs(10)).expect("the item");
    let text = item.to_string();
    assert!(!text.contains(&private), "the item named the incognito workspace: {text}");
    assert!(!text.contains("private-space"), "the item named the incognito workspace: {text}");
    assert!(text.contains("normal-space"), "the item lost the normal workspace: {text}");
    mux.shutdown();
    let _ = std::fs::remove_dir_all(&root);
}

/// A new tab, or a new pane, in an incognito workspace already hidden notes no new incognito
/// id, and a live stream reads the committed rows on its own reader while its view can still be
/// the one it read before they existed, its tree revision not moved yet (`settle_for_test`
/// holds the view there). The tab row names its hidden pane (a new pane row its hidden screen),
/// so the filter learns the new object from the item, and the terminal row, which names only
/// the new tab (with the terminal's title and folder), is left out too.
#[test]
fn a_new_tab_in_a_hidden_workspace_read_with_the_view_from_before_it_is_left_out() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "normal-space", false);
    let private = create(&mux, &app, "private-space", true);
    let made = v2(&mux, &app, "pane.create", json!({"workspace": private}), "private-pane");
    assert_eq!(made["ok"], true, "{made}");
    let pane = nested_in(&mux, &app, &private)["pane"].clone();
    let phone = phone(&mux);
    // Other tests note workspaces in this process too, which makes the filter read its view
    // again: a round counts only when nothing was noted meanwhile.
    for (operation, params) in [
        ("tab.create_terminal", json!({"pane": pane})),
        ("pane.create", json!({"workspace": private})),
    ] {
        let judged = (0..20).any(|round| {
            let mut filter = crate::server::incognito_remote::StreamFilter::start(&mux, phone.0);
            // The stream's view, read before the new objects existed.
            assert!(filter.hides_a_workspace(&mux), "the incognito workspace is not hidden");
            let before = objects_of(&mux, &app, &private);
            let head = mux.resource_events_after(0).unwrap().head_revision;
            let key = format!("{operation}-{round}");
            let made = v2(&mux, &app, operation, params.clone(), &key);
            assert_eq!(made["ok"], true, "{operation}: {made}");
            // As between the commit and the tree event: the view's revision is the tree's.
            filter.settle_for_test(&mux);
            let page = mux.resource_events_after(head).unwrap();
            let changes = page.batches.iter().flat_map(|batch| {
                batch.changes.as_array().cloned().unwrap_or_default().into_iter()
            });
            let mut item = json!({"kind": "delta", "changes": changes.collect::<Vec<_>>()});
            let raw = item.to_string();
            let new: Vec<String> = objects_of(&mux, &app, &private)
                .into_iter()
                .filter(|id| !before.contains(id))
                .collect();
            assert!(new.iter().any(|id| id.starts_with("term_")), "{operation}: no new terminal");
            for id in &new {
                assert!(raw.contains(id.as_str()), "{operation}: the page lacks {id}: {raw}");
            }
            let reads = filter.reads_for_test();
            filter.prune(&mux, &mut item);
            if filter.reads_for_test() != reads {
                return false;
            }
            let text = item.to_string();
            for id in &new {
                assert!(!text.contains(id.as_str()), "{operation}: the item named {id}: {text}");
            }
            // The terminal's own live record names only its tab, as `session.events` sends it.
            let terminal = new.iter().find(|id| id.starts_with("term_")).unwrap();
            let tab = new.iter().find(|id| id.starts_with("tab_")).unwrap();
            let mut live = json!({"kind": "delta", "changes": [{
                "kind": "upsert", "sequence": 0, "resource": "terminal", "id": terminal,
                "value": {"tab_id": tab, "title": "private title"},
            }]});
            filter.prune(&mux, &mut live);
            assert_eq!(live["changes"], json!([]), "{operation}: the live record went out: {live}");
            filter.reads_for_test() == reads
        });
        assert!(judged, "{operation}: other tests kept noting workspaces");
    }
    mux.shutdown();
}

/// With no live workspace hidden, a moved tree (a rename, a title, a new tab) costs a remote
/// device's stream no read of the hidden set, even once a saved group was noted incognito
/// (kept for the life of the process): only a new note can hide something more.
#[test]
fn a_remote_devices_stream_reads_nothing_when_the_tree_moves_and_no_workspace_is_hidden() {
    let mux = test_mux();
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    crate::state::store::note_incognito_saved(&format!(
        "saved-{}",
        crate::workspace_registry::new_uuid_v4()
    ));
    let phone = phone(&mux);
    let mut filter = crate::server::incognito_remote::StreamFilter::start(&mux, phone.0);
    // Other tests note workspaces in this process too: a round counts only when nothing was
    // noted meanwhile.
    for round in 0..20 {
        filter.prune(&mux, &mut json!({}));
        assert!(!filter.hides_a_workspace(&mux));
        let (generation, reads) =
            (crate::state::store::incognito_generation(), filter.reads_for_test());
        let renamed = v2(
            &mux,
            &app,
            "workspace.rename",
            json!({"workspace": normal, "name": format!("renamed-{round}")}),
            &format!("rename-{round}"),
        );
        assert_eq!(renamed["ok"], true, "{renamed}");
        filter.prune(&mux, &mut json!({}));
        if crate::state::store::incognito_generation() == generation {
            assert_eq!(filter.reads_for_test(), reads, "a moved tree read the hidden set");
            mux.shutdown();
            return;
        }
    }
    panic!("other tests kept noting workspaces");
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
