//! RFD 0170 phase 1 team navigator, picker and Session Info RPCs through the daemon dispatcher.

use super::*;
use crate::hub::TeamView;
use crate::mesh::{AddressBook, BookDaemon, BookSession};
use cmux_sync::presence::Status;
use cmux_team_messaging::navigator::SessionEntry;
use cmux_team_messaging::presence::Participant;
use cmux_team_messaging::{
    Grants, Principal, PrincipalKind, RootKind, Space, SpaceKind, Team, Thread, ThreadState,
};
use std::collections::BTreeMap;
use std::time::Instant;

const TEAM: &str = "team_1";
const ME: &str = "user_me";
const PEER: &str = "user_peer";

fn book() -> AddressBook {
    let daemon = |id: &str, user: &str| BookDaemon {
        daemon_id: id.into(),
        host: format!("{id}-host"),
        user: user.into(),
        last_seen_at: 1,
        ..Default::default()
    };
    let session = |id: &str, daemon: &str, name: &str, state: &str| BookSession {
        name: name.into(),
        session_id: id.into(),
        host: format!("{daemon}-host"),
        daemon_id: daemon.into(),
        harness: "claude".into(),
        state: state.into(),
        ..BookSession::default()
    };
    AddressBook {
        daemons: vec![daemon("d_me", ME), daemon("d_peer", PEER)],
        sessions: vec![
            session(OWN, "d_me", "reader", "working"),
            session(OTHER, "d_peer", "reviewer", "idle"),
        ],
    }
}

fn seeded(enabled: bool) -> Arc<Hub> {
    let (hub, _) = setup(enabled);
    assert!(hub.apply_team_book(TEAM, Some(ME), &book()));
    hub
}

#[tokio::test]
async fn directory_rpcs_are_gated_by_team_messaging() {
    let hub = seeded(false);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    for m in [method::MUX_TEAM_NAVIGATOR, method::MUX_TEAM_PICK, method::MUX_TEAM_SESSION_INFO] {
        let refused = owner.call(m, json!({"sessionId": OWN})).await;
        assert_eq!(refused["error"]["data"]["reason"], "team_messaging_disabled", "{refused}");
    }
}

#[tokio::test]
async fn directory_rpcs_wait_for_the_first_address_book() {
    let (hub, _) = setup(true);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let reply = owner.call(method::MUX_TEAM_NAVIGATOR, json!({})).await;
    assert_eq!(reply["error"]["data"]["reason"], "team_directory_unavailable", "{reply}");
}

#[tokio::test]
async fn navigator_lists_the_team_space_with_who_is_live() {
    let hub = seeded(true);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let nav = owner.call(method::MUX_TEAM_NAVIGATOR, json!({"query": "review"})).await;
    let nav = &nav["result"];
    assert_eq!(nav["generation"], 1, "{nav}");
    assert_eq!(nav["teams"][0]["id"], TEAM, "{nav}");
    assert_eq!(nav["teams"][0]["current"], true);
    let space = &nav["spaces"][0];
    assert_eq!(space["id"], format!("team:{TEAM}"));
    assert_eq!(space["kind"], "team");
    let people: Vec<&str> = space["people"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["principalId"].as_str().unwrap())
        .collect();
    assert_eq!(people, [ME, PEER]);
    let reader = space["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["principalId"] == format!("agent:{OWN}"))
        .unwrap();
    assert_eq!(reader["working"], true, "{space}");
    assert!(
        nav["hits"].as_array().unwrap().iter().any(|h| h["id"] == format!("agent:{OTHER}")),
        "search finds the reviewer agent: {nav}"
    );
}

#[tokio::test]
async fn pick_answers_camel_case_candidates_and_resolves_a_handle() {
    let hub = seeded(true);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let picked = owner.call(method::MUX_TEAM_PICK, json!({"query": "@reviewer"})).await;
    let picked = &picked["result"];
    assert_eq!(picked["resolved"], json!([format!("agent:{OTHER}")]), "{picked}");
    let agent = picked["candidates"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["id"] == format!("agent:{OTHER}"))
        .unwrap_or_else(|| panic!("{picked}"));
    assert_eq!(agent["kind"], "agent");
    assert_eq!(agent["owner"], PEER, "{agent}");
    assert_eq!(agent["sessionId"], OTHER);
    assert_eq!(agent["spaceId"], format!("team:{TEAM}"));
    assert!(agent.get("wakeAllowed").is_some(), "{agent}");

    let all = owner.call(method::MUX_TEAM_PICK, json!({"limit": 1})).await;
    assert_eq!(all["result"]["candidates"].as_array().unwrap().len(), 1, "{all}");
}

#[tokio::test]
async fn an_agent_connection_picks_as_its_own_agent() {
    let hub = seeded(true);
    let mut agent = Rpc::connect(&hub, Origin::Local, Some((OWN, true))).await;
    let picked = agent.call(method::MUX_TEAM_PICK, json!({"query": ""})).await;
    let ids: Vec<&str> = picked["result"]["candidates"]
        .as_array()
        .unwrap_or_else(|| panic!("{picked}"))
        .iter()
        .map(|c| c["id"].as_str().unwrap())
        .collect();
    assert!(ids.contains(&ME), "{picked}");
    // A session the book does not list has no principal to speak as.
    let view = hub.team_view().unwrap();
    assert!(view.viewer(false, Some("not-in-book")).is_none());
    assert_eq!(view.viewer(false, Some(OWN)).unwrap().id, format!("agent:{OWN}"));
    assert_eq!(view.viewer(true, Some(OWN)).unwrap().id, ME);
}

#[tokio::test]
async fn session_info_projects_the_owner_and_room() {
    let hub = seeded(true);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let info = owner.call(method::MUX_TEAM_SESSION_INFO, json!({"sessionId": OWN})).await;
    let info = &info["result"];
    assert_eq!(info["teamId"], TEAM, "{info}");
    assert_eq!(info["ownerId"], ME, "{info}");
    assert_eq!(info["standing"], "owner", "{info}");
    assert_eq!(info["spaceKind"], "team");
    assert!(info["actions"].as_array().is_some_and(|a| !a.is_empty()), "{info}");

    let missing = owner.call(method::MUX_TEAM_SESSION_INFO, json!({})).await;
    assert!(missing["error"]["message"].as_str().unwrap().contains("sessionId"), "{missing}");
}

#[test]
fn the_same_book_keeps_the_snapshot() {
    let (hub, _) = setup(true);
    assert!(hub.apply_team_book(TEAM, Some(ME), &book()));
    let first = hub.team_view().unwrap();
    assert!(!hub.apply_team_book(TEAM, Some(ME), &book()), "an unchanged book is not a rebuild");
    assert!(Arc::ptr_eq(&first, &hub.team_view().unwrap()));
    let mut changed = book();
    changed.sessions[1].state = "working".into();
    assert!(hub.apply_team_book(TEAM, Some(ME), &changed));
    assert_eq!(hub.team_view().unwrap().generation, first.generation + 1);
}

/// The phase-1 surfaces scale (`cmux-team-messaging/tests/surfaces.rs`): 1000 people and 1000
/// agents, 200 spaces of about 300 members, 5000 recent threads, a third of everyone live.
#[allow(clippy::field_reassign_with_default)] // `TeamView`'s index fields are private to the hub.
fn surfaces_scale() -> TeamView {
    let principal = |id: String, kind: PrincipalKind, owner: Option<String>| Principal {
        handle: id.clone(),
        display_name: format!("Name {id}"),
        team_id: TEAM.into(),
        session_id: (kind == PrincipalKind::Agent).then(|| format!("s{id}")),
        harness: (kind == PrincipalKind::Agent).then(|| "claude".into()),
        owner_person_id: owner,
        model: None,
        host_id: None,
        capabilities: Grants::all(),
        via: None,
        kind,
        id,
    };
    let mut principals: Vec<Principal> =
        (0..1000).map(|i| principal(format!("p{i}"), PrincipalKind::Person, None)).collect();
    principals.extend(
        (0..1000).map(|i| principal(format!("a{i}"), PrincipalKind::Agent, Some(format!("p{i}")))),
    );
    principals[0].id = ME.into();
    principals[0].handle = ME.into();
    let ids: Vec<String> = principals.iter().map(|p| p.id.clone()).collect();
    let spaces: Vec<Space> = (0..200)
        .map(|s| {
            let mut members: Vec<String> =
                (0..300).map(|k| ids[(s * 37 + k * 7) % ids.len()].clone()).collect();
            members.push(ME.into());
            members.sort();
            members.dedup();
            Space {
                id: format!("space{s}"),
                team_id: TEAM.into(),
                kind: if s % 10 == 0 { SpaceKind::Pair } else { SpaceKind::Project },
                title: format!("Space {s}"),
                members,
                agent_policy: BTreeMap::new(),
                notification_policy: BTreeMap::new(),
            }
        })
        .collect();
    let threads: Vec<Thread> = (0..5000)
        .map(|t| Thread {
            id: format!("thread{t}"),
            space_id: format!("space{}", t % 200),
            root_kind: RootKind::Message,
            subject: format!("Subject {t}"),
            participants: vec![ME.into(), ids[(t * 13) % ids.len()].clone()],
            linked_rfd_ids: Vec::new(),
            linked_session_ids: vec![format!("sa{}", t % 1000)],
            revision: t as u64,
            state: ThreadState::Open,
        })
        .collect();
    let here: BTreeMap<String, Vec<Participant>> = spaces
        .iter()
        .map(|s| {
            let live = s
                .members
                .iter()
                .enumerate()
                .filter(|(i, _)| i % 3 == 0)
                .map(|(_, id)| Participant {
                    principal_id: id.clone(),
                    kind: if id.starts_with('a') {
                        PrincipalKind::Agent
                    } else {
                        PrincipalKind::Person
                    },
                    name: format!("Name {id}"),
                    status: Status::Active,
                    working: false,
                })
                .collect();
            (s.id.clone(), live)
        })
        .collect();
    let sessions = (0..1000)
        .map(|i| SessionEntry {
            id: format!("sa{i}"),
            title: format!("Session {i}"),
            space_id: format!("space{}", i % 200),
        })
        .collect();
    let mut view = TeamView::default();
    view.team_id = TEAM.into();
    view.person_id = Some(ME.into());
    view.teams = vec![Team {
        id: TEAM.into(),
        name: "Team".into(),
        members: ids,
        spaces: spaces.iter().map(|s| s.id.clone()).collect(),
        integrations: Vec::new(),
        policy: Grants::all(),
        customization: BTreeMap::new(),
        admins: Vec::new(),
    }];
    view.unread = threads.iter().step_by(4).map(|t| (t.id.clone(), 1)).collect();
    view.spaces = spaces;
    view.principals = principals;
    view.threads = threads;
    view.here = here;
    view.sessions = sessions;
    view.indexed()
}

fn percentile(sorted: &[Duration], p: f64) -> Duration {
    sorted[((sorted.len() as f64 * p).ceil() as usize).saturating_sub(1).min(sorted.len() - 1)]
}

/// Duress: picker, navigator and Session Info latency through the RPC at the surfaces scale.
/// `cargo test --release -p acpmux directory_rpcs_at_surfaces_scale -- --ignored --nocapture`
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "duress measurement; run in release"]
async fn directory_rpcs_at_surfaces_scale() {
    let (hub, _) = setup(true);
    let built = Instant::now();
    hub.set_team_view(surfaces_scale());
    eprintln!("publish (index) once: {:?}", built.elapsed());
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let queries = ["", "n", "na", "nam", "name", "name 4", "name 42", "@a42", "space 1", "subj"];
    let calls: [(&str, Box<dyn Fn(usize) -> Value>); 3] = [
        (method::MUX_TEAM_PICK, Box::new(|i| json!({"query": queries[i % queries.len()]}))),
        (method::MUX_TEAM_NAVIGATOR, Box::new(|i| json!({"query": queries[i % queries.len()]}))),
        (
            method::MUX_TEAM_SESSION_INFO,
            Box::new(|i| json!({"sessionId": format!("sa{}", i % 1000)})),
        ),
    ];
    for (m, params) in &calls {
        for i in 0..20 {
            let warm = owner.call(m, params(i)).await;
            assert!(warm.get("error").is_none(), "{warm}");
        }
        let mut took = Vec::new();
        for i in 0..400 {
            let t = Instant::now();
            let reply = owner.call(m, params(i)).await;
            took.push(t.elapsed());
            assert!(reply.get("error").is_none(), "{reply}");
        }
        took.sort();
        eprintln!(
            "{m}: p50 {:?} p95 {:?} max {:?} (n={})",
            percentile(&took, 0.50),
            percentile(&took, 0.95),
            took.last().unwrap(),
            took.len()
        );
    }
}

// RFD 0170 phase 4: customization and `Open in cmux` (`team_settings.rs`).

#[tokio::test]
async fn settings_rpcs_are_gated_by_team_messaging() {
    let hub = seeded(false);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    for m in [method::MUX_TEAM_CUSTOMIZATION, method::MUX_TEAM_CUSTOMIZE, method::MUX_TEAM_HANDOFF]
    {
        let refused = owner.call(m, json!({})).await;
        assert_eq!(refused["error"]["data"]["reason"], "team_messaging_disabled", "{refused}");
    }
}

#[tokio::test]
async fn a_person_sets_their_own_choices_and_the_page_answers_them() {
    let hub = seeded(true);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let page = owner.call(method::MUX_TEAM_CUSTOMIZATION, json!({})).await;
    let page = &page["result"];
    assert_eq!(page["teamId"], TEAM, "{page}");
    assert_eq!(page["canEditPerson"], true);
    assert_eq!(page["canEditTeam"], false, "the book's team names no admins");
    assert_eq!(page["spaces"][0]["id"], format!("team:{TEAM}"));

    let label = json!({"agentLabels": {(format!("agent:{OTHER}")): "Reviewer"}, "notify": "muted"});
    let set = owner
        .call(method::MUX_TEAM_CUSTOMIZE, json!({"scope": "person", "customization": label}))
        .await;
    let set = &set["result"];
    assert_eq!(set["effective"]["notify"], "muted", "{set}");
    let other = set["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"] == format!("agent:{OTHER}"))
        .unwrap_or_else(|| panic!("{set}"));
    assert_eq!(other["shownAs"], "Reviewer (@reviewer)", "{other}");

    // The team's choices are its admins'.
    let team =
        owner.call(method::MUX_TEAM_CUSTOMIZE, json!({"scope": "team", "customization": {}})).await;
    assert_eq!(team["error"]["data"]["reason"], "customization_not_admin", "{team}");
    // Nothing about access changed: the directory answers as before.
    let nav = owner.call(method::MUX_TEAM_NAVIGATOR, json!({})).await;
    assert_eq!(nav["result"]["generation"], 1, "{nav}");
}

#[tokio::test]
async fn an_agent_reads_its_owners_choices_and_never_writes() {
    let hub = seeded(true);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let muted = json!({"scope": "person", "customization": {"notify": "digest"}});
    assert!(owner.call(method::MUX_TEAM_CUSTOMIZE, muted).await.get("error").is_none());
    let mut agent = Rpc::connect(&hub, Origin::Local, Some((OWN, true))).await;
    let page = agent.call(method::MUX_TEAM_CUSTOMIZATION, json!({})).await;
    assert_eq!(page["result"]["effective"]["notify"], "digest", "{page}");
    assert_eq!(page["result"]["canEditPerson"], false);
    let write = agent
        .call(method::MUX_TEAM_CUSTOMIZE, json!({"scope": "person", "customization": {}}))
        .await;
    assert_eq!(write["error"]["data"]["reason"], "customization_person_only", "{write}");
    let bind = agent
        .call(
            method::MUX_TEAM_HANDOFF,
            json!({"op": "bind", "slack": {"kind": "slackThread", "source": "slack", "id": "T/C/1.0"},
                   "thread": {"kind": "thread", "source": "cmux", "id": "t1"}}),
        )
        .await;
    assert!(bind.get("error").is_some(), "{bind}");
}

#[tokio::test]
async fn open_in_cmux_resolves_an_unbound_slack_thread_and_skips_cmux_echoes() {
    let hub = seeded(true);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let msg = json!({"workspace": "T1", "channel": "C1", "ts": "1.0"});
    let open = owner.call(method::MUX_TEAM_HANDOFF, json!({"message": msg})).await;
    assert_eq!(open["result"]["handoff"], "unbound", "{open}");
    let echo = json!({"workspace": "T1", "channel": "C1", "ts": "2.0", "threadTs": "1.0", "origin": "cmux"});
    let open = owner.call(method::MUX_TEAM_HANDOFF, json!({"message": echo})).await;
    assert_eq!(open["result"]["handoff"], "echo", "{open}");
    let bad = owner.call(method::MUX_TEAM_HANDOFF, json!({"op": "delete"})).await;
    assert_eq!(bad["error"]["code"], -32602, "{bad}");
}

/// The settings page through the RPC: bytes and latency at the surfaces scale.
/// `cargo test --release -p acpmux settings_page_at_surfaces_scale -- --ignored --nocapture`
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "duress measurement; run in release"]
async fn settings_page_at_surfaces_scale() {
    let (hub, _) = setup(true);
    hub.set_team_view(surfaces_scale());
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let pins: Vec<String> = (0..64).map(|i| format!("space{}", i * 3)).collect();
    let set = owner
        .call(
            method::MUX_TEAM_CUSTOMIZE,
            json!({"scope": "person", "customization": {"spacesFirst": pins, "composeMode": "wake"}}),
        )
        .await;
    assert!(set.get("error").is_none(), "{set}");
    let mut took = Vec::new();
    let mut bytes = 0;
    for i in 0..420 {
        let t = Instant::now();
        let reply = owner.call(method::MUX_TEAM_CUSTOMIZATION, json!({})).await;
        let d = t.elapsed();
        assert!(reply.get("error").is_none(), "{reply}");
        if i >= 20 {
            took.push(d);
            bytes = serde_json::to_vec(&reply["result"]).unwrap().len();
        }
    }
    took.sort();
    eprintln!(
        "{}: {bytes} bytes, p50 {:?} p95 {:?} p99 {:?} max {:?} (n={})",
        method::MUX_TEAM_CUSTOMIZATION,
        percentile(&took, 0.50),
        percentile(&took, 0.95),
        percentile(&took, 0.99),
        took.last().unwrap(),
        took.len()
    );
}

#[tokio::test]
async fn doc_rpcs_are_gated_by_team_messaging() {
    let hub = seeded(false);
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    for m in [method::MUX_TEAM_DOCS, method::MUX_TEAM_DOC] {
        let refused = owner.call(m, json!({})).await;
        assert_eq!(refused["error"]["data"]["reason"], "team_messaging_disabled", "{refused}");
    }
}

#[tokio::test]
async fn a_doc_is_created_suggested_into_and_accepted_through_the_rpc() {
    let hub = seeded(true);
    let space = format!("team:{TEAM}");
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let created = owner
        .call(
            method::MUX_TEAM_DOC,
            json!({"create": {"title": "Plan", "spaceId": space, "sessionId": OWN, "body": "hello"}}),
        )
        .await;
    let page = &created["result"];
    assert_eq!(page["access"], "open", "{created}");
    assert_eq!(page["isOwner"], true, "{page}");
    assert_eq!(page["body"], "hello", "{page}");
    assert_eq!(page["generation"], 1, "{page}");
    let id = page["id"].as_str().unwrap().to_owned();
    let revision = page["revision"].clone();

    let listed = owner.call(method::MUX_TEAM_DOCS, json!({"sessionId": OWN})).await;
    assert_eq!(listed["result"]["docs"][0]["id"], id, "{listed}");

    let opened = owner
        .call(
            method::MUX_TEAM_DOC,
            json!({"docId": id, "action": {"action": "open", "connId": "c1", "knownRevision": revision}}),
        )
        .await;
    assert!(opened["result"].get("body").is_none(), "known revision: {opened}");
    assert_eq!(opened["result"]["viewers"].as_array().unwrap().len(), 1, "{opened}");

    let edit = json!({"at": 5, "delete": 0, "insert": " world"});
    let proposed = owner
        .call(
            method::MUX_TEAM_DOC,
            json!({"docId": id, "action": {"action": "propose", "updateId": "u1", "baseRevision": revision, "edit": edit}}),
        )
        .await;
    let suggestion = &proposed["result"]["suggestions"][0];
    assert_eq!(suggestion["canAccept"], true, "{proposed}");
    let sid = suggestion["id"].clone();
    let accepted = owner
        .call(
            method::MUX_TEAM_DOC,
            json!({"docId": id, "action": {"action": "accept", "updateId": "u2", "suggestionId": sid}}),
        )
        .await;
    assert_eq!(accepted["result"]["body"], "hello world", "{accepted}");

    let missing = owner.call(method::MUX_TEAM_DOC, json!({"docId": "doc-404"})).await;
    assert_eq!(missing["error"]["data"]["reason"], "doc_not_visible", "{missing}");
    let bad =
        owner.call(method::MUX_TEAM_DOC, json!({"docId": id, "action": {"action": "nope"}})).await;
    assert_eq!(bad["error"]["data"]["reason"], "doc_bad_param", "{bad}");
}

#[tokio::test]
async fn an_agent_without_a_grant_sees_the_doc_locked_and_can_ask() {
    let hub = seeded(true);
    let space = format!("team:{TEAM}");
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let created = owner
        .call(
            method::MUX_TEAM_DOC,
            json!({"create": {"title": "Plan", "spaceId": space, "sessionId": OWN, "body": "x"}}),
        )
        .await;
    let id = created["result"]["id"].as_str().unwrap_or_else(|| panic!("{created}")).to_owned();
    let mut agent = Rpc::connect(&hub, Origin::Local, Some((OTHER, true))).await;
    let page = agent.call(method::MUX_TEAM_DOC, json!({"docId": id})).await;
    let page = &page["result"];
    // The peer's agent is in the team space; with no grant the page is locked, never the body.
    assert_eq!(page["access"], "locked", "{page}");
    assert!(page.get("body").is_none(), "{page}");
    if page["canRequest"] == true {
        let asked = agent
            .call(method::MUX_TEAM_DOC, json!({"docId": id, "action": {"action": "request"}}))
            .await;
        assert_eq!(asked["result"]["requested"], true, "{asked}");
        let mine = owner.call(method::MUX_TEAM_DOC, json!({"docId": id})).await;
        assert_eq!(mine["result"]["requests"].as_array().unwrap().len(), 1, "{mine}");
    }
}

/// Duress: the document page (open with a lease and a known revision, so a poll), a suggestion
/// and the list, through the RPC at the surfaces scale with 64 documents and 32 suggestions open.
/// `cargo test --release -p acpmux doc_rpcs_at_surfaces_scale -- --ignored --nocapture`
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "duress measurement; run in release"]
async fn doc_rpcs_at_surfaces_scale() {
    let (hub, _) = setup(true);
    hub.set_team_view(surfaces_scale());
    let mut owner = Rpc::connect(&hub, Origin::Local, None).await;
    let body = "lorem ipsum dolor sit amet ".repeat(4000);
    let mut ids = Vec::new();
    for d in 0..64 {
        let created = owner
            .call(
                method::MUX_TEAM_DOC,
                json!({"create": {"title": format!("Doc {d}"), "spaceId": format!("space{}", d % 200),
                    "threadId": format!("thread{d}"), "body": body}}),
            )
            .await;
        let id = created["result"]["id"].as_str().unwrap_or_else(|| panic!("{created}")).to_owned();
        ids.push((id, created["result"]["revision"].clone()));
    }
    for (u, (id, rev)) in ids.iter().take(1).cycle().take(32).enumerate() {
        let edit = json!({"at": u, "delete": 0, "insert": "x"});
        let s = owner
            .call(
                method::MUX_TEAM_DOC,
                json!({"docId": id, "action": {"action": "propose", "updateId": format!("w{u}"), "baseRevision": rev, "edit": edit}}),
            )
            .await;
        assert!(s.get("error").is_none(), "{s}");
    }
    let calls: [(&str, Box<dyn Fn(usize) -> Value>); 3] = [
        (
            "poll",
            Box::new(|i| {
                let (id, rev) = &ids[if i % 4 == 0 { 0 } else { i % ids.len() }];
                json!({"docId": id, "action": {"action": "open", "connId": format!("c{}", i % 4), "knownRevision": rev}})
            }),
        ),
        (
            "propose",
            Box::new(|i| {
                let (id, rev) = &ids[i % ids.len()];
                json!({"docId": id, "action": {"action": "propose", "updateId": format!("d{i}"), "baseRevision": rev,
                    "edit": {"at": 0, "delete": 0, "insert": "y"}}})
            }),
        ),
        ("list", Box::new(|i| json!({"spaceId": format!("space{}", i % 64)}))),
    ];
    for (name, params) in &calls {
        let m = if *name == "list" { method::MUX_TEAM_DOCS } else { method::MUX_TEAM_DOC };
        for i in 0..20 {
            let warm = owner.call(m, params(i)).await;
            assert!(warm.get("error").is_none(), "{warm}");
        }
        let mut took = Vec::new();
        for i in 20..420 {
            let t = Instant::now();
            let reply = owner.call(m, params(i)).await;
            took.push(t.elapsed());
            assert!(reply.get("error").is_none(), "{reply}");
        }
        took.sort();
        eprintln!(
            "{m} {name}: p50 {:?} p95 {:?} max {:?} (n={})",
            percentile(&took, 0.50),
            percentile(&took, 0.95),
            took[took.len() - 1],
            took.len()
        );
    }
}
