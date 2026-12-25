//! A phone on a slow link read the Mac's whole sidebar again after every workspace the Mac added.
//! While a Mac with 1,204 to 1,404 workspaces added 100 in a minute, a phone on a 1.5 Mbit/s link
//! read `list-personal` 26 to 30 times (65 to 73 KB each on the wire) and `sidebar.get` 24 to 30
//! times (38 to 41 KB each): 2.7 to 3.4 MB for changes of a few hundred bytes each (2026-12-11,
//! cmux-next-ios at 31f8a620).
//!
//! A subscriber that says `sidebar-doc-deltas-v1` is sent the document's changed rows
//! (`sidebar-doc-changed`, server/sidebar_doc_follow.rs) and `list-personal {known}` answers
//! `unchanged` for the revision held (`list-personal-known-v1`). The phone here is the one the app
//! has: the document's mirror (`cmux_layout_reducer::sidebar_doc::mirror::Mirror`), which applies a
//! batch only when it follows the revision held and asks for the document otherwise.
//!
//! `CMUX_SIDEBAR_BURST_BASE` (default 60) and `CMUX_SIDEBAR_BURST_CREATES` (default 100) size the
//! burst test; it prints SIDEBAR-BURST lines and writes them to
//! `$FAST_CHECKS_OUT/sidebar-burst.txt` when that is set:
//!
//! CMUX_SIDEBAR_BURST_BASE=1204 cargo test -p cmux-tui-core --release --lib -- sidebar_doc_deltas --nocapture

use super::incognito_remote::{Conn, app, create, v2};
use super::*;
use crate::server::cmd_subscribe::{Judged, SIDEBAR_DOC_DELTAS_CAPABILITY, SidebarDocFollower};
use crate::server::incognito_remote::{
    fail_ephemeral_reads_for_test, failed_ephemeral_reads_for_test,
};
use crate::server::personal::LIST_PERSONAL_KNOWN_CAPABILITY;
use cmux_layout_reducer::sidebar_doc::mirror::Mirror;
use flate2::Compression;
use flate2::write::DeflateEncoder;
use std::collections::VecDeque;
use std::io::Write as _;

/// The mobile host's threshold and envelope (cmux-mobile-host `link_deflate.rs`): a daemon line
/// of 16 KiB or more goes down deflated at `Compression::fast()` behind 9 bytes.
const DEFLATE_MIN_BYTES: usize = 16 * 1024;

/// The bytes a daemon line takes on the phone's link.
fn wire_bytes(text: &str) -> usize {
    if text.len() + 1 < DEFLATE_MIN_BYTES {
        return text.len() + 1;
    }
    let mut encoder = DeflateEncoder::new(Vec::with_capacity(text.len() / 4), Compression::fast());
    encoder.write_all(text.as_bytes()).unwrap();
    9 + encoder.finish().unwrap().len()
}

/// What crossed a phone's link from the Mac, by request.
#[derive(Default, Clone)]
struct Traffic {
    /// `(replies, bytes on the wire, bytes of text)` per request name; events under `event:NAME`.
    by_name: std::collections::BTreeMap<String, (usize, usize, usize)>,
}

impl Traffic {
    fn count(&mut self, name: &str, line: &str) {
        let entry = self.by_name.entry(name.to_string()).or_default();
        entry.0 += 1;
        entry.1 += wire_bytes(line);
        entry.2 += line.len() + 1;
    }

    fn replies(&self, name: &str) -> usize {
        self.by_name.get(name).map_or(0, |entry| entry.0)
    }

    fn wire(&self, name: &str) -> usize {
        self.by_name.get(name).map_or(0, |entry| entry.1)
    }
}

/// One connection that subscribes and asks on the same line, as a phone's daemon channel does:
/// its replies and its events come interleaved.
struct Line {
    conn: Conn,
    events: VecDeque<Value>,
    traffic: Traffic,
    next: u64,
}

impl Line {
    /// A connection that said `capabilities` (and `remote`, as the mobile host marks a phone's)
    /// and subscribed to tree deltas.
    fn subscribed(mux: &Arc<Mux>, capabilities: &[&str], remote: bool) -> Self {
        let (writer, outbound) = captured_writer();
        let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
        let scheduler =
            Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
        let mut line = Self {
            conn: (client, writer, outbound, scheduler),
            events: VecDeque::new(),
            traffic: Traffic::default(),
            next: 0,
        };
        let mut info = json!({"cmd": "set-client-info", "name": "iPhone", "kind": "ios",
                              "device_id": "phone-1", "capabilities": capabilities});
        if remote {
            info["remote"] = json!(true);
        }
        let reply = line.command(mux, info);
        assert_eq!(reply["ok"], true, "{reply}");
        let reply = line.command(mux, json!({"cmd": "subscribe", "tree_events": "deltas"}));
        assert_eq!(reply["ok"], true, "{reply}");
        line.traffic = Traffic::default();
        line
    }

    /// The reply to the request with `id`; the events that came before it wait in `events`.
    fn reply(&mut self, id: &str, name: &str) -> Value {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            assert!(Instant::now() < deadline, "no reply to {name}");
            let Some(text) = self.conn.2.try_pop() else {
                std::thread::sleep(Duration::from_millis(1));
                continue;
            };
            let message: Value = serde_json::from_str(&text).expect("outbound JSON");
            if message["id"] == id {
                self.traffic.count(name, &text);
                return message;
            }
            self.note_event(message, &text);
        }
    }

    fn note_event(&mut self, message: Value, text: &str) {
        let name = message["event"].as_str().unwrap_or("?").to_string();
        self.traffic.count(&format!("event:{name}"), text);
        self.events.push_back(message);
    }

    fn command(&mut self, mux: &Arc<Mux>, mut request: Value) -> Value {
        self.next += 1;
        let id = format!("r{}", self.next);
        request["id"] = json!(id);
        let name = request["cmd"].as_str().unwrap().to_string();
        let (client, writer, _, scheduler) = &self.conn;
        assert!(handle_connection_message(mux, *client, &request.to_string(), writer, scheduler));
        self.reply(&id, &name)
    }

    fn resource(&mut self, mux: &Arc<Mux>, operation: &str) -> Value {
        self.next += 1;
        let id = format!("r{}", self.next);
        let params = json!({"machine": "current", "session": "current"});
        let request = resource_request(&id, operation, params, None);
        let (client, writer, _, scheduler) = &self.conn;
        assert!(handle_connection_message(mux, *client, &request, writer, scheduler));
        let reply = self.reply(&id, operation);
        assert_eq!(reply["ok"], true, "{operation}: {reply}");
        reply
    }

    /// Every event up to the `marker` status, in order (the marker left out).
    fn events_until(&mut self, marker: &str) -> Vec<Value> {
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut out = Vec::new();
        loop {
            while let Some(event) = self.events.pop_front() {
                if event.to_string().contains(marker) {
                    return out;
                }
                out.push(event);
            }
            assert!(Instant::now() < deadline, "the marker {marker} never arrived: {out:?}");
            match self.conn.2.try_pop() {
                Some(text) => {
                    let message: Value = serde_json::from_str(&text).expect("outbound JSON");
                    if message.to_string().contains(marker) {
                        self.events.push_back(message);
                    } else {
                        self.note_event(message, &text);
                    }
                }
                None => std::thread::sleep(Duration::from_millis(1)),
            }
        }
    }
}

/// The events a client read its arrangement again on (cmux-next-ios `DaemonEvent.parse`: the ones
/// that are `.treeChanged`).
fn is_coarse(event: &Value) -> bool {
    matches!(
        event["event"].as_str(),
        Some("tree-changed" | "layout-changed" | "surface-exited" | "personal-changed")
    )
}

/// A phone that follows the document by its changed rows and reads `list-personal` with what it
/// holds: the model of the app's `WorkspaceSync`.
struct FollowingPhone {
    line: Line,
    mirror: Mirror,
    personal: Value,
    /// Whole `sidebar.get` replies read after the first.
    document_rereads: usize,
    /// `list-personal` answers that were `unchanged`.
    personal_unchanged: usize,
}

impl FollowingPhone {
    fn start(mux: &Arc<Mux>, remote: bool) -> Self {
        let line = Line::subscribed(
            mux,
            &[SIDEBAR_DOC_DELTAS_CAPABILITY, TREE_SELECTION_DELTAS_CAPABILITY],
            remote,
        );
        let mut phone = Self {
            line,
            mirror: Mirror::new(),
            personal: Value::Null,
            document_rereads: 0,
            personal_unchanged: 0,
        };
        phone.read_document(mux);
        phone.document_rereads = 0;
        phone.read_personal(mux);
        phone
    }

    fn read_document(&mut self, mux: &Arc<Mux>) {
        let reply = self.line.resource(mux, "sidebar.get");
        let loaded = self.mirror.load(reply["result"].to_string().as_bytes());
        assert_eq!(loaded["ok"], true, "{loaded}");
        self.document_rereads += 1;
    }

    fn read_personal(&mut self, mux: &Arc<Mux>) {
        // What the reply held says of itself, `{}` before one is held: as the app sends it.
        let mut known = json!({});
        for key in ["registry_id", "personal_revision"] {
            if let Some(value) = self.personal.get(key) {
                known[key] = value.clone();
            }
        }
        let request = json!({"cmd": "list-personal", "known": known});
        let reply = self.line.command(mux, request);
        assert_eq!(reply["ok"], true, "{reply}");
        if reply["data"]["unchanged"] == true {
            self.personal_unchanged += 1;
        } else {
            self.personal = reply["data"].clone();
        }
    }

    /// Takes `events` as the app does: the document's rows in place, the document whole when they
    /// do not follow what is held, and `list-personal` (with what is held) once for the coarse ones.
    fn take(&mut self, mux: &Arc<Mux>, events: &[Value]) {
        let mut coarse = false;
        for event in events {
            if event["event"] == "sidebar-doc-changed" {
                let applied = self.mirror.apply_batch(event.to_string().as_bytes());
                assert!(applied.get("error").is_none(), "{applied}: {event}");
                if applied["refetch"] == true {
                    self.read_document(mux);
                }
            } else if is_coarse(event) {
                coarse = true;
            }
        }
        if coarse {
            self.read_personal(mux);
        }
    }

    /// The document held and the document a fresh `sidebar.get` answers on this line.
    fn held_and_fresh_document(&mut self, mux: &Arc<Mux>) -> (Value, Value) {
        let reply = self.line.resource(mux, "sidebar.get");
        let mut fresh = Mirror::new();
        fresh.load(reply["result"].to_string().as_bytes());
        (json!(self.mirror.confirmed()), json!(fresh.confirmed()))
    }
}

/// A workspace added as the Mac app's New Workspace at the bottom adds one (`workspace.newAtBottom`):
/// created, then moved to the end of its machine's section. The move writes the personal order
/// too, so it is the one that sends `personal-changed`.
fn add_at_bottom(mux: &Arc<Mux>, app: &Conn, name: &str) -> String {
    let workspace = create(mux, app, name, false);
    let registry = mux.registry_identity().0;
    let moved = v2(
        mux,
        app,
        "sidebar.move",
        json!({"items": [format!("itm_w_{registry}_{workspace}")],
               "to": {"section": format!("sec_m_{registry}")}}),
        &format!("place-{name}"),
    );
    assert_eq!(moved["ok"], true, "{moved}");
    workspace
}

fn settle(mux: &Arc<Mux>, marker: &str) {
    mux.emit(MuxEvent::Status(marker.to_string()));
}

fn sized(name: &str, default: usize) -> usize {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(default)
}

/// What one create sends a delta subscriber, by name and in order, and that the document's rows
/// come before the `personal-changed` a client read everything again on.
#[test]
fn one_create_sends_the_documents_changed_rows_before_personal_changed() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut phone = FollowingPhone::start(&mux, false);
    let mut other = Line::subscribed(&mux, &[], false);
    // (The lines the phone's Swift tests replay: `SidebarDocumentFollowTests`.)
    println!("SIDEBAR-FIXTURE document: {}", other.resource(&mux, "sidebar.get"));
    println!("SIDEBAR-FIXTURE list: {}", other.command(&mux, json!({"cmd": "list-workspaces"})));

    add_at_bottom(&mux, &app, "second");
    settle(&mux, "one-create-marker");
    let events = phone.line.events_until("one-create-marker");
    let names: Vec<&str> = events.iter().filter_map(|event| event["event"].as_str()).collect();
    println!("SIDEBAR-ONE-CREATE events: {names:?}");
    for event in &events {
        println!("SIDEBAR-ONE-CREATE {} bytes: {event}", event.to_string().len() + 1);
    }
    let changed = names.iter().position(|name| *name == "sidebar-doc-changed");
    let personal = names.iter().position(|name| *name == "personal-changed");
    assert!(personal.is_some(), "a create sent no personal-changed: {names:?}");
    assert!(
        changed.is_some_and(|at| Some(at) < personal),
        "the document's rows did not come before personal-changed: {names:?}"
    );
    let batch = &events[changed.unwrap()];
    let rows = batch["changes"].as_array().cloned().unwrap_or_default();
    assert!(
        rows.iter().any(|row| row["kind"] == "state_upsert" && row["resource"] == "sidebar_item"),
        "the batch does not place the new workspace: {batch}"
    );
    phone.take(&mux, &events);
    let (held, fresh) = phone.held_and_fresh_document(&mux);
    assert_eq!(held, fresh, "the rows did not bring the document to the Mac's");
    assert_eq!(phone.document_rereads, 0, "the document was read whole again");

    println!("SIDEBAR-FIXTURE document after: {}", other.resource(&mux, "sidebar.get"));
    println!(
        "SIDEBAR-FIXTURE list after: {}",
        other.command(&mux, json!({"cmd": "list-workspaces"}))
    );
    let other_events = other.events_until("one-create-marker");
    assert!(
        other_events.iter().all(|event| event["event"] != "sidebar-doc-changed"),
        "a connection that did not ask got the document's rows: {other_events:?}"
    );
    assert!(other_events.iter().any(|event| event["event"] == "personal-changed"));
    mux.shutdown();
}

/// 100 creates: a phone that follows the document reads it whole never again, and what crosses
/// its link is a fraction of what a phone that reads everything again after each create takes.
/// At the end both hold what a fresh read answers.
#[test]
fn a_burst_of_creates_costs_a_following_phone_the_changed_rows_not_the_whole_replies() {
    let base = sized("CMUX_SIDEBAR_BURST_BASE", 60);
    let creates = sized("CMUX_SIDEBAR_BURST_CREATES", 100);
    let mux = test_mux();
    let app = app(&mux);
    for index in 0..base {
        create(&mux, &app, &format!("base-{index}"), false);
    }
    let mut phone = FollowingPhone::start(&mux, true);
    // The phone before: every whole reply again, once for each create's coarse events.
    let mut before = Line::subscribed(&mux, &[], true);
    for operation in ["sidebar.get", "sidebar_layout.get"] {
        before.resource(&mux, operation);
    }
    before.command(&mux, json!({"cmd": "list-personal"}));
    before.traffic = Traffic::default();
    phone.line.traffic = Traffic::default();
    let mut personal_before = Value::Null;

    for index in 0..creates {
        add_at_bottom(&mux, &app, &format!("burst-{index}"));
        let marker = format!("burst-marker-{index}-end");
        settle(&mux, &marker);
        let events = phone.line.events_until(&marker);
        phone.take(&mux, &events);
        let events = before.events_until(&marker);
        if events.iter().any(is_coarse) {
            personal_before = before.command(&mux, json!({"cmd": "list-personal"}))["data"].clone();
            before.resource(&mux, "sidebar_layout.get");
            before.resource(&mux, "sidebar.get");
        }
    }

    let (held, fresh) = phone.held_and_fresh_document(&mux);
    assert_eq!(held, fresh, "the document held is not the Mac's after the burst");
    let fresh_personal = before.command(&mux, json!({"cmd": "list-personal"}))["data"].clone();
    let mut held_personal = phone.personal.clone();
    held_personal.as_object_mut().unwrap().remove("registry_id");
    assert_eq!(held_personal, fresh_personal, "the personal state held is not the Mac's");
    assert_eq!(personal_before, fresh_personal);

    let now = &phone.line.traffic;
    let was = &before.traffic;
    let mut lines = vec![format!(
        "SIDEBAR-BURST base {base} workspaces, {creates} creates, one arrangement read per create"
    )];
    for (arm, traffic) in [("before", was), ("after", now)] {
        for (name, (count, wire, text)) in &traffic.by_name {
            if name.starts_with("event:") && name != "event:sidebar-doc-changed" {
                continue;
            }
            lines.push(format!(
                "SIDEBAR-BURST {arm} {name}: {count} replies, {wire} bytes wire, {text} bytes text"
            ));
        }
    }
    let arrangement = |traffic: &Traffic| {
        ["list-personal", "sidebar.get", "sidebar_layout.get", "event:sidebar-doc-changed"]
            .iter()
            .map(|name| traffic.wire(name))
            .sum::<usize>()
    };
    lines.push(format!(
        "SIDEBAR-BURST arrangement bytes on the wire: before {}, after {} (document alone: before {}, after {}); personal unchanged {} of {}",
        arrangement(was),
        arrangement(now),
        was.wire("sidebar.get") + was.wire("sidebar_layout.get"),
        now.wire("sidebar.get") + now.wire("sidebar_layout.get") + now.wire("event:sidebar-doc-changed"),
        phone.personal_unchanged,
        now.replies("list-personal"),
    ));
    for line in &lines {
        println!("{line}");
    }
    if let Ok(dir) = std::env::var("FAST_CHECKS_OUT") {
        let _ = std::fs::write(
            std::path::Path::new(&dir).join("sidebar-burst.txt"),
            lines.join("\n") + "\n",
        );
    }

    assert_eq!(phone.document_rereads, 0, "the document was read whole again during the burst");
    assert_eq!(now.replies("sidebar_layout.get"), 0);
    let batches = now.replies("event:sidebar-doc-changed");
    assert!((creates..=2 * creates).contains(&batches), "{batches} batches for {creates} creates");
    // A create's rows: its own item where it is made and again where it is placed (under 700
    // bytes each), and at most a neighbour's.
    let document = now.wire("event:sidebar-doc-changed");
    assert!(
        document <= creates * 2_000,
        "the document's rows took {document} bytes for {creates} creates"
    );
    // The whole document crossed the link again for each create before.
    assert!(was.replies("sidebar.get") >= creates);
    assert!(
        document * 3 <= was.wire("sidebar.get"),
        "the rows ({document} bytes) are not a third of the whole replies ({} bytes)",
        was.wire("sidebar.get")
    );
    mux.shutdown();
}

/// A batch that did not arrive: the next one does not follow the revision held, the mirror asks for
/// the document, and one whole read brings it to the Mac's.
#[test]
fn a_missed_batch_is_one_whole_read_and_the_document_is_the_macs_again() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut phone = FollowingPhone::start(&mux, false);

    add_at_bottom(&mux, &app, "lost");
    settle(&mux, "gap-marker-1");
    let lost = phone.line.events_until("gap-marker-1");
    assert!(lost.iter().any(|event| event["event"] == "sidebar-doc-changed"), "{lost:?}");
    // Dropped: the phone never applies it.

    add_at_bottom(&mux, &app, "after");
    settle(&mux, "gap-marker-2");
    let events = phone.line.events_until("gap-marker-2");
    let batch = events
        .iter()
        .find(|event| event["event"] == "sidebar-doc-changed")
        .unwrap_or_else(|| panic!("no batch: {events:?}"));
    let held = phone.mirror.confirmed().revision.to_string();
    assert_ne!(batch["previous_revision"], json!(held), "the batch follows the revision held");
    phone.take(&mux, &events);
    assert_eq!(phone.document_rereads, 1, "a gap is one whole read");
    let (held, fresh) = phone.held_and_fresh_document(&mux);
    assert_eq!(held, fresh, "the whole read did not bring the document to the Mac's");

    // From there the rows apply in place again.
    add_at_bottom(&mux, &app, "next");
    settle(&mux, "gap-marker-3");
    let events = phone.line.events_until("gap-marker-3");
    phone.take(&mux, &events);
    assert_eq!(phone.document_rereads, 1);
    let (held, fresh) = phone.held_and_fresh_document(&mux);
    assert_eq!(held, fresh);
    mux.shutdown();
}

/// A remote device's batches leave out an incognito workspace's item, as its `sidebar.get` does:
/// what it holds is what a fresh read on its own line answers, and names nothing hidden.
#[test]
fn a_remote_devices_changed_rows_leave_out_an_incognito_workspace() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut phone = FollowingPhone::start(&mux, true);

    let private = create(&mux, &app, "private-space", true);
    let normal = add_at_bottom(&mux, &app, "normal-space");
    settle(&mux, "incognito-marker");
    let events = phone.line.events_until("incognito-marker");
    for event in &events {
        assert!(
            !event.to_string().contains(&private),
            "an incognito workspace reached the phone: {event}"
        );
    }
    assert!(
        events.iter().any(|event| event["event"] == "sidebar-doc-changed"),
        "no rows reached the phone: {events:?}"
    );
    phone.take(&mux, &events);
    let (held, fresh) = phone.held_and_fresh_document(&mux);
    assert!(!held.to_string().contains(&private), "the phone holds an incognito item: {held}");
    assert!(
        fresh.to_string().contains(&normal),
        "the phone's own read has no normal item: {fresh}"
    );
    assert_eq!(
        held, fresh,
        "the phone's document is not what its own read answers; its events: {events:?}"
    );
    mux.shutdown();
}

/// After a batch that held an incognito workspace's row, a remote device still gets the rows of
/// the workspaces it sees, on the same subscription.
#[test]
fn a_remote_device_gets_later_rows_after_an_incognito_workspaces_batch() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut phone = FollowingPhone::start(&mux, true);

    let private = create(&mux, &app, "private-space", true);
    settle(&mux, "private-marker");
    let events = phone.line.events_until("private-marker");
    assert!(
        events.iter().all(|event| event["event"] != "sidebar-doc-changed"),
        "rows of a change the phone may not see: {events:?}"
    );
    phone.take(&mux, &events);

    for name in ["second", "third"] {
        let normal = add_at_bottom(&mux, &app, name);
        let marker = format!("{name}-marker");
        settle(&mux, &marker);
        let events = phone.line.events_until(&marker);
        assert!(
            events
                .iter()
                .map(Value::to_string)
                .all(|event| { !event.contains(&private) && !event.contains("private-space") }),
            "an incognito workspace reached the phone: {events:?}"
        );
        phone.take(&mux, &events);
        assert_eq!(phone.document_rereads, 0, "the rows of {name} did not follow: {events:?}");
        let (held, fresh) = phone.held_and_fresh_document(&mux);
        assert!(fresh.to_string().contains(&normal), "no {name} in the phone's own read: {fresh}");
        assert_eq!(held, fresh, "the phone misses the rows of {name}; its events: {events:?}");
    }
    mux.shutdown();
}

/// Rows read while an incognito workspace was open and sent after it closed still leave it out:
/// its item's change and its item's removal.
#[test]
fn a_closed_incognito_workspaces_rows_are_left_out() {
    let mux = test_mux();
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    let private = create(&mux, &app, "private-space", true);
    let document = Line::subscribed(&mux, &[], false).resource(&mux, "sidebar.get");
    let mut read = Mirror::new();
    read.load(document["result"].to_string().as_bytes());
    let items: Vec<Value> = read.confirmed().items_unordered().map(|item| json!(item)).collect();
    let id_of = |workspace: &str| {
        let item = items.iter().find(|item| item.to_string().contains(workspace));
        let item = item.unwrap_or_else(|| panic!("no item of {workspace}: {document}"));
        item["id"].as_str().unwrap().to_string()
    };
    let (kept, left_out) = (id_of(&normal), id_of(&private));
    let closed = v2(&mux, &app, "workspace.close", json!({"workspace": private}), "close");
    assert_eq!(closed["ok"], true, "{closed}");

    let phone = Line::subscribed(&mux, &[], true);
    let mut filter = crate::server::incognito_remote::EventFilter::start(&mux, phone.conn.0);
    let upsert = |id: &str| {
        let item = items.iter().find(|item| item["id"] == id).unwrap();
        json!({"kind": "state_upsert", "resource": "sidebar_item", "id": id, "value": item})
    };
    let delete = |id: &str| json!({"kind": "state_delete", "resource": "sidebar_item", "id": id});
    let mut batch = json!({"event": "sidebar-doc-changed", "previous_revision": "1",
        "revision": "2", "changes": [upsert(&left_out), upsert(&kept), delete(&left_out)]});
    assert!(matches!(filter.judge_rows(&mux, phone.conn.0, &mut batch), Judged::Send));
    assert_eq!(batch["changes"], json!([upsert(&kept)]));
    let mut hidden_only = json!({"event": "sidebar-doc-changed", "previous_revision": "2",
        "revision": "3", "changes": [delete(&left_out)]});
    let judged = filter.judge_rows(&mux, phone.conn.0, &mut hidden_only);
    assert!(matches!(judged, Judged::Nothing), "{hidden_only}");
    mux.shutdown();
}

/// While the daemon cannot read which workspaces to keep from a remote device it sends it no row,
/// and the rows of that time come with the next change: none is lost, and the client is not told
/// a revision whose rows it did not get.
#[test]
fn rows_that_could_not_be_judged_come_with_the_next_change() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let phone = Line::subscribed(&mux, &[], true);
    let mut filter = crate::server::incognito_remote::EventFilter::start(&mux, phone.conn.0);
    let mut follower = SidebarDocFollower::start(&mux);
    let mut next = || follower.changed(&mux, |rows| filter.judge_rows(&mux, phone.conn.0, rows));

    let before = create(&mux, &app, "before", false);
    let told = next().unwrap();
    assert!(told.to_string().contains(&before), "{told}");
    fail_ephemeral_reads_for_test(&mux, true);
    let unread = create(&mux, &app, "unread", false);
    assert_eq!(next(), None);
    assert!(failed_ephemeral_reads_for_test(&mux) > 0);
    fail_ephemeral_reads_for_test(&mux, false);

    let after = create(&mux, &app, "after", false);
    let batch = next().unwrap();
    assert_eq!(batch["previous_revision"], told["revision"], "{batch}");
    for workspace in [&unread, &after] {
        assert!(batch.to_string().contains(workspace), "no row of {workspace}: {batch}");
    }
    assert_eq!(next(), None);
    mux.shutdown();
}

/// `list-personal {known}` answers `unchanged` for this registry's revision, and the whole reply
/// for an older revision, another registry or no `known`.
#[test]
fn list_personal_answers_unchanged_only_for_the_revision_held() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut line = Line::subscribed(&mux, &[], true);
    let whole = line.command(&mux, json!({"cmd": "list-personal"}));
    assert!(whole["data"].get("registry_id").is_none(), "a request without `known`: {whole}");
    let revision = whole["data"]["personal_revision"].as_u64().unwrap();
    let registry = mux.registry_identity().0;

    let known = json!({"registry_id": registry, "personal_revision": revision});
    let reply = line.command(&mux, json!({"cmd": "list-personal", "known": known.clone()}));
    assert_eq!(
        reply["data"],
        json!({"unchanged": true, "registry_id": registry, "personal_revision": revision}),
        "{reply}"
    );
    assert!(reply.to_string().len() < 200, "{reply}");

    for other in [
        json!({"registry_id": "another-registry", "personal_revision": revision}),
        json!({"registry_id": registry}),
        json!({"personal_revision": revision}),
        json!({}),
    ] {
        let mut reply = line.command(&mux, json!({"cmd": "list-personal", "known": other.clone()}));
        // A whole reply to a request with `known` names its registry: what the client sends next.
        let named = reply["data"].as_object_mut().unwrap().remove("registry_id");
        assert_eq!(named, Some(json!(registry)), "known {other}");
        assert_eq!(reply["data"], whole["data"], "known {other} was not answered whole");
    }

    create(&mux, &app, "second", false);
    let reply = line.command(&mux, json!({"cmd": "list-personal", "known": known}));
    assert!(reply["data"].get("unchanged").is_none(), "{reply}");
    assert!(reply["data"]["personal_revision"].as_u64().unwrap() > revision, "{reply}");
    mux.shutdown();
}

#[test]
fn identify_lists_the_sidebar_delta_and_known_personal_capabilities() {
    let mux = test_mux();
    let identity = handle_command(
        &mux,
        mux.local_test_client(0),
        Command::Identify { machine_metadata: false, revisions: false, restore_progress: false },
        &test_writer(),
    )
    .unwrap();
    let capabilities = identity["capabilities"].as_array().cloned().unwrap_or_default();
    for capability in [SIDEBAR_DOC_DELTAS_CAPABILITY, LIST_PERSONAL_KNOWN_CAPABILITY] {
        assert!(
            capabilities.iter().any(|listed| listed == capability),
            "identify does not list {capability}: {capabilities:?}"
        );
    }
}

/// The personal rows' change sets on `personal-changed` (`personal-deltas-v1`), with this
/// module's lines and phones.
#[path = "personal_deltas.rs"]
mod personal_deltas;
