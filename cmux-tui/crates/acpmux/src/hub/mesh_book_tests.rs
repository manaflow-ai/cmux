use super::*;
use crate::config::{Config, StoreMode};
use crate::mesh::{BookAsleep, BookDaemon, Heartbeat, SessionRow};

fn hub() -> Arc<Hub> {
    let mut config: Config = serde_json::from_value(json!({})).expect("config");
    config.store.mode = StoreMode::Memory;
    let store =
        crate::store::open(&config.store, std::path::Path::new("/nonexistent")).expect("store");
    Hub::new(config, store)
}

fn daemon(id: &str, host: &str, user: &str) -> BookDaemon {
    BookDaemon {
        daemon_id: id.into(),
        host: host.into(),
        user: user.into(),
        last_seen_at: 5,
        ..Default::default()
    }
}

fn session(id: &str, name: &str, host: &str, daemon: &str, state: &str) -> BookSession {
    BookSession {
        name: name.into(),
        session_id: id.into(),
        host: host.into(),
        daemon_id: daemon.into(),
        harness: "claude".into(),
        state: state.into(),
        stuck_reason: None,
        last_seen_at: 5,
        ..Default::default()
    }
}

const B_ID: &str = "0198f2a4-0000-7000-8000-00000000000b";

fn book() -> AddressBook {
    AddressBook {
        asleep: None,
        daemons: vec![
            daemon("d-a", "machine-a", "person-1"),
            daemon("d-b", "machine-b", "person-1"),
            daemon("d-t", "teammate-box", "person-2"),
            daemon("d-s", "ssh-box", "person-1"),
        ],
        sessions: vec![
            session("0198f2a4-0000-7000-8000-00000000000a", "here", "machine-a", "d-a", "ready"),
            session(B_ID, "fix-login", "machine-b", "d-b", "running"),
            session(
                "0198f2a4-0000-7000-8000-00000000000c",
                "theirs",
                "teammate-box",
                "d-t",
                "ready",
            ),
            session("0198f2a4-0000-7000-8000-00000000000d", "linked", "ssh-box", "d-s", "ready"),
        ],
    }
}

/// Only the same person's other machines are listed: never this daemon, a teammate's machine,
/// or a host an ssh peer already lists.
#[test]
fn only_the_same_persons_other_hub_machines_are_listed() {
    let (hosts, sessions) = mine(book(), "person-1", Some("d-a"), &|host| host == "ssh-box");
    assert_eq!(hosts.keys().collect::<Vec<_>>(), ["machine-b"]);
    assert_eq!(sessions.len(), 1);
    assert_eq!(sessions[0].session_id, B_ID);
    let (hosts, _) = mine(book(), "", Some("d-a"), &|_| false);
    assert!(hosts.is_empty(), "no person known lists nothing");
}

/// A hub machine's chat is in the list, `resolve` and `peers` as an ssh peer's is, marked
/// `via: "hub"`; it stays out of the ssh rows, so a read of it is still the hub's to route.
#[tokio::test]
async fn a_hub_machines_chat_is_listed_resolved_and_its_machine_is_a_peer() {
    let hub = hub();
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));

    let all = hub.all_session_summaries();
    let row = all.iter().find(|s| s["sessionId"] == B_ID).expect("listed");
    assert_eq!(row["name"], "machine-b/fix-login");
    assert_eq!(row["peer"], "machine-b");
    assert_eq!(row["via"], "hub");
    assert_eq!(row["qualifiedSessionId"], format!("machine-b/{B_ID}"));
    assert!(all.iter().all(|s| s["name"] != "teammate-box/theirs"), "{all:?}");

    let found = hub.locate("machine-b/fix-login", false, true).expect("resolved");
    assert!(found.to_string().contains(B_ID), "{found}");

    let peers = hub.peers();
    let b = peers.iter().find(|p| p["name"] == "machine-b").expect("a peer");
    assert_eq!((b["via"].clone(), b["sessions"].clone()), (json!("hub"), json!(1)));

    assert!(hub.mesh_may_route(&format!("machine-b/{B_ID}")), "still the hub's to route");
    // `acpmux wait` names it by id, `HOST/ID` or `HOST/name`.
    for key in [B_ID.to_owned(), format!("machine-b/{B_ID}"), "machine-b/fix-login".into()] {
        assert_eq!(hub.mesh_book_resolve(&key).as_deref(), Some(B_ID), "{key}");
    }
    assert_eq!(hub.mesh_book_resolve("machine-b/nobody"), None);
    assert_eq!(hub.mesh_book_host(B_ID).as_deref(), Some("machine-b"));
    assert_eq!(hub.remote_matches("machine-b/fix-login"), 0);
}

/// A hub machine the hub knows as a Cloud machine says `where: "cloud"` on its chats and its
/// peer row; the person's other machines say `where: "device"`.
#[tokio::test]
async fn a_cloud_machines_rows_say_where_it_runs() {
    let hub = hub();
    let mut book = book();
    book.daemons[1].cloud = true;
    book.daemons.push(daemon("d-c", "machine-c", "person-1"));
    book.sessions.push(session(
        "0198f2a4-0000-7000-8000-00000000000e",
        "desk",
        "machine-c",
        "d-c",
        "ready",
    ));
    hub.apply_mesh_book(book, "person-1", Some("d-a"));
    let all = hub.all_session_summaries();
    let row = |id: &str| all.iter().find(|s| s["sessionId"] == id).cloned().expect("listed");
    assert_eq!(row(B_ID)["where"], "cloud");
    assert_eq!(row("0198f2a4-0000-7000-8000-00000000000e")["where"], "device");
    let peers = hub.peers();
    let peer = |name: &str| peers.iter().find(|p| p["name"] == name).cloned().expect("a peer");
    assert_eq!(peer("machine-b")["where"], "cloud");
    assert_eq!(peer("machine-c")["where"], "device");
}

/// The hub's row notices `events` holds now, as `(kind, row)`; other notices are skipped.
fn notices(events: &mut tokio::sync::broadcast::Receiver<HubEvent>) -> Vec<(String, Value)> {
    let mut out = Vec::new();
    while let Ok(event) = events.try_recv() {
        if let Some(remote) = event.remote {
            out.push((event.record.kind.clone(), remote.summary.value()));
        }
    }
    out
}

/// A heartbeat that changes nothing tells no client anything; a state change and a machine
/// leaving do, and stopping the relay empties the list.
#[tokio::test]
async fn only_a_change_is_announced_and_a_stop_empties_the_list() {
    let hub = hub();
    let mut events = hub.events.subscribe();
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    // No ssh peer here, so ssh-box is listed through the hub too.
    let first = notices(&mut events);
    assert_eq!(first.len(), 2, "{first:?}");
    assert!(first.iter().all(|(kind, _)| kind == "status"), "{first:?}");
    let writes = hub.remote_sessions.read().writes;

    let mut later = book();
    for d in &mut later.daemons {
        d.last_seen_at += 30_000;
    }
    hub.apply_mesh_book(later, "person-1", Some("d-a"));
    assert_eq!(notices(&mut events), [], "an unchanged book announces nothing");
    assert_eq!(hub.remote_sessions.read().writes, writes, "nor rebuilds the list");

    let mut waiting = book();
    waiting.sessions[1].state = "waiting".into();
    hub.apply_mesh_book(waiting.clone(), "person-1", Some("d-a"));
    let changed = notices(&mut events);
    assert_eq!(changed.len(), 1, "{changed:?}");
    assert_eq!(changed[0].1["status"], "waiting");
    let pending = hub.pending_session_summaries();
    assert_eq!(pending.len(), 1, "a waiting hub chat is listed with the asks: {pending:?}");

    // A sandbox refusal is part of the row's identity: it emits once, then an unchanged
    // heartbeat stays quiet, and recovery emits a row that has cleared the reason.
    waiting.sessions[1].state = "failed".into();
    waiting.sessions[1].stuck_reason = Some("cannot create .git/index.lock".into());
    hub.apply_mesh_book(waiting.clone(), "person-1", Some("d-a"));
    let failed = notices(&mut events);
    assert_eq!(failed.len(), 1, "{failed:?}");
    assert_eq!(failed[0].1["status"], "idle");
    assert_eq!(failed[0].1["lastTurn"]["status"], "failed");
    assert_eq!(failed[0].1["stuckReason"], "cannot create .git/index.lock");
    hub.apply_mesh_book(waiting.clone(), "person-1", Some("d-a"));
    assert_eq!(notices(&mut events), [], "an unchanged failure heartbeat announces nothing");

    waiting.sessions[1].state = "waiting".into();
    waiting.sessions[1].stuck_reason = None;
    hub.apply_mesh_book(waiting, "person-1", Some("d-a"));
    let recovered = notices(&mut events);
    assert_eq!(recovered.len(), 1, "{recovered:?}");
    assert_eq!(recovered[0].1["status"], "waiting");
    assert!(recovered[0].1.get("stuckReason").is_none(), "{recovered:?}");

    hub.set_mesh_book(Default::default(), Vec::new());
    let gone = notices(&mut events);
    assert_eq!(
        gone.iter().map(|(kind, _)| kind.as_str()).collect::<Vec<_>>(),
        ["purged", "purged"]
    );
    assert!(hub.all_session_summaries().is_empty());
    assert!(hub.peers().is_empty());
}

#[test]
fn a_failed_heartbeat_without_a_reason_still_projects_failure() {
    let row = row_of(
        "s-1",
        &Fields {
            name: "child",
            harness: "claude",
            state: "failed",
            stuck_reason: None,
            cwd: None,
            title: None,
            title_source: None,
            name_given: None,
            model: None,
            agent_session_id: None,
            host_build: None,
            handle: None,
            tags: None,
            updated_at: None,
            call_started_at: None,
            call_bound_ms: None,
            roles: &[],
        },
    );
    assert_eq!(row["status"], "idle");
    assert_eq!(row["lastTurn"]["status"], "failed");
}

#[test]
fn heartbeat_roundtrip_preserves_an_optional_stuck_reason() {
    let heartbeat = Heartbeat {
        host: "machine-b".into(),
        sessions: vec![SessionRow {
            name: "blocked".into(),
            session_id: "s-1".into(),
            harness: "claude".into(),
            state: "failed".into(),
            stuck_reason: Some("cannot write .git".into()),
            team_address: None,
            cwd: None,
            title: None,
            title_source: None,
            name_given: None,
            model: None,
            agent_session_id: None,
            host_build: None,
            handle: None,
            former_names: Vec::new(),
            roles: Vec::new(),
            tags: None,
            updated_at: None,
            call_started_at: None,
            call_bound_ms: None,
        }],
        leaving: false,
        health: None,
    };
    let wire = serde_json::to_value(&heartbeat).expect("heartbeat JSON");
    assert_eq!(wire["sessions"][0]["stuckReason"], "cannot write .git");
    let decoded: Heartbeat = serde_json::from_value(wire).expect("heartbeat decode");
    assert_eq!(decoded, heartbeat);

    let mut without_reason_heartbeat = heartbeat.clone();
    without_reason_heartbeat.sessions[0].stuck_reason = None;
    let without_reason =
        serde_json::to_value(without_reason_heartbeat).expect("heartbeat without reason JSON");
    assert!(without_reason["sessions"][0].get("stuckReason").is_none());
}

/// Every session row lists the same keys whichever machine it came from: a hub row lists each of
/// `ROW_KEYS` as a local row does, null when the hub does not say, and the hub's values when it
/// does. No reader can drop or misfile another machine's chat for a key it lacks.
#[tokio::test]
async fn a_hub_row_lists_every_key_a_local_row_does() {
    let hub = hub();
    let meta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "local-contract", "name": "here",
        "harness": "fake", "cwd": "/work/app", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .expect("meta");
    hub.store.save(&meta).expect("save");
    let local = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(local.id.clone(), local.clone());
    hub.update_live_session_index(&local);

    let mut full = book();
    let b = &mut full.sessions[1];
    b.cwd = Some("/work/login".into());
    b.title = Some("Fix the login".into());
    b.title_source = Some("agent".into());
    b.name_given = Some(true);
    b.model = Some("opus".into());
    b.agent_session_id = Some("agent-b".into());
    b.host_build = Some("build-b".into());
    b.tags = Some([("succeeds".to_owned(), "gcp-agent-lane-5/old".to_owned())].into());
    hub.apply_mesh_book(full, "person-1", Some("d-a"));

    let all = hub.all_session_summaries();
    let local_row = all.iter().find(|s| s["sessionId"] == "local-contract").expect("local");
    let bare = all.iter().find(|s| s["name"] == "ssh-box/linked").expect("a bare hub row");
    let rich = all.iter().find(|s| s["sessionId"] == B_ID).expect("a full hub row");
    for key in ROW_KEYS {
        assert!(local_row.get(key).is_some(), "a local row lists {key}: {local_row}");
        assert!(bare.get(key).is_some(), "a hub row lists {key} with nothing known: {bare}");
        assert!(rich.get(key).is_some(), "a hub row lists {key}: {rich}");
    }
    assert_eq!(bare["cwd"], Value::Null);
    assert_eq!(bare["harness"], "claude");
    assert_eq!(rich["cwd"], "/work/login");
    assert_eq!(rich["title"], "Fix the login");
    assert_eq!(rich["titleSource"], "agent");
    assert_eq!(rich["nameGiven"], true);
    assert_eq!(rich["model"], "opus");
    assert_eq!(rich["agentSessionId"], "agent-b");
    assert_eq!(rich["sessionReceipt"]["agentSessionId"], "agent-b");
    assert_eq!(rich["hostBuild"], "build-b");
    assert_eq!(rich["tags"], json!({"succeeds": "gcp-agent-lane-5/old"}));
    assert_eq!(bare["tags"], Value::Null);
}

/// A hub row's tags changing builds it again and tells clients: a `succeeds=` tag set on another
/// machine reaches this one's list (Leo, 2026-11-21: "We cannot ever afford to let these things
/// get away from us.").
#[tokio::test]
async fn a_hub_rows_tags_change_is_announced() {
    let hub = hub();
    let mut events = hub.events.subscribe();
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    let _ = notices(&mut events);
    let mut tagged = book();
    tagged.sessions[1].tags = Some([("goal".to_owned(), "ci-linux".to_owned())].into());
    hub.apply_mesh_book(tagged.clone(), "person-1", Some("d-a"));
    assert_eq!(notices(&mut events).len(), 1);
    let row =
        hub.all_session_summaries().into_iter().find(|s| s["sessionId"] == B_ID).expect("row");
    assert_eq!(row["tags"], json!({"goal": "ci-linux"}));
    hub.apply_mesh_book(tagged, "person-1", Some("d-a"));
    assert!(notices(&mut events).is_empty(), "the same tags again announce nothing");
}

/// The tags a heartbeat lists: strings only, keys and values bounded, at most `MAX_TAGS`, and the
/// whole set under the hub's byte cap; none when nothing is left.
#[test]
fn heartbeat_tags_are_bounded() {
    use crate::mesh::{MAX_TAG_VALUE, MAX_TAGS, MAX_TAGS_BYTES, heartbeat_tags};
    assert_eq!(heartbeat_tags(&json!({})), None);
    assert_eq!(heartbeat_tags(&Value::Null), None);
    let kept = heartbeat_tags(&json!({
        "succeeds": "a/b", "n": 1, "": "x", "long": "v".repeat(MAX_TAG_VALUE + 1),
    }))
    .expect("one kept");
    assert_eq!(kept, [("succeeds".to_owned(), "a/b".to_owned())].into());
    let many: serde_json::Map<String, Value> =
        (0..MAX_TAGS + 8).map(|i| (format!("k{i:03}"), json!("v"))).collect();
    assert_eq!(heartbeat_tags(&Value::Object(many)).expect("many").len(), MAX_TAGS);
    let big: serde_json::Map<String, Value> =
        (0..MAX_TAGS).map(|i| (format!("k{i:03}"), json!("v".repeat(MAX_TAG_VALUE)))).collect();
    let cut = heartbeat_tags(&Value::Object(big)).expect("cut");
    assert!(serde_json::to_vec(&cut).unwrap().len() <= MAX_TAGS_BYTES);
    assert!(cut.len() < MAX_TAGS && cut.contains_key("k000"));
}

/// A hub row's folder or title changing builds it again and tells clients; the same book again
/// does not.
#[tokio::test]
async fn a_hub_rows_metadata_change_is_announced() {
    let hub = hub();
    let mut events = hub.events.subscribe();
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    let _ = notices(&mut events);
    let mut moved = book();
    moved.sessions[1].cwd = Some("/work/other".into());
    hub.apply_mesh_book(moved.clone(), "person-1", Some("d-a"));
    let changed = notices(&mut events);
    assert_eq!(changed.len(), 1, "{changed:?}");
    assert_eq!(changed[0].1["cwd"], "/work/other");
    hub.apply_mesh_book(moved, "person-1", Some("d-a"));
    assert_eq!(notices(&mut events), [], "an unchanged book announces nothing");
}

/// A heartbeat lists a session's folder, and leaves out one the hub would refuse for length
/// rather than lose the whole heartbeat.
#[test]
fn a_heartbeat_lists_the_folder_the_hub_takes() {
    use crate::mesh::{MAX_CWD_UNITS, heartbeat_cwd};
    assert_eq!(heartbeat_cwd("/work/app").as_deref(), Some("/work/app"));
    assert_eq!(heartbeat_cwd(""), None);
    let longest = format!("/{}", "a".repeat(MAX_CWD_UNITS - 1));
    assert_eq!(heartbeat_cwd(&longest).as_deref(), Some(longest.as_str()));
    assert_eq!(heartbeat_cwd(&format!("{longest}b")), None);
}

/// A heartbeat lists a session's title, its source, whether its name was given, its model and
/// its agent's session id, so the hub can hand another machine the row a local one lists; a
/// title past the hub's bound is left out, and its source with it.
#[tokio::test]
async fn a_heartbeat_carries_the_rows_metadata_and_leaves_out_a_long_title() {
    let hub = hub();
    let add = |id: &str, name: &str, title: &str| {
        let meta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": id, "name": name, "nameGiven": true,
            "harness": "fake", "cwd": "/work/app", "status": "idle", "createdAt": 1,
            "updatedAt": 1, "title": title, "titleSource": "generated",
            "agentSessionId": format!("agent-{id}"), "modelRequest": "opus",
        }))
        .expect("meta");
        hub.store.save(&meta).expect("save");
        let session = hub.make_session(meta);
        hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
        hub.update_live_session_index(&session);
    };
    add("short", "fix-login", "Fix the login");
    add("long", "long-title", &"t".repeat(crate::mesh::MAX_META_UNITS + 1));

    let rows = hub.mesh_rows().await;
    let short = rows.iter().find(|r| r.session_id == "short").expect("listed");
    assert_eq!(short.title.as_deref(), Some("Fix the login"));
    assert_eq!(short.title_source.as_deref(), Some("generated"));
    assert_eq!(short.name_given, Some(true));
    assert_eq!(short.model.as_deref(), Some("opus"));
    assert_eq!(short.agent_session_id.as_deref(), Some("agent-short"));
    assert_eq!(short.cwd.as_deref(), Some("/work/app"));
    let wire = serde_json::to_value(short).expect("json");
    assert_eq!(wire["titleSource"], "generated");
    assert_eq!(wire["agentSessionId"], "agent-short");
    assert!(wire.get("hostBuild").is_none(), "no live host lists no build: {wire}");

    let long = rows.iter().find(|r| r.session_id == "long").expect("still listed");
    assert_eq!(long.title, None, "a title the hub would null is left out");
    assert_eq!(long.title_source, None);
    assert_eq!(long.name_given, Some(true));
}

/// A text the hub would store as null is left out of the heartbeat.
#[test]
fn heartbeat_meta_leaves_out_what_the_hub_would_null() {
    use crate::mesh::{MAX_META_UNITS, heartbeat_meta};
    assert_eq!(heartbeat_meta("opus").as_deref(), Some("opus"));
    assert_eq!(heartbeat_meta(""), None);
    assert!(heartbeat_meta(&"é".repeat(MAX_META_UNITS)).is_some());
    assert_eq!(heartbeat_meta(&"😀".repeat(MAX_META_UNITS / 2 + 1)), None, "UTF-16 units");
}

/// An ssh peer's machine keeps its hub carrier route: `remote.pipe` (`tools/carrier-pipe`) names
/// it when its ssh is what is down. Only its chats and the app's workspace targets leave it out,
/// so it is never listed twice (2026-11-22: every fleet lane VM the controller held as an ssh peer
/// was `machine.unknown` on the carrier).
#[cfg(feature = "hub-carrier")]
#[tokio::test]
async fn an_ssh_peers_machine_keeps_its_carrier_route_but_is_listed_once() {
    let hub = hub();
    let (tx, _rx) = tokio::sync::mpsc::channel(8);
    let peer = crate::peer::Peer::new("ssh-box", "ws://127.0.0.1:9", None, None, tx);
    hub.peers.lock().unwrap().insert("ssh-box".to_owned(), peer);
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));

    let machines = hub.mesh_book_machines();
    assert!(machines.contains(&("d-s".to_owned(), "ssh-box".to_owned())), "{machines:?}");
    assert!(machines.contains(&("d-b".to_owned(), "machine-b".to_owned())), "{machines:?}");
    assert!(machines.iter().all(|(key, _)| key != "d-t" && key != "d-a"), "{machines:?}");
    assert_eq!(crate::cmux_tui_service::book_machine(&machines, "ssh-box").as_deref(), Some("d-s"));

    let routes = hub.mesh_book_route_machines();
    assert_eq!(routes, [("d-b".to_owned(), "machine-b".to_owned())]);
    let all = hub.all_session_summaries();
    assert!(all.iter().all(|s| s["name"] != "ssh-box/linked"), "{all:?}");
}

/// A chat's given handle (`acpmux rename ... --handle`) reaches another machine through the hub:
/// its heartbeat lists it (a derived one stays off the wire), the hub row lists it, and
/// `resolve` and `wait` find the chat by `HANDLE` and `HOST/HANDLE`. Leo, 2026-11-23: "the
/// renaming paradigm still hasn't hit yet, and the send/recieve messages are still only the
/// older names".
#[tokio::test]
async fn a_given_handle_rides_the_heartbeat_and_names_the_hub_row() {
    let hub = hub();
    let add = |id: &str, name: &str, handle: Option<String>| {
        let meta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": id, "name": name, "harness": "fake",
            "cwd": "/work/app", "status": "idle", "createdAt": 1, "updatedAt": 1,
            "handle": handle,
        }))
        .expect("meta");
        hub.store.save(&meta).expect("save");
        let session = hub.make_session(meta);
        hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
        hub.update_live_session_index(&session);
    };
    let derived_id = "0198f2a4-0000-7000-8000-0000000000d2";
    add("given", "claude-sr2-coord-old", Some("Mango".into()));
    add("plain", "no-handle", None);
    add(derived_id, "derived", Some(crate::session_handle::default_handle(derived_id)));
    let rows = hub.mesh_rows().await;
    let row = |id: &str| rows.iter().find(|r| r.session_id == id).expect("listed");
    assert_eq!(row("given").handle.as_deref(), Some("Mango"));
    let wire = serde_json::to_value(row("given")).expect("json");
    assert_eq!(wire["handle"], "Mango", "{wire}");
    for id in ["plain", derived_id] {
        let wire = serde_json::to_value(row(id)).expect("json");
        assert!(wire.get("handle").is_none(), "a derived handle stays off the wire: {wire}");
    }

    let mut full = book();
    full.sessions[1].handle = Some("Mango".into());
    // An invalid handle from the hub is no handle.
    full.sessions[3].handle = Some("not a handle".into());
    hub.apply_mesh_book(full, "person-1", Some("d-a"));
    let all = hub.all_session_summaries();
    let named = all.iter().find(|s| s["sessionId"] == B_ID).expect("listed");
    assert_eq!(named["handle"], "Mango", "{named}");
    assert_eq!(named["displayName"], "Mango", "{named}");
    let bare = all.iter().find(|s| s["name"] == "ssh-box/linked").expect("listed");
    assert_eq!(bare["handle"], Value::Null, "{bare}");

    for key in ["Mango", "mango", "machine-b/Mango"] {
        let found = hub.locate(key, false, true).expect(key);
        assert!(found.to_string().contains(B_ID), "{key}: {found}");
        assert_eq!(hub.mesh_book_resolve(key).as_deref(), Some(B_ID), "{key}");
        assert_eq!(
            hub.mesh_book_handle(key),
            Some(("machine-b".to_owned(), B_ID.to_owned())),
            "{key}"
        );
    }
    // Another host's `HOST/HANDLE` names nothing; a derived handle still names its row.
    assert_eq!(hub.mesh_book_handle("ssh-box/Mango"), None);
    let derived = crate::session_handle::default_handle("0198f2a4-0000-7000-8000-00000000000d");
    assert_eq!(
        hub.mesh_book_handle(&format!("ssh-box/{derived}")).map(|(host, _)| host).as_deref(),
        Some("ssh-box")
    );

    // A rename on the far machine reaches the row with its next heartbeat.
    let mut renamed = book();
    renamed.sessions[1].handle = Some("Kiwi".into());
    hub.apply_mesh_book(renamed, "person-1", Some("d-a"));
    assert_eq!(hub.mesh_book_resolve("machine-b/Kiwi").as_deref(), Some(B_ID));
    assert_eq!(hub.mesh_book_resolve("machine-b/Mango"), None);
}

/// A machine's health read through the hub goes via one session the hub lists on it (the hub
/// takes a read only when it names a session): one of that machine's, never a session of a
/// machine whose name it starts with, and none for a machine the book lists no session on.
#[test]
fn a_machine_read_goes_through_one_of_its_own_listed_sessions() {
    let hub = hub();
    let mut b = book();
    b.daemons.push(daemon("d-b2", "machine-b2", "person-1"));
    b.sessions.push(session(
        "0198f2a4-0000-7000-8000-0000000000b2",
        "other",
        "machine-b2",
        "d-b2",
        "ready",
    ));
    hub.apply_mesh_book(b, "person-1", Some("d-a"));
    assert_eq!(hub.mesh_book_session_on("machine-b").as_deref(), Some(B_ID));
    assert_eq!(
        hub.mesh_book_session_on("machine-b2").as_deref(),
        Some("0198f2a4-0000-7000-8000-0000000000b2")
    );
    assert_eq!(hub.mesh_book_session_on("machine-c"), None);
    hub.set_mesh_book(Default::default(), Vec::new());
    assert_eq!(hub.mesh_book_session_on("machine-b"), None);
}

/// A machine only the hub reaches that pushed its health on its heartbeat reads as a reading in
/// the host row (`health`, `healthAt`), is not pulled, and a pull newer than the push wins
/// (RFD 0181 T1). One that sent none, or sent long ago, keeps the pull.
#[tokio::test]
async fn a_pushed_reading_fills_the_host_row_and_spares_the_pull() {
    let hub = hub();
    let now = crate::store::now_ms();
    let mut b = book();
    let d = b.daemons.iter_mut().find(|d| d.daemon_id == "d-b").unwrap();
    d.health = Some(json!({"cpus": 8, "liveSessions": 2}));
    d.health_at = Some(now);
    // A teammate's push is no one of ours.
    let t = b.daemons.iter_mut().find(|d| d.daemon_id == "d-t").unwrap();
    t.health = Some(json!({"cpus": 1}));
    t.health_at = Some(now);
    hub.apply_mesh_book(b, "person-1", Some("d-a"));
    let rows = hub.mesh_book_hosts();
    let machine_b = rows.iter().find(|row| row["name"] == "machine-b").expect("machine-b row");
    assert_eq!(machine_b["health"], json!({"cpus": 8, "liveSessions": 2}));
    assert_eq!(machine_b["healthAt"], json!(now));
    assert!(
        !hub.mesh_health_hosts(now).pull.contains(&"machine-b".to_owned()),
        "no ask for a machine that pushed"
    );

    assert!(hub.mesh_health_hosts(now).listed.contains("machine-b"));

    // A pull newer than the push survives the next refresh and replaces it.
    hub.hub_health.lock().unwrap().answered("machine-b", Some(json!({"cpus": 16})), now + 1);
    hub.mesh_health_hosts(now).due(&mut hub.hub_health.lock().unwrap(), now);
    let machine_b = hub
        .mesh_book_hosts()
        .into_iter()
        .find(|row| row["name"] == "machine-b")
        .expect("machine-b row");
    assert_eq!(machine_b["health"], json!({"cpus": 16}));

    // A later failed pull survives cache maintenance and makes this host unreachable.
    hub.hub_health.lock().unwrap().answered("machine-b", None, now + 2);
    hub.mesh_health_hosts(now + 2).due(&mut hub.hub_health.lock().unwrap(), now + 2);
    let machine_b =
        hub.mesh_book_hosts().into_iter().find(|row| row["name"] == "machine-b").unwrap();
    assert!(crate::placement::reach::row_unreachable(&machine_b, now + 2).is_some());

    // A still newer heartbeat proves contact and supersedes the failed pull.
    let mut back = book();
    let d = back.daemons.iter_mut().find(|d| d.daemon_id == "d-b").unwrap();
    d.health = Some(json!({"cpus": 4}));
    d.health_at = Some(now + 3);
    hub.apply_mesh_book(back, "person-1", Some("d-a"));
    let machine_b =
        hub.mesh_book_hosts().into_iter().find(|row| row["name"] == "machine-b").unwrap();
    assert_eq!(machine_b["health"], json!({"cpus": 4}));
    assert!(crate::placement::reach::row_unreachable(&machine_b, now + 3).is_none());

    // A push gone stale is ignored: the pull is the fallback again.
    let hub = self::hub();
    let mut old = book();
    let d = old.daemons.iter_mut().find(|d| d.daemon_id == "d-b").unwrap();
    d.health = Some(json!({"cpus": 8}));
    d.health_at = Some(now - 10 * 60_000);
    hub.apply_mesh_book(old, "person-1", Some("d-a"));
    let machine_b = hub
        .mesh_book_hosts()
        .into_iter()
        .find(|row| row["name"] == "machine-b")
        .expect("machine-b row");
    assert!(machine_b.get("health").is_none());
    assert!(crate::placement::reach::row_unreachable(&machine_b, now).is_some());
    assert!(hub.mesh_health_hosts(now).pull.contains(&"machine-b".to_owned()));
}

#[tokio::test]
async fn lane_death_watch_host_progress_tracks_only_known_running_turns() {
    use crate::lane_death_watch::{GRACE_MS, stalled_turn_since};
    use crate::server::{Origin, peer_status::host_health_with};
    use std::sync::atomic::Ordering;

    let hub = hub();
    let insert = |id: &str| {
        hub.insert_test_session(
            serde_json::from_value(json!({
                "schema": crate::store::META_SCHEMA, "id": id, "name": id,
                "harness": "claude", "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1,
            }))
            .unwrap(),
        )
    };
    let active = insert("active");
    let now = crate::store::now_ms();
    let old = now - 2 * GRACE_MS;
    active.last_progress_at.store(old - 1, Ordering::SeqCst);
    let mut turn = TurnInfo::prompted("cli", "go", "t1", "p1", Default::default());
    turn.started_at = now;
    *active.turn.lock().unwrap() = Some(turn);
    assert_eq!(active.turn_progress_at(now), Some(now));
    assert_eq!(stalled_turn_since(&hub.session_summary(&active)), None);
    active.turn.lock().unwrap().as_mut().unwrap().started_at = old;
    active.last_model_at.store(now, Ordering::Relaxed);
    assert_eq!(active.turn_progress_at(now), Some(now));
    active.last_model_at.store(0, Ordering::Relaxed);
    assert_eq!(stalled_turn_since(&hub.session_summary(&active)), Some(old));
    let quiet = host_health_with(&hub, Origin::Peer, None).await;
    assert_eq!(quiet["progressSessions"], 1);
    assert!(quiet["progressAgeMs"].as_u64().unwrap() >= 2 * GRACE_MS);
    let unknown = insert("unknown");
    assert_eq!(unknown.turn_progress_at(now), None);
    let mixed = host_health_with(&hub, Origin::Peer, None).await;
    assert_eq!(mixed["progressSessions"], 2);
    assert!(mixed.get("progressAgeMs").is_none());
    hub.note_activity(
        &active,
        &json!({"sessionUpdate": "tool_call", "toolCallId": "open", "status": "in_progress"}),
    );
    assert_eq!(active.turn_progress_at(now), None);
}

#[tokio::test]
async fn lane_death_watch_requires_the_current_turn_to_have_stalled_at_sample_time() {
    use crate::lane_death_watch::{GRACE_MS, dead_why};

    let hub = hub();
    let now = crate::store::now_ms();
    let sample = now - 1_000;
    let old = sample - 2 * GRACE_MS;
    let stalled = sample - GRACE_MS;
    let mut pushed = book();
    let daemon = pushed.daemons.iter_mut().find(|daemon| daemon.daemon_id == "d-b").unwrap();
    daemon.health = Some(json!({"progressSessions": 2, "progressAgeMs": sample - old}));
    daemon.health_at = Some(sample);
    hub.apply_mesh_book(pushed, "person-1", Some("d-a"));
    let annotate = |row| {
        let rows = hub.annotate_no_progress(vec![(B_ID.into(), "machine-b".into(), row)], now);
        rows.into_iter().next().unwrap().2
    };
    let running = |start, since| json!({"status": "running", "turn": {"startedAt": start, "stalledSince": since}});
    for (field, value) in [
        ("pendingPermissions", json!(1)),
        ("waitingOn", json!("question")),
        ("state", json!("stopping")),
        ("stale", json!(true)),
        ("turn.wchan", json!({"startedAt": old})),
    ] {
        let mut row = running(old, stalled);
        row[field] = value;
        assert_eq!(annotate(row.clone()), row);
    }
    let mut working = running(old, stalled);
    working["turn"]["wchan"] = json!({"startedAt": old});
    for row in [
        json!({"status": "running", "turn": {"startedAt": now}}),
        json!({"status": "running", "turn": {"startedAt": old}}),
        json!({"status": "running", "via": "hub", "updatedAt": old}),
        running(now, old),
        running(0, old),
        running(old, stalled + 1),
        working,
    ] {
        assert_eq!(annotate(row.clone()), row);
    }
    let explicit = json!({"status": "running", "stuckSince": old, "stuckReason": "explicit"});
    assert_eq!(annotate(explicit.clone()), explicit);
    let row = annotate(running(old, stalled));
    assert_eq!(row["stuckReason"], "host_no_progress");
    assert_eq!(dead_why(&row, now, GRACE_MS).unwrap().since_ms, stalled);
    hub.hub_health.lock().unwrap().answered(
        "machine-b",
        Some(json!({"progressSessions": 2, "progressAgeMs": 1})),
        now,
    );
    assert_eq!(annotate(running(old, stalled)), running(old, stalled));
}

#[tokio::test]
async fn a_new_pushed_reading_wakes_health_consumers() {
    let hub = hub();
    let now = crate::store::now_ms();
    let mut pushed = book();
    let daemon = pushed.daemons.iter_mut().find(|d| d.daemon_id == "d-b").unwrap();
    daemon.health = Some(json!({"cpus": 8}));
    daemon.health_at = Some(now);

    let waiter = tokio::spawn(async { crate::peer_health::changes().notified().await });
    tokio::task::yield_now().await;
    hub.apply_mesh_book(pushed, "person-1", Some("d-a"));

    tokio::time::timeout(std::time::Duration::from_secs(1), waiter)
        .await
        .expect("health change notification")
        .expect("health waiter task");
}

/// A just-started daemon's `transfer_hub {resolve}` waits for its first book read rather than
/// calling a listed machine unlisted (session-move-gcp, 2026-11-27 00:52Z: a move 3 s after a
/// restart), and a later one answers from the read list at once.
#[cfg(feature = "hub-carrier")]
#[tokio::test]
async fn a_resolve_before_the_first_book_read_waits_for_it() {
    let hub = hub();
    let asked = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.transfer_hub(&json!({"resolve": "machine-b"})).await })
    };
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(!asked.is_finished(), "an unread list is not an answer yet");
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    let found = asked.await.expect("join").expect("listed once read");
    assert_eq!(found["host"], "machine-b");
    let began = std::time::Instant::now();
    let gone = hub.transfer_hub(&json!({"resolve": "machine-z"})).await;
    assert!(gone.is_err(), "a read list that lacks it says so");
    assert!(began.elapsed() < std::time::Duration::from_secs(1), "no wait once read");
}

/// A daemon whose relay runs but has not read the list yet (its first read slow, or a read in
/// flight after a restart) asks for a heartbeat and waits for the read, however long ago it
/// started, rather than refusing: a drain 2026-11-30 10:52Z had 33 moves after a restart
/// refused "has not read the team hub's machine list".
#[cfg(feature = "hub-carrier")]
#[tokio::test]
async fn a_resolve_with_a_relay_asks_for_a_heartbeat_and_waits_for_the_read() {
    let hub = hub();
    let beat = Arc::new(crate::server::mesh_relay::Beat::new());
    *hub.mesh_beat.lock().unwrap() = Arc::downgrade(&beat);
    let asked = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.transfer_hub(&json!({"resolve": "machine-b"})).await })
    };
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(!asked.is_finished(), "a running relay's unread list is not an answer yet");
    assert!(beat.covers() >= 1, "it asked for a heartbeat, which a book read follows");
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    let found = asked.await.expect("join").expect("listed once read");
    assert_eq!(found["host"], "machine-b");
}

/// A hub that is failing (503 `mesh.unavailable`) is not a hub that lacks the machine: `resolve`
/// looks again within 2 s, answers a machine the next read lists, and when none comes says the hub
/// is unavailable (never "not one of your machines"). A healthy hub's miss stays immediate.
#[cfg(feature = "hub-carrier")]
#[tokio::test(start_paused = true)]
async fn a_resolve_while_the_hub_fails_retries_and_names_the_hub() {
    use super::transfer_pull::HUB_UNAVAILABLE;
    let hub = hub();
    hub.apply_mesh_book(
        AddressBook { daemons: vec![daemon("d-a", "machine-a", "person-1")], ..book() },
        "person-1",
        Some("d-a"),
    );
    hub.set_mesh_hub_failure(Some("the hub answered 503 mesh.unavailable".into()));

    // The next read lists it within the retry window: found.
    let asked = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.transfer_hub(&json!({"resolve": "machine-b"})).await })
    };
    tokio::time::sleep(std::time::Duration::from_millis(700)).await;
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    let found = asked.await.expect("join").expect("listed by the next read");
    assert_eq!(found["host"], "machine-b");

    // No read comes: a bounded wait, then the hub is named, not the machine.
    hub.set_mesh_hub_failure(Some("the hub answered 503 mesh.unavailable".into()));
    let began = tokio::time::Instant::now();
    let err = hub.transfer_hub(&json!({"resolve": "machine-z"})).await.expect_err("unlisted");
    assert!(err.message.contains(HUB_UNAVAILABLE), "{}", err.message);
    assert!(!err.message.contains("not one of your machines"), "{}", err.message);
    assert_eq!(err.data.as_ref().expect("data")["retryable"], true);
    assert_eq!(began.elapsed(), std::time::Duration::from_secs(2));

    // A known machine is answered from the last list at once, hub failing or not.
    let began = tokio::time::Instant::now();
    hub.transfer_hub(&json!({"resolve": "machine-b"})).await.expect("last-known list");
    assert_eq!(began.elapsed(), std::time::Duration::ZERO);

    // A read that succeeds clears the failure: a miss is the plain, immediate "not listed".
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    let began = tokio::time::Instant::now();
    let err = hub.transfer_hub(&json!({"resolve": "machine-z"})).await.expect_err("unlisted");
    assert!(err.message.contains("not one of your machines"), "{}", err.message);
    assert_eq!(began.elapsed(), std::time::Duration::ZERO);
}

/// A miss in the last read of the hub book is not a verdict while a relay runs: the gates and
/// `resolve` ask for a heartbeat and look again in the next read (session-move-gcp 2026-12-01
/// 04:48Z: a rollout restarted both VMs, each first read lacked the other, and the move was
/// refused "not in team hub list" from a read seconds old). With no relay the miss stays at once.
#[cfg(feature = "hub-carrier")]
#[tokio::test(start_paused = true)]
async fn a_book_miss_asks_for_a_fresh_read_before_refusing() {
    let hub = hub();
    hub.apply_mesh_book(
        AddressBook { daemons: vec![daemon("d-a", "machine-a", "person-1")], ..book() },
        "person-1",
        Some("d-a"),
    );

    // No relay: no read is coming, so the gate and resolve answer the miss at once.
    let began = tokio::time::Instant::now();
    assert!(hub.mesh_book_machine_settled("d-b").await.is_none());
    let err = hub.transfer_hub(&json!({"resolve": "machine-b"})).await.expect_err("unlisted");
    assert!(err.message.contains("not one of your machines"), "{}", err.message);
    assert_eq!(began.elapsed(), std::time::Duration::ZERO);

    let beat = Arc::new(crate::server::mesh_relay::Beat::new());
    *hub.mesh_beat.lock().unwrap() = Arc::downgrade(&beat);

    // A gate's miss asks for a heartbeat and admits the machine the next read lists.
    let gate = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.mesh_book_machine_settled("d-b").await })
    };
    let resolve = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.transfer_hub(&json!({"resolve": "machine-b"})).await })
    };
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    assert!(!gate.is_finished() && !resolve.is_finished(), "a read is asked for, not refused");
    assert!(beat.covers() >= 1, "it asked for a heartbeat, which a book read follows");
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert_eq!(gate.await.expect("join").as_deref(), Some("machine-b"));
    assert_eq!(resolve.await.expect("join").expect("listed by the next read")["host"], "machine-b");

    // A read that still lacks it, landing before the asked heartbeat is taken, may be an older
    // one: no verdict from it. With no heartbeat taken the gate refuses at its bound, inside the
    // dialer's 10 s answer wait.
    let began = tokio::time::Instant::now();
    let gate = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.mesh_book_machine_settled("d-z").await })
    };
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    assert!(!gate.is_finished(), "a read before the heartbeat is taken is not the verdict");
    assert!(gate.await.expect("join").is_none());
    assert_eq!(began.elapsed(), super::mesh_book::GATE_RELIST_WAIT);
    assert!(began.elapsed() < std::time::Duration::from_secs(10));
}

/// A hub row's `updatedAt` is when the chat last changed on its machine, as its heartbeat says,
/// not when this daemon first saw it: a restarted reader lists the same time, so a fleet's rows do
/// not all move to the restart's millisecond (2026-11-26: 1,675 of 1,866 rows read 22:59-23:00Z
/// with nothing changed). A hub that sends none keeps the old reading.
#[tokio::test]
async fn a_hub_rows_updated_at_is_its_machines_not_the_readers_clock() {
    let hub = hub();
    let meta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s1", "name": "worker", "harness": "fake",
        "cwd": "/work/app", "status": "idle", "createdAt": 1, "updatedAt": 1_700_000_000_000u64,
    }))
    .expect("meta");
    hub.store.save(&meta).expect("save");
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
    hub.update_live_session_index(&session);
    let changed = session.meta.lock().unwrap().updated_at;
    let rows = hub.mesh_rows().await;
    let row = rows.iter().find(|r| r.session_id == "s1").expect("listed");
    assert_eq!(row.updated_at, Some(changed));
    assert_eq!(serde_json::to_value(row).expect("json")["updatedAt"], changed);

    let at = 1_700_000_123_456u64;
    let mut said = book();
    said.sessions[1].updated_at = Some(at);
    let updated = |hub: &Arc<Hub>| {
        let all = hub.all_session_summaries();
        all.iter().find(|s| s["sessionId"] == B_ID).expect("listed")["updatedAt"].clone()
    };
    hub.apply_mesh_book(said.clone(), "person-1", Some("d-a"));
    assert_eq!(updated(&hub), at);
    let restarted = self::hub();
    restarted.apply_mesh_book(said.clone(), "person-1", Some("d-a"));
    assert_eq!(updated(&restarted), at, "a restarted reader lists the same time");

    let mut events = hub.events.subscribe();
    said.sessions[1].updated_at = Some(at + 1);
    hub.apply_mesh_book(said, "person-1", Some("d-a"));
    assert_eq!(notices(&mut events).len(), 1, "a real change is announced");
    assert_eq!(updated(&hub), at + 1);

    let before = crate::store::now_ms();
    let silent = self::hub();
    silent.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert!(updated(&silent).as_u64().expect("ms") >= before, "no time said: first seen here");
}

/// A row that leaves the book and comes back as it left keeps its `updatedAt`: a hub outage past
/// a heartbeat's TTL empties the book until each machine heartbeats again, and that is no change
/// to any chat (2026-11-27: 587 of 596 rows restamped at 00:14:38Z after a 503, none changed). One
/// that comes back changed is stamped anew.
#[tokio::test]
async fn a_row_back_after_a_hub_outage_keeps_its_updated_at() {
    let hub = hub();
    let updated = |hub: &Arc<Hub>| {
        let all = hub.all_session_summaries();
        all.iter().find(|s| s["sessionId"] == B_ID).map(|s| s["updatedAt"].as_u64().expect("ms"))
    };
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    let first = updated(&hub).expect("listed");
    std::thread::sleep(std::time::Duration::from_millis(5));
    let mut outage = book();
    outage.sessions.clear();
    hub.apply_mesh_book(outage, "person-1", Some("d-a"));
    assert_eq!(updated(&hub), None, "gone while the hub lists nothing");
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert_eq!(updated(&hub), Some(first), "back unchanged: no new time");

    hub.set_mesh_book(Default::default(), Vec::new());
    std::thread::sleep(std::time::Duration::from_millis(5));
    let mut changed = book();
    changed.sessions[1].state = "idle".into();
    hub.apply_mesh_book(changed, "person-1", Some("d-a"));
    assert!(updated(&hub).expect("listed") > first, "back changed: stamped anew");
}

/// A watch needs the hub's word on an ssh peer before it calls it offline
/// (`peer_link::offline_verdict`): the book keeps every one of this person's machines'
/// heartbeats, ssh peers included, though their session rows stay out of the list.
#[test]
fn an_ssh_peers_hub_heartbeat_is_kept_for_the_offline_verdict() {
    let beats = beats(&book(), "person-1", Some("d-a"));
    assert_eq!(beats.keys().collect::<Vec<_>>(), ["machine-b", "ssh-box"]);
    let hub = hub();
    assert_eq!(hub.mesh_book_beat("ssh-box"), None, "nothing read yet");
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert_eq!(hub.mesh_book_beat("ssh-box"), Some(5));
    assert_eq!(hub.mesh_book_beat("teammate-box"), None, "a teammate's machine is not mine");
}

/// The first book read after a hub stall past the 30 s row TTL lists only the machines the hub
/// heard from since: a live machine still in its heartbeat backoff is missing from it. Its gates
/// wait for a read to list it again instead of refusing it (2026-12-01 04:48Z: two lane machines
/// each "not listed" for the other), and admit only what a
/// read lists: a machine never listed, or not back in time, is still refused.
#[cfg(feature = "hub-carrier")]
#[tokio::test]
async fn a_machine_a_read_after_a_hub_stall_drops_is_admitted_once_listed_again() {
    let hub = hub();
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert_eq!(hub.mesh_book_machine("d-b").as_deref(), Some("machine-b"));

    // The partial read: machine-b's row expired during the stall.
    let mut partial = book();
    partial.daemons.retain(|d| d.daemon_id != "d-b");
    hub.apply_mesh_book(partial, "person-1", Some("d-a"));
    assert_eq!(hub.mesh_book_machine("d-b"), None, "the bare lookup misses it");
    assert!(hub.mesh_book_dropped_lately("d-b"));
    assert!(hub.mesh_book_dropped_lately("machine-b"), "by host too");
    assert!(!hub.mesh_book_dropped_lately("d-never"));

    // Never listed: refused at once, with no wait.
    let started = std::time::Instant::now();
    assert_eq!(hub.mesh_book_machine_settled("d-never").await, None);
    assert!(started.elapsed() < std::time::Duration::from_secs(1));

    // Dropped a moment ago: the gate waits, and the next read listing it admits it.
    let waiter = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.mesh_book_machine_settled("d-b").await })
    };
    let resolve = {
        let hub = hub.clone();
        tokio::spawn(async move {
            hub.mesh_book_listed_within("machine-b", true, std::time::Duration::from_secs(5)).await
        })
    };
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert_eq!(waiter.await.unwrap().as_deref(), Some("machine-b"));
    assert_eq!(resolve.await.unwrap(), Some(("d-b".to_owned(), "machine-b".to_owned())));
    assert!(!hub.mesh_book_dropped_lately("d-b"), "listed again, no longer dropped");

    // Dropped and not back within the wait: refused.
    let mut partial = book();
    partial.daemons.retain(|d| d.daemon_id != "d-b");
    hub.apply_mesh_book(partial, "person-1", Some("d-a"));
    let gone =
        hub.mesh_book_listed_within("d-b", false, std::time::Duration::from_millis(100)).await;
    assert_eq!(gone, None);
}

/// The fresh read alone does not cover a hub stall past the row TTL: the read after this
/// daemon's own heartbeat still lacks a machine sitting in its heartbeat backoff (2026-12-01
/// 04:48Z). A gate asks for a fresh read, and for a machine a read dropped a moment ago keeps
/// reading until its bound, inside the dialer's 10 s answer wait; a machine no read listed is
/// refused right after the fresh read.
#[cfg(feature = "hub-carrier")]
#[tokio::test(start_paused = true)]
async fn a_dropped_machine_the_fresh_read_still_misses_is_waited_for_within_the_gate_bound() {
    let hub = hub();
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    let beat = Arc::new(crate::server::mesh_relay::Beat::new());
    *hub.mesh_beat.lock().unwrap() = Arc::downgrade(&beat);
    let partial = || {
        let mut partial = book();
        partial.daemons.retain(|d| d.daemon_id != "d-b");
        partial
    };
    hub.apply_mesh_book(partial(), "person-1", Some("d-a"));
    assert!(hub.mesh_book_dropped_lately("d-b"));

    let began = tokio::time::Instant::now();
    let gate = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.mesh_book_machine_settled("d-b").await })
    };
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    beat.take_for_test();
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    // The read after the heartbeat: machine-b is still in its backoff.
    hub.apply_mesh_book(partial(), "person-1", Some("d-a"));
    tokio::time::sleep(std::time::Duration::from_secs(2)).await;
    assert!(!gate.is_finished(), "a dropped machine is waited for past the fresh read's miss");
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert_eq!(gate.await.expect("join").as_deref(), Some("machine-b"));
    assert!(began.elapsed() < super::mesh_book::GATE_RELIST_WAIT);

    // Never listed: refused once the read after the heartbeat misses it, not at the bound.
    let began = tokio::time::Instant::now();
    let gate = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.mesh_book_machine_settled("d-z").await })
    };
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    beat.take_for_test();
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert!(gate.await.expect("join").is_none());
    assert!(began.elapsed() < std::time::Duration::from_secs(1));
}

#[tokio::test]
async fn a_heartbeat_lists_past_256_open_chats_when_the_hub_takes_them() {
    // cherry-chi-1 and -2 each listed exactly 256 of their open chats in the fleet (2026-11-30).
    let hub = hub();
    for i in 0..300 {
        let meta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": format!("s{i}"), "name": format!("chat-{i}"),
            "harness": "fake", "cwd": "/work", "status": "idle", "createdAt": 1, "updatedAt": i + 1,
        }))
        .expect("meta");
        let session = hub.make_session(meta);
        hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
        hub.update_live_session_index(&session);
    }
    assert_eq!(hub.mesh_rows().await.len(), crate::mesh::MAX_HEARTBEAT_SESSIONS);
    let all = hub.mesh_rows_up_to(crate::mesh::heartbeat_session_limit(Some(1024))).await;
    assert_eq!(all.len(), 300);
    assert_eq!(all[0].session_id, "s299", "the most recently changed first");
}

/// A hub-served row carries the running call's start and bound as `turn.wchan`, the shape a
/// local row has, so a reader's stuck-call check sees a call stuck on another machine.
#[test]
fn a_hub_row_carries_the_long_running_call_as_turn_wchan() {
    let mut long = session("s-1", "busy", "machine-b", "d-b", "running");
    long.call_started_at = Some(1_000);
    long.call_bound_ms = Some(600_000);
    let row = row_of("s-1", &Fields::of(&long));
    assert_eq!(row["turn.wchan"], json!({"startedAt": 1_000, "boundMs": 600_000}));

    long.call_bound_ms = None;
    let row = row_of("s-1", &Fields::of(&long));
    assert_eq!(row["turn.wchan"], json!({"startedAt": 1_000, "boundMs": null}));

    let idle = session("s-2", "idle", "machine-b", "d-b", "idle");
    assert!(row_of("s-2", &Fields::of(&idle)).get("turn.wchan").is_none());

    // A bound without a start says nothing; a zero start is no call.
    let mut odd = session("s-3", "odd", "machine-b", "d-b", "running");
    odd.call_bound_ms = Some(5);
    assert!(row_of("s-3", &Fields::of(&odd)).get("turn.wchan").is_none());
    odd.call_started_at = Some(0);
    assert!(row_of("s-3", &Fields::of(&odd)).get("turn.wchan").is_none());
}

/// The heartbeat names a call only once it has run 5 minutes, so short calls cost no bytes,
/// and an old hub's book without the fields still parses.
#[test]
fn the_heartbeat_names_only_a_call_past_five_minutes() {
    use crate::mesh::{HEARTBEAT_CALL_AFTER_MS, heartbeat_call};
    use crate::protocol::session::Wchan;
    let now = 10 * 60_000;
    let call = |started_at: u64, bound_ms: Option<u64>| -> Wchan {
        serde_json::from_value(json!({
            "toolCallId": "t-1", "title": "Bash", "startedAt": started_at, "boundMs": bound_ms,
        }))
        .expect("wchan")
    };
    assert_eq!(heartbeat_call(None, now), (None, None));
    let fresh = call(now - HEARTBEAT_CALL_AFTER_MS + 1, Some(60_000));
    assert_eq!(heartbeat_call(Some(&fresh), now), (None, None));
    let old = call(now - HEARTBEAT_CALL_AFTER_MS, Some(60_000));
    assert_eq!(
        heartbeat_call(Some(&old), now),
        (Some(now - HEARTBEAT_CALL_AFTER_MS), Some(60_000))
    );
    assert_eq!(heartbeat_call(Some(&call(1, Some(0))), now), (Some(1), None));

    let row: SessionRow = serde_json::from_value(json!({
        "name": "a", "sessionId": "s-1", "harness": "claude", "state": "running",
        "callStartedAt": 7, "callBoundMs": 9,
    }))
    .expect("heartbeat row");
    assert_eq!((row.call_started_at, row.call_bound_ms), (Some(7), Some(9)));
    let wire = serde_json::to_value(&row).expect("row JSON");
    assert_eq!((wire["callStartedAt"].clone(), wire["callBoundMs"].clone()), (json!(7), json!(9)));
    let old_book: BookSession = serde_json::from_value(json!({
        "name": "a", "sessionId": "s-1", "host": "h", "daemonId": "d", "harness": "claude",
        "state": "running", "lastSeenAt": 5,
    }))
    .expect("old book row");
    assert_eq!((old_book.call_started_at, old_book.call_bound_ms), (None, None));
}

#[tokio::test]
async fn stale_pulled_health_withholds_metrics_and_preserves_reachability_invariants() {
    let hub = hub();
    let now = crate::store::now_ms();
    let mut b = book();
    let d = b.daemons.iter_mut().find(|d| d.daemon_id == "d-b").unwrap();
    d.last_seen_at = now - 10_000;
    hub.apply_mesh_book(b, "person-1", Some("d-a"));

    // Seed an 85-minute-old pulled reading (as left behind after HubHealth::INTEREST_MS).
    let stale_at = now - 85 * 60_000;
    hub.hub_health.lock().unwrap().answered(
        "machine-b",
        Some(json!({"cpus": 8, "liveSessions": 2})),
        stale_at,
    );

    let row = hub
        .mesh_book_hosts()
        .into_iter()
        .find(|r| r["name"] == "machine-b")
        .expect("machine-b row");
    assert_eq!(row["healthAt"], json!(stale_at));
    assert!(row.get("health").is_none(), "expired pulled metrics must not be weighed");
    assert_eq!(
        crate::placement::reach::row_unreachable(&row, now),
        None,
        "live hub peer with fresh lastSeen and zero failed asks is not stuck unreachable"
    );

    // An explicit failed health read makes the peer unreachable even with a fresh heartbeat.
    hub.hub_health.lock().unwrap().answered("machine-b", None, now - 5_000);
    let failed_row = hub
        .mesh_book_hosts()
        .into_iter()
        .find(|r| r["name"] == "machine-b")
        .expect("machine-b row");
    assert!(
        crate::placement::reach::row_unreachable(&failed_row, now)
            .is_some_and(|why| why.contains("failed"))
    );

    // Once the refresh lands, fresh metrics return.
    hub.hub_health.lock().unwrap().answered(
        "machine-b",
        Some(json!({"cpus": 8, "liveSessions": 1})),
        now,
    );
    let fresh_row = hub
        .mesh_book_hosts()
        .into_iter()
        .find(|r| r["name"] == "machine-b")
        .expect("machine-b row");
    assert_eq!(fresh_row["health"], json!({"cpus": 8, "liveSessions": 1}));
    assert_eq!(fresh_row["healthAt"], json!(now));
    assert_eq!(crate::placement::reach::row_unreachable(&fresh_row, now), None);

    // Pushed health without a separate healthAt falls back to lastSeenAt so book.pushed stays fresh.
    let hub_pushed = self::hub();
    let mut b_pushed = book();
    let d = b_pushed.daemons.iter_mut().find(|d| d.daemon_id == "d-b").unwrap();
    d.last_seen_at = now;
    d.health = Some(json!({"cpus": 12}));
    d.health_at = None;
    hub_pushed.apply_mesh_book(b_pushed, "person-1", Some("d-a"));
    let pushed_row = hub_pushed
        .mesh_book_hosts()
        .into_iter()
        .find(|r| r["name"] == "machine-b")
        .expect("machine-b row");
    assert_eq!(pushed_row["health"], json!({"cpus": 12}));
    assert_eq!(pushed_row["healthAt"], json!(now));

    // A genuinely offline hub peer (stale lastSeen) stays unreachable.
    let hub_offline = self::hub();
    let mut b_offline = book();
    let d = b_offline.daemons.iter_mut().find(|d| d.daemon_id == "d-b").unwrap();
    d.last_seen_at = now - 10 * 60_000;
    hub_offline.apply_mesh_book(b_offline, "person-1", Some("d-a"));
    hub_offline.hub_health.lock().unwrap().answered(
        "machine-b",
        Some(json!({"cpus": 8})),
        stale_at,
    );
    let offline_row = hub_offline
        .mesh_book_hosts()
        .into_iter()
        .find(|r| r["name"] == "machine-b")
        .expect("machine-b row");
    assert!(crate::placement::reach::row_unreachable(&offline_row, now).is_some());
}

/// `peers`' hub rows as `(name, state, where, lastSeen)`.
fn machines(hub: &Hub) -> Vec<(String, String, String, u64)> {
    let text = |row: &Value, key: &str| row[key].as_str().unwrap_or_default().to_owned();
    let mut rows: Vec<_> = hub
        .mesh_book_hosts()
        .iter()
        .map(|r| {
            assert_eq!(r["connected"], json!(r["state"] == "connected"), "{r}");
            (
                text(r, "name"),
                text(r, "state"),
                text(r, "where"),
                r["lastSeen"].as_u64().unwrap_or(0),
            )
        })
        .collect();
    rows.sort();
    rows
}

/// [`book`] without the daemon `id` and its chats: what the hub answers 30 s after it slept.
fn without(id: &str) -> AddressBook {
    let mut b = book();
    b.daemons.retain(|d| d.daemon_id != id);
    b.sessions.retain(|s| s.daemon_id != id);
    b
}

/// cmux#86695: a VM its host suspended for 89 s was gone from `host ls`. It stays, offline, takes
/// no work meanwhile, and is one connected row again once it is back.
#[tokio::test]
async fn a_machine_that_sleeps_stays_listed_as_offline_until_it_is_back() {
    let hub = hub();
    let own = |state: &str| ("machine-b".to_owned(), state.to_owned(), "device".to_owned(), 5);
    let ssh = ("ssh-box".to_owned(), "connected".to_owned(), "device".to_owned(), 5);
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert_eq!(machines(&hub), [own("connected"), ssh.clone()]);
    for _ in 0..3 {
        hub.apply_mesh_book(without("d-b"), "person-1", Some("d-a"));
        assert_eq!(machines(&hub), [own("offline"), ssh.clone()]);
    }
    let rows = hub.mesh_book_hosts();
    let asleep = rows.iter().find(|r| r["name"] == "machine-b").expect("listed");
    assert_eq!(crate::placement::peer_down(asleep).as_deref(), Some("not connected (offline)"));
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert_eq!(machines(&hub), [own("connected"), ssh]);
}

/// A machine asleep under its old name is not listed beside itself, whether it was renamed or its
/// name is up under another id; and nobody's machines outlive their sign-in.
#[tokio::test]
async fn an_offline_machine_is_never_a_second_row_nor_another_persons() {
    for (id, host) in [("d-b", "machine-new"), ("d-new", "machine-b")] {
        let hub = hub();
        hub.apply_mesh_book(book(), "person-1", Some("d-a"));
        hub.apply_mesh_book(without("d-b"), "person-1", Some("d-a"));
        let mut back = without("d-b");
        back.daemons.push(daemon(id, host, "person-1"));
        hub.apply_mesh_book(back, "person-1", Some("d-a"));
        let names: Vec<_> = machines(&hub).into_iter().map(|m| (m.0, m.1)).collect();
        let up = |name: &str| (name.to_owned(), "connected".to_owned());
        assert_eq!(names, [up(host), up("ssh-box")]);
    }

    let hub = hub();
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    hub.apply_mesh_book(without("d-b"), "person-1", Some("d-a"));
    hub.apply_mesh_book(book(), "person-2", Some("d-t"));
    assert_eq!(machines(&hub), [], "another person signed in");
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    hub.apply_mesh_book(without("d-b"), "person-1", Some("d-a"));
    hub.set_mesh_book(Default::default(), Vec::new());
    assert_eq!(machines(&hub), [], "signed out");
}

/// [`without`] `id`, from a hub that also says who sleeps: machine `id` does, if `asleep`.
fn sleeping(id: &str, asleep: bool, cloud: bool) -> AddressBook {
    let mut b = without(id);
    let was = book().daemons.into_iter().find(|d| d.daemon_id == id).filter(|_| asleep);
    b.asleep = Some(
        was.into_iter()
            .map(|d| BookAsleep {
                daemon_id: d.daemon_id,
                host: d.host,
                user: d.user,
                last_seen_at: d.last_seen_at,
                cloud,
            })
            .collect(),
    );
    b
}

/// [`book`] with machine-b as a Cloud machine.
fn with_cloud() -> AddressBook {
    let mut b = book();
    b.daemons.iter_mut().find(|d| d.daemon_id == "d-b").unwrap().cloud = true;
    b
}

/// A machine the hub lists as asleep stays, with its chats, however often it is read; also one
/// this daemon never saw awake, since its restart say.
#[tokio::test]
async fn a_machine_the_hub_says_sleeps_stays_with_its_chats() {
    for (cloud, awake, link) in [(true, with_cloud(), "paused"), (false, book(), "offline")] {
        let hub = hub();
        hub.apply_mesh_book(awake.clone(), "person-1", Some("d-a"));
        for _ in 0..3 {
            hub.apply_mesh_book(sleeping("d-b", true, cloud), "person-1", Some("d-a"));
            let rows = hub.mesh_book_hosts();
            let row = rows.iter().find(|r| r["name"] == "machine-b").expect("listed");
            assert_eq!((&row["link"], &row["state"]), (&json!(link), &json!("offline")));
            assert!(crate::peer_link::state_label(row, 5).starts_with(link), "{row}");
            assert!(chat(&hub, B_ID).is_some_and(|c| c["stale"] == true));
        }
        hub.apply_mesh_book(awake, "person-1", Some("d-a"));
        assert!(chat(&hub, B_ID).is_some_and(|c| c["stale"] == false));

        let fresh = self::hub();
        fresh.apply_mesh_book(sleeping("d-b", true, cloud), "person-1", Some("d-a"));
        assert!(machines(&fresh).iter().any(|m| m.0 == "machine-b" && m.1 == "offline"));
        let theirs = self::hub();
        theirs.apply_mesh_book(sleeping("d-b", true, cloud), "person-9", Some("d-9"));
        assert!(!machines(&theirs).iter().any(|m| m.0 == "machine-b"), "another person's");
    }
}

/// A machine in neither of the hub's lists was deleted: it is gone with its chats at the first
/// read, awake or asleep before. An install the hub never lists as asleep is kept.
#[tokio::test]
async fn a_machine_in_neither_list_is_gone_at_once() {
    for slept in [false, true] {
        let hub = hub();
        hub.apply_mesh_book(with_cloud(), "person-1", Some("d-a"));
        if slept {
            hub.apply_mesh_book(sleeping("d-b", true, true), "person-1", Some("d-a"));
            assert!(chat(&hub, B_ID).is_some());
        }
        hub.apply_mesh_book(sleeping("d-b", false, true), "person-1", Some("d-a"));
        assert!(!machines(&hub).iter().any(|m| m.0 == "machine-b"));
        assert_eq!(chat(&hub, B_ID), None);
    }

    const KEY: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
    let mut away = crate::hub::mesh_away::Away::default();
    let mut read = |listed: &[(&str, &str)]| {
        let daemons = listed.iter().map(|(id, host)| daemon(id, host, "person-1")).collect();
        let book = AddressBook { daemons, sessions: Vec::new(), asleep: Some(Vec::new()) };
        away.read(&book, "person-1", Some("d-a"), &|_| false);
        away.hosts().into_iter().collect::<Vec<_>>()
    };
    assert!(read(&[(KEY, "joined-mac"), ("inst_1", "signed-in-mac")]).is_empty());
    assert_eq!(read(&[]), ["signed-in-mac"]);
}

/// Two computers can have one name. The one that sleeps while its namesake is up is hidden from
/// the machine list, which is keyed by name, and keeps its chats; it is back when it wakes, and
/// `host rm` takes it out and leaves its namesake alone. On a hub that does not say who sleeps
/// it is the same.
#[tokio::test]
async fn a_sleeping_machine_whose_namesake_is_up_keeps_its_chats() {
    const NEW_ID: &str = "0198f2a4-0000-7000-8000-00000000000e";
    const NAME: &str = "machine-b/fix-login";
    let namesake = |mut b: AddressBook| {
        b.daemons.push(daemon("d-new", "machine-b", "person-1"));
        b.sessions.push(session(NEW_ID, "fix-login", "machine-b", "d-new", "ready"));
        b
    };
    let named = |hub: &Hub| -> Vec<(String, u64)> {
        let rows = hub.mesh_book_hosts();
        let b = rows.iter().filter(|r| r["name"] == "machine-b");
        b.map(|r| (r["state"].as_str().unwrap().into(), r["sessions"].as_u64().unwrap())).collect()
    };
    let stale = |hub: &Hub, id: &str| chat(hub, id).map(|c| c["stale"] == true);
    for silent in [sleeping("d-b", true, false), without("d-b")] {
        let hub = hub();
        hub.apply_mesh_book(book(), "person-1", Some("d-a"));
        for _ in 0..3 {
            hub.apply_mesh_book(namesake(silent.clone()), "person-1", Some("d-a"));
            assert_eq!(named(&hub), [("connected".to_owned(), 1)], "one row, its own chats");
            assert_eq!((stale(&hub, B_ID), stale(&hub, NEW_ID)), (Some(true), Some(false)));
        }
        assert_eq!(hub.mesh_book_resolve(NAME).as_deref(), Some(NEW_ID), "the live one");
        // Both asleep: still one row, and both keep their chats.
        let mut both = silent.clone();
        if let Some(asleep) = &mut both.asleep {
            asleep.push(BookAsleep {
                daemon_id: "d-new".into(),
                host: "machine-b".into(),
                user: "person-1".into(),
                last_seen_at: 6,
                cloud: false,
            });
        }
        hub.apply_mesh_book(both, "person-1", Some("d-a"));
        assert_eq!(named(&hub), [("offline".to_owned(), 2)]);
        assert_eq!((stale(&hub, B_ID), stale(&hub, NEW_ID)), (Some(true), Some(true)));
        // The first wakes, then sleeps beside its namesake again and is taken out.
        hub.apply_mesh_book(namesake(book()), "person-1", Some("d-a"));
        assert_eq!((stale(&hub, B_ID), stale(&hub, NEW_ID)), (Some(false), Some(false)));
        hub.apply_mesh_book(namesake(silent), "person-1", Some("d-a"));
        hub.remove_peer("machine-b").await.expect("the sleeping one");
        assert_eq!((stale(&hub, B_ID), stale(&hub, NEW_ID)), (None, Some(false)));
        assert_eq!(named(&hub), [("connected".to_owned(), 1)]);
    }
}

/// A Cloud machine deleted here leaves at once: the hub's lists are read then, and twice more
/// within seconds, not at the next heartbeat.
#[cfg(feature = "hub-carrier")]
#[tokio::test(start_paused = true)]
async fn a_cloud_machine_deleted_here_has_the_hub_read_at_once() {
    let hub = hub();
    let beat = Arc::new(crate::server::mesh_relay::Beat::new());
    *hub.mesh_beat.lock().unwrap() = Arc::downgrade(&beat);
    assert_eq!(beat.covers(), 0);
    hub.cloud_machine_deleted();
    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    assert_eq!(beat.covers(), 1, "at once");
    tokio::time::sleep(std::time::Duration::from_secs(20)).await;
    assert_eq!(beat.covers(), 3, "and not for ever");
}

/// A hub that does not say who sleeps: a Cloud machine leaves when it falls silent, as one deleted
/// would, and a person's own computer stays as offline.
#[tokio::test]
async fn a_hub_that_does_not_say_who_sleeps_keeps_own_computers_alone() {
    for (awake, stays) in [(with_cloud(), false), (book(), true)] {
        let hub = hub();
        hub.apply_mesh_book(awake, "person-1", Some("d-a"));
        hub.apply_mesh_book(without("d-b"), "person-1", Some("d-a"));
        assert_eq!(machines(&hub).iter().any(|m| m.0 == "machine-b"), stays);
        assert_eq!(chat(&hub, B_ID).is_some(), stays);
    }
}

/// The listed row of chat `id`, if any.
fn chat(hub: &Hub, id: &str) -> Option<Value> {
    hub.remote_sessions().into_iter().find(|r| r["sessionId"] == id)
}

/// The chats of a sleeping machine stay listed, as last known, for as long as it is, and are
/// live rows again with their old time once it is back. A chat closed on a machine that is up
/// still leaves at once.
#[tokio::test]
async fn a_sleeping_machines_chats_stay_listed_as_last_known() {
    let hub = hub();
    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    let before = chat(&hub, B_ID).expect("listed");
    assert_eq!((&before["stale"], &before["status"]), (&json!(false), &json!("running")));

    for _ in 0..3 {
        hub.apply_mesh_book(without("d-b"), "person-1", Some("d-a"));
        let asleep = chat(&hub, B_ID).expect("kept while its machine sleeps");
        assert_eq!(asleep["stale"], true, "{asleep}");
        assert_eq!(asleep["peerState"], "offline", "{asleep}");
        assert_eq!(asleep["status"], "unreachable", "{asleep}");
        assert_eq!(asleep["name"], before["name"]);
        assert_eq!(asleep["updatedAt"], before["updatedAt"]);
    }
    let row = hub.mesh_book_hosts().into_iter().find(|r| r["name"] == "machine-b").unwrap();
    assert_eq!(row["sessions"], 1);

    hub.apply_mesh_book(book(), "person-1", Some("d-a"));
    assert_eq!(chat(&hub, B_ID), Some(before), "as it was");
    let mut closed = book();
    closed.sessions.retain(|s| s.session_id != B_ID);
    hub.apply_mesh_book(closed, "person-1", Some("d-a"));
    assert_eq!(chat(&hub, B_ID), None, "closed on a machine that is up");
}

/// `host rm` takes a sleeping machine out with its chats, and it stays out while the hub still
/// lists it as asleep; awake again, both are back. A sign-out keeps neither.
#[tokio::test]
async fn a_sleeping_machine_leaves_with_its_chats_when_removed_or_signed_out() {
    let cloud = with_cloud();
    let hub = hub();
    hub.apply_mesh_book(cloud.clone(), "person-1", Some("d-a"));
    hub.apply_mesh_book(sleeping("d-b", true, true), "person-1", Some("d-a"));
    assert_eq!(machines(&hub)[0].2, "cloud");
    let row = hub.mesh_book_hosts().into_iter().find(|r| r["name"] == "machine-b").unwrap();
    assert_eq!((&row["link"], &row["state"]), (&json!("paused"), &json!("offline")));
    assert!(crate::peer_link::state_label(&row, 5).starts_with("paused (seen"), "{row}");
    assert!(chat(&hub, B_ID).is_some());
    hub.remove_peer("machine-b").await.expect("removed");
    assert_eq!(chat(&hub, B_ID), None);
    hub.apply_mesh_book(sleeping("d-b", true, true), "person-1", Some("d-a"));
    assert_eq!(machines(&hub).len(), 1, "it stays out");
    assert!(hub.remove_peer("machine-b").await.is_err(), "nothing left to remove");
    hub.apply_mesh_book(cloud, "person-1", Some("d-a"));
    assert!(chat(&hub, B_ID).is_some_and(|row| row["stale"] == false));

    hub.apply_mesh_book(sleeping("d-b", true, true), "person-1", Some("d-a"));
    hub.set_mesh_book(Default::default(), Vec::new());
    assert_eq!(chat(&hub, B_ID), None, "signed out");
}
