//! Cmd-W option 4: a reply reaches its connection after the events of its own command. The Mac
//! app counts the events it read before a reply as applied with it (its event barrier); a close
//! whose reply came first un-hid the closed row until the `workspace-closed` event caught up.
//! Replies took the control queue, which the writer empties before any stream item, and the
//! events thread may not even have queued the event yet when the command answered.

use super::*;

type Conn = (u64, MessageWriter, Arc<BoundedOutbound>, Arc<ConnectionSurfaceScheduler>);

fn connect(mux: &Arc<Mux>) -> Conn {
    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    (client, writer, outbound, scheduler)
}

fn line(mux: &Arc<Mux>, (client, writer, outbound, scheduler): &Conn, request: Value) -> Value {
    assert!(handle_connection_message(mux, *client, &request.to_string(), writer, scheduler));
    pop_json(outbound)
}

/// Takes every line up to `marker`, which `mux` emits now, so later lines are the test's own.
fn drain_through(mux: &Arc<Mux>, outbound: &BoundedOutbound, marker: &str) {
    mux.emit(MuxEvent::Status(marker.into()));
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        match outbound.try_pop() {
            Some(line) if line.contains(marker) => return,
            Some(_) => {}
            None => {
                assert!(Instant::now() < deadline, "{marker} never arrived");
                std::thread::sleep(Duration::from_millis(2));
            }
        }
    }
}

#[test]
fn a_close_reply_reaches_its_connection_after_the_workspace_closed_event() {
    let mux = test_mux();
    let app = connect(&mux);
    let reply = line(&mux, &app, json!({"id": "sub", "cmd": "subscribe", "tree_events": "deltas"}));
    assert_eq!(reply["ok"], true, "{reply}");
    let maker = connect(&mux);
    for name in ["kept", "closed"] {
        let made = line(&mux, &maker, json!({"id": name, "cmd": "create-workspace", "name": name}));
        assert_eq!(made["ok"], true, "{made}");
    }
    let listed = line(&mux, &maker, json!({"id": "list", "cmd": "list-workspaces"}));
    let closed = listed["data"]["workspaces"]
        .as_array()
        .and_then(|rows| rows.iter().find(|row| row["name"] == "closed"))
        .map(|row| row["id"].clone())
        .unwrap_or_else(|| panic!("no workspace named closed: {listed}"));
    drain_through(&mux, &app.2, "before-close");

    let request = json!({"id": "close", "cmd": "close-workspace", "workspace": closed});
    assert!(handle_connection_message(&mux, app.0, &request.to_string(), &app.1, &app.3));
    // The command may answer from a worker thread: take nothing until its reply is queued, so
    // the order below is the one the socket writer takes.
    let deadline = Instant::now() + Duration::from_secs(10);
    while !app.2.queued_lines().iter().any(|line| line.contains("\"close\"")) {
        assert!(Instant::now() < deadline, "close-workspace never answered");
        std::thread::sleep(Duration::from_millis(2));
    }
    let taken = drain_json(&app.2);
    let reply_at = taken
        .iter()
        .position(|message| message["id"] == "close")
        .unwrap_or_else(|| panic!("no reply: {taken:?}"));
    assert_eq!(taken[reply_at]["ok"], true, "{taken:?}");
    let closed_at = taken.iter().position(|message| {
        message["event"] == "workspace-closed" && message["workspace"] == closed
    });
    assert!(
        closed_at.is_some_and(|closed_at| closed_at < reply_at),
        "the reply reached the app before its workspace-closed event (event at {closed_at:?}, \
         reply at {reply_at}): {taken:?}"
    );
}

#[test]
fn a_reply_without_an_event_stream_goes_as_control() {
    let mux = test_mux();
    let app = connect(&mux);
    let reply = line(&mux, &app, json!({"id": "plain", "cmd": "create-workspace", "name": "one"}));
    assert_eq!(reply["ok"], true, "{reply}");
}

#[test]
fn an_ordered_reply_follows_its_streams_items_only_and_survives_a_close_after_control() {
    let service = RenderService::new();
    let text = |value: Value| service.serialize_control(&value).unwrap();
    let outbound = BoundedOutbound::default();
    let events = OutboundStream::new(1, text(json!({"overflow": 1})));
    let other = OutboundStream::new(2, text(json!({"overflow": 2})));
    outbound.push_regular(text(json!({"event": "e1"})), &events).unwrap();
    outbound.push_regular(text(json!({"event": "o1"})), &other).unwrap();
    outbound.push_regular(text(json!({"event": "e2"})), &events).unwrap();
    outbound.push_regular(text(json!({"event": "o2"})), &other).unwrap();
    outbound.push_control_after(text(json!({"id": "r"})), std::slice::from_ref(&events)).unwrap();
    outbound.push_control(text(json!({"id": "plain"}))).unwrap();
    let order: Vec<Value> =
        outbound.queued_lines().iter().map(|line| serde_json::from_str(line).unwrap()).collect();
    let names: Vec<String> = order
        .iter()
        .map(|message| message["event"].as_str().or(message["id"].as_str()).unwrap().to_owned())
        .collect();
    // Plain control still goes first; the ordered reply right after its stream's last item.
    assert_eq!(names, ["plain", "e1", "o1", "e2", "r", "o2"], "{order:?}");
    outbound.close_after_control();
    let left = drain_json(&outbound);
    assert_eq!(left, vec![json!({"id": "plain"}), json!({"id": "r"})], "replies survive");
}

#[test]
fn an_ordered_reply_with_nothing_queued_is_plain_control() {
    let service = RenderService::new();
    let outbound = BoundedOutbound::default();
    let events = OutboundStream::new(1, service.serialize_control(&json!({"o": 1})).unwrap());
    let reply = service.serialize_control(&json!({"id": "r"})).unwrap();
    outbound.push_control_after(reply, std::slice::from_ref(&events)).unwrap();
    assert_eq!(outbound.state.lock().unwrap().control.len(), 1);
    assert_eq!(pop_json(&outbound), json!({"id": "r"}));
}
