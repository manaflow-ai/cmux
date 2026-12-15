//! A phone read `list-personal` whole after every workspace its Mac added: on a Mac with 1,204
//! workspaces, 100 workspaces added at the bottom were 100 replies and 3.48 MB on the wire
//! (2026-12-14), `list-personal {known}` or not, because each add changes the personal state.
//!
//! A subscriber that says `personal-deltas-v1` gets `personal-changed` with the revision it starts
//! from and the workspace rows' change set (server/personal_follow.rs). The phone here is the
//! app's rule (`cmux_mobile_workspaces_list::personal_follow`): apply when the event starts from
//! the revision held, ignore one at or below it, read `list-personal` for any other.
//!
//! `CMUX_PERSONAL_BURST_BASE` (default 60) and `CMUX_PERSONAL_BURST_CREATES` (default 100) size
//! the burst test; it prints PERSONAL-BURST lines and writes them to
//! `$FAST_CHECKS_OUT/personal-burst.txt` when that is set:
//!
//! CMUX_PERSONAL_BURST_BASE=1204 cargo test -p cmux-tui-core --release --lib -- personal_deltas --nocapture

use super::*;
use crate::server::cmd_subscribe::PERSONAL_DELTAS_CAPABILITY;
use cmux_layout_reducer::{personal_pins, personal_rows};

/// A phone that follows the personal rows by their change sets.
struct PersonalPhone {
    line: Line,
    /// The `list-personal` data held.
    held: Value,
    /// Whole `list-personal` replies read after the first.
    whole_reads: usize,
    /// Change sets applied in place.
    applied: usize,
}

impl PersonalPhone {
    fn start(mux: &Arc<Mux>, remote: bool) -> Self {
        let line = Line::subscribed(
            mux,
            &[
                PERSONAL_DELTAS_CAPABILITY,
                SIDEBAR_DOC_DELTAS_CAPABILITY,
                TREE_SELECTION_DELTAS_CAPABILITY,
            ],
            remote,
        );
        let mut phone = Self { line, held: Value::Null, whole_reads: 0, applied: 0 };
        phone.read(mux);
        phone.whole_reads = 0;
        phone.line.traffic = Traffic::default();
        phone
    }

    fn revision(&self) -> u64 {
        self.held["personal_revision"].as_u64().expect("a revision held")
    }

    fn read(&mut self, mux: &Arc<Mux>) {
        let known = json!({"registry_id": self.held.get("registry_id"),
                           "personal_revision": self.held.get("personal_revision")});
        let reply = self.line.command(mux, json!({"cmd": "list-personal", "known": known}));
        assert_eq!(reply["ok"], true, "{reply}");
        if reply["data"]["unchanged"] != true {
            self.held = reply["data"].clone();
            self.whole_reads += 1;
        }
    }

    /// Takes `events` as the app does.
    fn take(&mut self, mux: &Arc<Mux>, events: &[Value]) {
        for event in events.iter().filter(|event| event["event"] == "personal-changed") {
            let revision = event["personal_revision"].as_u64().expect("a revision");
            if revision <= self.revision() {
                continue;
            }
            let next = (event["previous_revision"].as_u64() == Some(self.revision()))
                .then(|| event.get("workspaces"))
                .flatten()
                .and_then(|changes| {
                    personal_rows::apply(self.held["workspaces"].as_array()?, changes)
                })
                // The pins' change set, when the event has one, goes in with the rows' or the
                // reply is read.
                .and_then(|rows| {
                    let pins = match event.get("pins") {
                        None => None,
                        Some(changes) => {
                            Some(personal_pins::apply(self.held["pins"].as_array()?, changes)?)
                        }
                    };
                    Some((rows, pins))
                });
            match next {
                Some((rows, pins)) => {
                    self.held["workspaces"] = Value::Array(rows);
                    if let Some(pins) = pins {
                        self.held["pins"] = Value::Array(pins);
                    }
                    self.held["personal_revision"] = json!(revision);
                    self.applied += 1;
                }
                None => self.read(mux),
            }
        }
    }

    /// What is held and what a fresh `list-personal` answers on this line, without the registry
    /// a reply to `known` names.
    fn held_and_fresh(&mut self, mux: &Arc<Mux>) -> (Value, Value) {
        let fresh = self.line.command(mux, json!({"cmd": "list-personal"}))["data"].clone();
        let mut held = self.held.clone();
        held.as_object_mut().unwrap().remove("registry_id");
        (held, fresh)
    }
}

fn personal_events(events: &[Value]) -> Vec<&Value> {
    events.iter().filter(|event| event["event"] == "personal-changed").collect()
}

/// One workspace added at the bottom: `personal-changed` starts from the revision the phone holds
/// and places one row after the last; the phone reads nothing. A subscriber that did not ask gets
/// the event as it was.
#[test]
fn one_add_arrives_as_its_row_placed_after_the_last() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut phone = PersonalPhone::start(&mux, false);
    let mut other = Line::subscribed(&mux, &[], false);
    let before = phone.revision();
    let rows_before = phone.held["workspaces"].as_array().unwrap().clone();

    add_at_bottom(&mux, &app, "second");
    settle(&mux, "personal-one-marker");
    let events = phone.line.events_until("personal-one-marker");
    let personal = personal_events(&events);
    assert!(!personal.is_empty(), "an add sent no personal-changed: {events:?}");
    let first = personal[0];
    println!("PERSONAL-ONE-ADD {} bytes: {first}", first.to_string().len() + 1);
    assert_eq!(first["previous_revision"], json!(before), "{first}");
    assert!(first["personal_revision"].as_u64().unwrap() > before, "{first}");
    let changes = &first["workspaces"];
    assert_eq!(changes["removed"], json!([]), "{first}");
    let placed = changes["placed"].as_array().cloned().unwrap_or_default();
    assert_eq!(placed.len(), 1, "one add placed {} rows: {first}", placed.len());
    let last = rows_before.last().expect("a row held");
    assert_eq!(
        placed[0]["after"],
        json!({"session_id": last["session_id"], "workspace_key": last["workspace_key"]}),
        "the row is not placed after the last: {first}"
    );
    assert!(placed[0]["row"].get("index").is_none(), "the row carries its index: {first}");
    assert_eq!(changes["count"], json!(rows_before.len() + 1), "{first}");

    phone.take(&mux, &events);
    assert_eq!(phone.whole_reads, 0, "list-personal was read whole");
    assert_eq!(phone.line.traffic.replies("list-personal"), 0);
    assert!(phone.applied >= 1);
    let (held, fresh) = phone.held_and_fresh(&mux);
    assert_eq!(held, fresh, "the change set did not bring the reply to the Mac's");

    let other_events = other.events_until("personal-one-marker");
    let plain = personal_events(&other_events);
    assert!(!plain.is_empty(), "{other_events:?}");
    for event in plain {
        let parts: Vec<&String> = event.as_object().unwrap().keys().collect();
        assert_eq!(
            parts,
            ["event", "personal_revision"],
            "a subscriber that did not ask got more: {event}"
        );
    }
    mux.shutdown();
}

/// Adds, a move to the top and a close, one after another: each event starts from the revision
/// the one before it said, and the phone ends with what a fresh read answers without one whole
/// read.
#[test]
fn adds_a_move_and_a_close_chain_by_revision_and_end_at_a_fresh_read() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut phone = PersonalPhone::start(&mux, false);
    let mut actor = Line::subscribed(&mux, &[], false);
    let mut said = phone.revision();
    let mut chained = 0;
    let mut step = |mux: &Arc<Mux>, phone: &mut PersonalPhone, marker: &str| {
        settle(mux, marker);
        let events = phone.line.events_until(marker);
        for event in personal_events(&events) {
            assert_eq!(
                event["previous_revision"],
                json!(said),
                "the event does not start from the revision the last one said: {event}"
            );
            said = event["personal_revision"].as_u64().unwrap();
            chained += 1;
        }
        phone.take(mux, &events);
        let (held, fresh) = phone.held_and_fresh(mux);
        assert_eq!(held, fresh, "after {marker}");
    };

    add_at_bottom(&mux, &app, "second");
    step(&mux, &mut phone, "chain-marker-1");
    let third = add_at_bottom(&mux, &app, "third");
    step(&mux, &mut phone, "chain-marker-2");

    // The third workspace to the top of its machine's section.
    let registry = mux.registry_identity().0;
    let moved = v2(
        &mux,
        &app,
        "sidebar.move",
        json!({"items": [format!("itm_w_{registry}_{third}")],
               "to": {"section": format!("sec_m_{registry}"), "index": 0}}),
        "move-third-up",
    );
    assert_eq!(moved["ok"], true, "{moved}");
    step(&mux, &mut phone, "chain-marker-3");

    // (The third is the first row now; a workspace is closed by its key.)
    let key = phone.held["workspaces"][0]["workspace_key"].clone();
    let closed = actor.command(&mux, json!({"cmd": "close-workspace", "key": key}));
    assert_eq!(closed["ok"], true, "{closed}");
    step(&mux, &mut phone, "chain-marker-4");

    assert!(chained >= 2, "{chained} personal-changed events for two adds, a move and a close");
    assert_eq!(phone.whole_reads, 0, "list-personal was read whole");
    assert!(phone.applied >= 2);
    mux.shutdown();
}

/// An event that did not arrive: the next one starts from a revision the phone does not hold, so
/// it reads `list-personal` once and the ones after apply in place again.
#[test]
fn a_missed_event_is_one_whole_read() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut phone = PersonalPhone::start(&mux, false);

    add_at_bottom(&mux, &app, "lost");
    settle(&mux, "personal-gap-1");
    let lost = phone.line.events_until("personal-gap-1");
    assert!(!personal_events(&lost).is_empty(), "{lost:?}");
    // Dropped: the phone never applies it.

    add_at_bottom(&mux, &app, "after");
    settle(&mux, "personal-gap-2");
    let events = phone.line.events_until("personal-gap-2");
    let next = personal_events(&events)[0];
    assert_ne!(next["previous_revision"], json!(phone.revision()), "{next}");
    phone.take(&mux, &events);
    assert_eq!(phone.whole_reads, 1, "a gap is one whole read");
    let (held, fresh) = phone.held_and_fresh(&mux);
    assert_eq!(held, fresh);

    add_at_bottom(&mux, &app, "next");
    settle(&mux, "personal-gap-3");
    let events = phone.line.events_until("personal-gap-3");
    phone.take(&mux, &events);
    assert_eq!(phone.whole_reads, 1, "the event after the read did not apply in place");
    let (held, fresh) = phone.held_and_fresh(&mux);
    assert_eq!(held, fresh);
    mux.shutdown();
}

/// A change that is not one of the workspace rows' order (a profile made): the event says the
/// revision it starts from and carries no change set, and the phone reads `list-personal`.
#[test]
fn a_change_of_another_table_carries_no_change_set() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut phone = PersonalPhone::start(&mux, false);
    let mut actor = Line::subscribed(&mux, &[], false);
    let before = phone.revision();

    let made = actor
        .command(&mux, json!({"cmd": "create-profile", "profile": "prof_work", "name": "Work"}));
    assert_eq!(made["ok"], true, "{made}");
    settle(&mux, "personal-profile-marker");
    let events = phone.line.events_until("personal-profile-marker");
    let personal = personal_events(&events);
    assert!(!personal.is_empty(), "a new profile sent no personal-changed: {events:?}");
    assert_eq!(personal[0]["previous_revision"], json!(before), "{}", personal[0]);
    assert!(personal[0].get("workspaces").is_none(), "{}", personal[0]);
    phone.take(&mux, &events);
    assert_eq!(phone.whole_reads, 1, "the profile change is one whole read");
    let (held, fresh) = phone.held_and_fresh(&mux);
    assert_eq!(held, fresh);
    assert!(held["profiles"].to_string().contains("prof_work"), "{held}");

    // The rows apply in place again from the reply read.
    add_at_bottom(&mux, &app, "second");
    settle(&mux, "personal-profile-marker-2");
    let events = phone.line.events_until("personal-profile-marker-2");
    phone.take(&mux, &events);
    assert_eq!(phone.whole_reads, 1);
    let (held, fresh) = phone.held_and_fresh(&mux);
    assert_eq!(held, fresh);
    mux.shutdown();
}

/// A remote device is told nothing of an incognito workspace, as its `list-personal` tells it
/// nothing: no event names anything hidden, and what it holds is what its own read answers. Its
/// rows after the hidden one keep the places they have on the Mac (`index` 1, 2 with no 0), which
/// a change set cannot say: those events carry none, and the phone reads the reply.
#[test]
fn a_remote_devices_change_set_leaves_out_an_incognito_workspace() {
    let mux = test_mux();
    let app = app(&mux);
    create(&mux, &app, "first", false);
    let mut phone = PersonalPhone::start(&mux, true);

    let private = create(&mux, &app, "private-space", true);
    add_at_bottom(&mux, &app, "normal-space");
    settle(&mux, "personal-incognito-marker");
    let events = phone.line.events_until("personal-incognito-marker");
    for event in &events {
        assert!(
            !event.to_string().contains(&private),
            "an incognito workspace reached the phone: {event}"
        );
    }
    assert!(!personal_events(&events).is_empty(), "{events:?}");
    phone.take(&mux, &events);
    let (held, fresh) = phone.held_and_fresh(&mux);
    assert_eq!(held, fresh, "the phone's rows are not what its own read answers: {events:?}");
    assert!(!held.to_string().contains(&private), "{held}");
    let places: Vec<u64> = fresh["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["index"].as_u64().unwrap())
        .collect();
    if places.iter().copied().ne(0..places.len() as u64) {
        assert_eq!(phone.applied, 0, "a change set was applied to rows not numbered by place");
        assert!(phone.whole_reads >= 1);
    }
    mux.shutdown();
}

/// 100 workspaces added at the bottom: a phone that follows the rows reads `list-personal` never
/// again, and its events are a fraction of the whole replies a phone without them takes (with
/// `known` or not: each add changes the personal state).
#[test]
fn a_burst_of_adds_costs_a_following_phone_the_added_rows_not_the_whole_replies() {
    let base = sized("CMUX_PERSONAL_BURST_BASE", 60);
    let creates = sized("CMUX_PERSONAL_BURST_CREATES", 100);
    let mux = test_mux();
    let app = app(&mux);
    for index in 0..base {
        create(&mux, &app, &format!("base-{index}"), false);
    }
    let mut phone = PersonalPhone::start(&mux, true);
    // The phone before: `list-personal` with what it holds, once for each add's coarse events.
    let mut before = FollowingPhone::start(&mux, true);
    before.line.traffic = Traffic::default();

    for index in 0..creates {
        add_at_bottom(&mux, &app, &format!("burst-{index}"));
        let marker = format!("personal-burst-{index}-end");
        settle(&mux, &marker);
        let events = phone.line.events_until(&marker);
        phone.take(&mux, &events);
        let events = before.line.events_until(&marker);
        before.take(&mux, &events);
    }

    let now = &phone.line.traffic;
    let was = &before.line.traffic;
    let events = now.wire("event:personal-changed");
    let lines = [
        format!("PERSONAL-BURST base {base} workspaces, {creates} adds at the bottom"),
        format!(
            "PERSONAL-BURST before list-personal: {} replies ({} unchanged), {} bytes wire",
            was.replies("list-personal"),
            before.personal_unchanged,
            was.wire("list-personal")
        ),
        format!(
            "PERSONAL-BURST after list-personal: {} replies, {} bytes wire",
            now.replies("list-personal"),
            now.wire("list-personal")
        ),
        format!(
            "PERSONAL-BURST after personal-changed: {} events, {} bytes wire, {} applied in place, {} whole reads",
            now.replies("event:personal-changed"),
            events,
            phone.applied,
            phone.whole_reads
        ),
        format!(
            "PERSONAL-BURST after sidebar-doc-changed: {} events, {} bytes wire",
            now.replies("event:sidebar-doc-changed"),
            now.wire("event:sidebar-doc-changed")
        ),
        format!(
            "PERSONAL-BURST personal bytes on the wire: before {}, after {}; arrangement after (personal and document rows): {}",
            was.wire("list-personal"),
            now.wire("list-personal") + events,
            now.wire("list-personal") + events + now.wire("event:sidebar-doc-changed")
        ),
    ];
    for line in &lines {
        println!("{line}");
    }
    if let Ok(dir) = std::env::var("FAST_CHECKS_OUT") {
        let _ = std::fs::write(
            std::path::Path::new(&dir).join("personal-burst.txt"),
            lines.join("\n") + "\n",
        );
    }

    assert_eq!(phone.whole_reads, 0, "list-personal was read whole during the burst");
    assert_eq!(now.replies("list-personal"), 0);
    assert!(phone.applied >= creates, "{} change sets for {creates} adds", phone.applied);
    // One add: its row after the last one, under 1,000 bytes with the event around it.
    assert!(events <= creates * 1_000, "the events took {events} bytes for {creates} adds");
    // The whole reply crossed the link again for each add before.
    assert!(was.replies("list-personal") >= creates);
    assert!(
        events * 5 <= was.wire("list-personal"),
        "the events ({events} bytes) are not a fifth of the whole replies ({} bytes)",
        was.wire("list-personal")
    );
    // Last, so the read it takes is not counted above.
    let (held, fresh) = phone.held_and_fresh(&mux);
    assert_eq!(held, fresh, "the rows held are not the Mac's after the burst");
    mux.shutdown();
}

/// The Mac app's add: it pins the new workspace to its window's room (`pin-workspace` on the
/// daemon's own session, `WorkspaceSpawn`), creates it and places it at the bottom, so the `pins`
/// of the reply change with every workspace it adds, not its rows alone. On a pair that was a
/// whole `list-personal` read for most adds (31 and 30 of them for two bursts of 50, 1.74 and
/// 1.89 MB, 2026-12-14): a pin's change carried no change set. Two bursts here: no whole read,
/// and the reply held is the Mac's, pins and rows.
#[test]
fn adds_the_mac_app_pins_to_its_room_cost_a_following_phone_no_whole_read() {
    let base = sized("CMUX_PERSONAL_BURST_BASE", 60);
    let creates = sized("CMUX_PERSONAL_PINNED_CREATES", 50);
    let mux = test_mux();
    let app = app(&mux);
    for index in 0..base {
        create(&mux, &app, &format!("base-{index}"), false);
    }
    let mut actor = Line::subscribed(&mux, &[], false);
    let made = actor
        .command(&mux, json!({"cmd": "create-profile", "profile": "prof_work", "name": "Work"}));
    assert_eq!(made["ok"], true, "{made}");
    let registry = mux.registry_identity().0;
    let mut phone = PersonalPhone::start(&mux, true);
    let pins_before = phone.held["pins"].as_array().map_or(0, Vec::len);

    let mut with_pins = 0;
    for burst in 0..2 {
        for index in 0..creates {
            let name = format!("pinned-{burst}-{index}");
            let workspace = create(&mux, &app, &name, false);
            let pinned = actor.command(
                &mux,
                json!({"cmd": "pin-workspace", "session_id": registry,
                       "workspace_key": workspace, "profile": "prof_work"}),
            );
            assert_eq!(pinned["ok"], true, "{pinned}");
            let moved = v2(
                &mux,
                &app,
                "sidebar.move",
                json!({"items": [format!("itm_w_{registry}_{workspace}")],
                       "to": {"section": format!("sec_m_{registry}")}}),
                &format!("place-{name}"),
            );
            assert_eq!(moved["ok"], true, "{moved}");
            let marker = format!("personal-pinned-{burst}-{index}-end");
            settle(&mux, &marker);
            let events = phone.line.events_until(&marker);
            for event in personal_events(&events) {
                assert!(
                    event.get("workspaces").is_some(),
                    "an add with its pin carried no change set: {event}"
                );
                with_pins += usize::from(event.get("pins").is_some());
            }
            phone.take(&mux, &events);
        }
    }

    let now = &phone.line.traffic;
    println!(
        "PERSONAL-PINNED base {base} workspaces, 2 bursts of {creates} adds each pinned to a room: \
         {} whole reads, {} list-personal replies, {} personal-changed events ({} with pins), \
         {} bytes wire, {} applied in place",
        phone.whole_reads,
        now.replies("list-personal"),
        now.replies("event:personal-changed"),
        with_pins,
        now.wire("event:personal-changed"),
        phone.applied
    );
    // Everything the Mac sent down the phone's line for the adds, by request and event: the
    // bytes an add costs, not its whole reads alone.
    let adds = 2 * creates;
    let total: usize = now.by_name.values().map(|entry| entry.1).sum();
    for (name, (count, wire, _)) in &now.by_name {
        println!(
            "PERSONAL-PINNED-BYTES {name}: {count} lines, {wire} bytes wire, {} per add",
            wire / adds
        );
    }
    println!(
        "PERSONAL-PINNED-BYTES all: {total} bytes wire for {adds} adds, {} per add (personal-changed {} per add)",
        total / adds,
        now.wire("event:personal-changed") / adds
    );
    assert!(
        now.wire("event:personal-changed") <= adds * 2048,
        "personal-changed took {} bytes for {adds} adds",
        now.wire("event:personal-changed")
    );
    assert!(total <= adds * 16 * 1024, "the phone's line took {total} bytes for {adds} adds");
    assert_eq!(phone.whole_reads, 0, "list-personal was read whole for a pinned add");
    assert_eq!(now.replies("list-personal"), 0);
    assert!(with_pins >= 1, "no event carried the pins' change set");
    assert_eq!(
        phone.held["pins"].as_array().map_or(0, Vec::len),
        pins_before + 2 * creates,
        "the pins held: {}",
        phone.held["pins"]
    );
    // Last, so the read it takes is not counted above.
    let (held, fresh) = phone.held_and_fresh(&mux);
    assert_eq!(held, fresh, "the reply held is not the Mac's after the pinned adds");
    mux.shutdown();
}

#[test]
fn identify_lists_the_personal_deltas_capability() {
    let mux = test_mux();
    let identity = handle_command(
        &mux,
        mux.local_test_client(0),
        Command::Identify { machine_metadata: false, revisions: false, restore_progress: false },
        &test_writer(),
    )
    .unwrap();
    let capabilities = identity["capabilities"].as_array().cloned().unwrap_or_default();
    assert!(
        capabilities.iter().any(|listed| listed == PERSONAL_DELTAS_CAPABILITY),
        "identify does not list {PERSONAL_DELTAS_CAPABILITY}: {capabilities:?}"
    );
}
