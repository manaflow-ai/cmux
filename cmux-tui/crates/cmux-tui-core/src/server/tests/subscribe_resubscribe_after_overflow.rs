//! A `subscribe` stream whose mailbox fills (`event_bus::MAX_PENDING_EVENTS`) ends with one
//! `{"event":"overflow"}` line while its connection stays open. The app answers that line by sending
//! `subscribe` again on the same connection (cmux#76405). That second `subscribe` must be accepted at
//! once, even while the old stream's thread is still finishing, and must start exactly one new stream:
//! each later event arrives once, nothing from the old stream follows the overflow line, and the old
//! stream's permit (and mailbox) is given back.

use super::*;
use crate::event_bus::MAX_PENDING_EVENTS;
use crate::server::MuxClientRegistryExt as _;

type Conn = (u64, MessageWriter, Arc<BoundedOutbound>, Arc<ConnectionSurfaceScheduler>);

const OVERFLOW: &str = r#""event":"overflow""#;

fn connect(mux: &Arc<Mux>) -> Conn {
    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    (client, writer, outbound, scheduler)
}

fn send_subscribe(mux: &Arc<Mux>, conn: &Conn, id: &str) {
    let request = json!({"id": id, "cmd": "subscribe"}).to_string();
    assert!(handle_connection_message(mux, conn.0, &request, &conn.1, &conn.3));
}

/// Pops lines into `seen` until one satisfies `done`.
fn pop_until(conn: &Conn, seen: &mut Vec<String>, what: &str, done: impl Fn(&str) -> bool) {
    let deadline = Instant::now() + Duration::from_secs(60);
    while !seen.iter().any(|line| done(line)) {
        assert!(Instant::now() < deadline, "{what} never arrived after {} lines", seen.len());
        match conn.2.try_pop() {
            Some(line) => seen.push(line),
            None => std::thread::sleep(Duration::from_micros(200)),
        }
    }
}

fn is_status(line: &str, message: &str) -> bool {
    serde_json::from_str::<Value>(line)
        .is_ok_and(|value| value["event"] == "status" && value["message"].as_str() == Some(message))
}

fn is_reply(line: &str, id: &str) -> bool {
    serde_json::from_str::<Value>(line).is_ok_and(|value| value["id"] == id)
}

#[test]
fn resubscribe_on_the_same_connection_after_overflow_starts_exactly_one_new_stream() {
    let mux = test_mux();
    let conn = connect(&mux);
    let admission = &mux.control_clients().event_subscription_admission;

    send_subscribe(&mux, &conn, "sub-1");
    let mut seen = Vec::new();
    pop_until(&conn, &mut seen, "the first subscribe reply", |line| is_reply(line, "sub-1"));
    let reply: Value = serde_json::from_str(seen.last().unwrap()).unwrap();
    assert_eq!(reply["ok"], true, "{reply}");
    assert_eq!(admission.active(), 1);

    // Nothing reads the socket: the stream's thread blocks on its backpressured outbound
    // (two lines) and every later event waits in its mailbox until the mailbox overflows.
    for index in 0..MAX_PENDING_EVENTS + 64 {
        mux.emit(MuxEvent::Status(format!("fill-{index}")));
    }

    // The client reads again: the old stream drains what its mailbox accepted, then ends
    // with one overflow line.
    let mut before = Vec::new();
    pop_until(&conn, &mut before, "the overflow line", |line| line.contains(OVERFLOW));
    let overflow: Value = serde_json::from_str(before.last().unwrap()).unwrap();
    assert_eq!(overflow["event"], "overflow", "{overflow}");
    assert!(
        before.iter().filter(|line| is_status(line, "fill-0")).count() <= 1,
        "the old stream delivered an event twice"
    );

    // Resubscribe at once, as the app does: the old thread may still hold its permit.
    send_subscribe(&mux, &conn, "sub-2");
    let mut after = Vec::new();
    pop_until(&conn, &mut after, "the resubscribe reply", |line| is_reply(line, "sub-2"));
    let reply: Value =
        serde_json::from_str(after.iter().find(|line| is_reply(line, "sub-2")).unwrap()).unwrap();
    assert_eq!(reply["ok"], true, "resubscribe after overflow was refused: {reply}");

    // The old stream's thread ends and gives its permit back; one stream is left.
    let deadline = Instant::now() + Duration::from_secs(10);
    while admission.active() != 1 {
        assert!(
            Instant::now() < deadline,
            "{} subscription permits are held after resubscribe; want 1",
            admission.active()
        );
        std::thread::sleep(Duration::from_millis(2));
    }

    mux.emit(MuxEvent::Status("after-resubscribe".into()));
    mux.emit(MuxEvent::Status("settle".into()));
    pop_until(&conn, &mut after, "the marker", |line| is_status(line, "settle"));
    // A duplicate stream would still be writing: give it time to show.
    std::thread::sleep(Duration::from_millis(200));
    after.extend(std::iter::from_fn(|| conn.2.try_pop()));

    let markers = after.iter().filter(|line| is_status(line, "after-resubscribe")).count();
    assert_eq!(markers, 1, "an event after resubscribe arrived {markers} times: {after:?}");
    assert_eq!(after.iter().filter(|line| is_status(line, "settle")).count(), 1, "{after:?}");
    assert!(
        !after.iter().any(|line| line.contains(OVERFLOW)),
        "the new stream overflowed: {after:?}"
    );
    assert!(
        !after.iter().any(|line| line.contains(r#""message":"fill-"#)),
        "an old stream event followed its overflow line: {after:?}"
    );
    assert_eq!(admission.active(), 1);

    conn.1.close();
    assert!(
        admission.wait_until_idle(Instant::now() + Duration::from_secs(10)),
        "{} subscription permits outlived the closed connection",
        admission.active()
    );
}
