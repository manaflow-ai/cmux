//! Machines that sleep, and their chats (`mesh_away.rs`), read from the hub's book.

use super::*;
use crate::mesh::BookAsleep;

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
    let mut away = mesh_away::Away::default();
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
