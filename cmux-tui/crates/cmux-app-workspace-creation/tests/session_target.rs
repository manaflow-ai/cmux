//! `session_target`: which chat `cmux agent open <session> [--host H]` binds, decided before any
//! workspace is made (Leo, 2026-12-08: "have me be able to see whichever sessions are runnign what,
//! evne if they're remote. our app should bea ble to handle the views").

use cmux_app_workspace_creation::ops::{PREFIX, call};
use cmux_app_workspace_creation::session_target::{
    SessionTarget, SessionTargetFacts, SessionTargetRefusal, TargetLane, session_target,
};
use serde_json::json;

fn lane(id: &str, name: &str, peer: Option<&str>) -> TargetLane {
    TargetLane {
        id: id.into(),
        name: name.into(),
        peer: peer.map(Into::into),
        ..TargetLane::default()
    }
}

/// This Mac (`this-mac`) runs `local-1`; peer-b runs `01a16a4d`; peer-c runs `01a256a9`, which
/// moved there from peer-b (peer-b's copy is closed, so it has no lane).
fn lanes() -> Vec<TargetLane> {
    vec![
        TargetLane {
            agent_session: Some("harness-1".into()),
            short_name: Some("cloud-demo".into()),
            ..lane("local-1", "claude/cloud-demo", None)
        },
        lane("01a16a4d", "peer-b/cx3-s10-dots", Some("peer-b")),
        lane("01a256a9", "peer-c/feed-codex", Some("peer-c")),
    ]
}

fn facts(session: &str, host: Option<&str>) -> SessionTargetFacts {
    SessionTargetFacts {
        session: session.into(),
        host: host.map(Into::into),
        local_host: Some("this-mac".into()),
        chief_host: None,
        lanes_live: true,
        lanes: lanes(),
        peers: vec![],
        local_names: vec!["This-Mac-Name".into()],
    }
}

fn open(session: &str, host: Option<&str>) -> SessionTarget {
    SessionTarget::Open { session: session.into(), host: host.map(Into::into) }
}

fn refusal(target: SessionTarget) -> SessionTargetRefusal {
    match target {
        SessionTarget::Refused { refusal, message } => {
            assert_eq!(message, refusal.message());
            refusal
        }
        other => panic!("not refused: {other:?}"),
    }
}

#[test]
fn a_peer_name_in_host_opens_that_peers_chat_as_a_remote_chat() {
    // The bug: `cmux agent open 01a16a4d --host peer-b` was refused ("runs on peer-b").
    for session in ["01a16a4d", "peer-b/01a16a4d", "cx3-s10-dots", "peer-b/cx3-s10-dots"] {
        assert_eq!(
            session_target(&facts(session, Some("peer-b"))),
            open("01a16a4d", None),
            "{session}"
        );
    }
}

#[test]
fn a_host_qualified_id_opens_that_hosts_chat() {
    assert_eq!(session_target(&facts("peer-b/01a16a4d", None)), open("01a16a4d", None));
    assert_eq!(session_target(&facts("peer-b/cx3-s10-dots", None)), open("01a16a4d", None));
    assert_eq!(session_target(&facts("this-mac/local-1", None)), open("local-1", Some("this-mac")));
}

#[test]
fn a_plain_peer_id_opens_its_one_live_copy() {
    assert_eq!(session_target(&facts("01a256a9", None)), open("01a256a9", None));
}

#[test]
fn an_id_asked_on_the_machine_it_moved_from_opens_its_live_copy() {
    // 01a256a9-c14e: closed on peer-b, live on peer-c.
    assert_eq!(session_target(&facts("01a256a9", Some("peer-b"))), open("01a256a9", None));
    assert_eq!(session_target(&facts("peer-b/01a256a9", None)), open("01a256a9", None));
}

#[test]
fn an_id_live_on_two_machines_is_refused_with_the_machines() {
    let mut twice = facts("01a25656", None);
    twice.lanes.push(lane("01a25656", "peer-a/a", Some("peer-a")));
    twice.lanes.push(lane("01a25656", "peer-b/b", Some("peer-b")));
    assert_eq!(
        refusal(session_target(&twice)),
        SessionTargetRefusal::AmbiguousHosts {
            session: "01a25656".into(),
            hosts: vec!["peer-a".into(), "peer-b".into()],
        }
    );
    let message = refusal(session_target(&twice)).message();
    assert!(message.contains("peer-a, peer-b") && message.contains("--host"), "{message}");
    // Choosing a machine binds its copy by the qualified id, which this Mac's acpmux routes.
    twice.host = Some("peer-b".into());
    assert_eq!(session_target(&twice), open("peer-b/01a25656", None));
    twice.host = None;
    twice.session = "peer-a/01a25656".into();
    assert_eq!(session_target(&twice), open("peer-a/01a25656", None));
}

#[test]
fn an_id_this_mac_runs_opens_here_even_when_a_peer_has_it_too() {
    let mut both = facts("local-1", None);
    both.lanes.push(lane("local-1", "peer-a/local-1", Some("peer-a")));
    assert_eq!(session_target(&both), open("local-1", None));
}

#[test]
fn a_host_that_is_no_peer_is_refused_naming_the_peers() {
    let mut asked = facts("anything", Some("not-a-peer"));
    asked.peers = vec!["peer-e".into()];
    let refused = refusal(session_target(&asked));
    assert_eq!(
        refused,
        SessionTargetRefusal::UnknownHost {
            host: "not-a-peer".into(),
            peers: vec!["peer-b".into(), "peer-c".into(), "peer-e".into()],
        }
    );
    assert!(refused.message().contains("peer-b, peer-c, peer-e"));
}

#[test]
fn a_peer_with_no_chat_or_two_of_that_name_is_refused() {
    assert_eq!(
        refusal(session_target(&facts("no-such-chat", Some("peer-b")))),
        SessionTargetRefusal::NoPeerSession {
            session: "no-such-chat".into(),
            peer: "peer-b".into()
        }
    );
    let mut twin = facts("cx3-s10-dots", Some("peer-b"));
    twin.lanes.push(lane("01a16a4e", "peer-b/cx3-s10-dots", Some("peer-b")));
    assert_eq!(
        refusal(session_target(&twin)),
        SessionTargetRefusal::AmbiguousPeerSession {
            session: "cx3-s10-dots".into(),
            peer: "peer-b".into()
        }
    );
    twin.session = "01a16a4e".into();
    assert_eq!(session_target(&twin), open("01a16a4e", None));
}

#[test]
fn this_macs_chat_opens_by_its_harness_id_or_name() {
    for host in [None, Some("this-mac")] {
        for session in ["local-1", "harness-1", "claude/cloud-demo", "cloud-demo"] {
            assert_eq!(
                session_target(&facts(session, host)),
                open("local-1", host),
                "{session} {host:?}"
            );
        }
    }
    let mut twin = facts("cloud-demo", None);
    twin.lanes.push(TargetLane {
        short_name: Some("cloud-demo".into()),
        ..lane("codex-1", "codex/cloud-demo", None)
    });
    assert_eq!(
        refusal(session_target(&twin)),
        SessionTargetRefusal::AmbiguousLocal { session: "cloud-demo".into() }
    );
    // A peer's name never answers for this Mac; nothing goes by it: opened as given.
    assert_eq!(session_target(&facts("feed-codex", None)), open("feed-codex", None));
}

#[test]
fn a_chief_host_stays_as_given() {
    assert_eq!(
        session_target(&facts("cloud-demo", Some("chief:0001"))),
        open("cloud-demo", Some("chief:0001"))
    );
    let mut chief = facts("s", Some("the-chief"));
    chief.chief_host = Some("the-chief".into());
    assert_eq!(session_target(&chief), open("s", Some("the-chief")));
}

#[test]
fn before_the_watch_lists_every_session_a_peer_chat_binds_by_its_qualified_id() {
    let mut down = facts("01a99999", Some("peer-d"));
    (down.lanes_live, down.lanes) = (false, vec![]);
    assert_eq!(session_target(&down), open("peer-d/01a99999", None));
    down.host = None;
    down.session = "cloud-demo".into();
    assert_eq!(session_target(&down), open("cloud-demo", None));
}

#[test]
fn a_host_naming_this_mac_opens_its_chat_here() {
    // `cmux agent open local-1 --host this-mac-name` run on that Mac: this Mac's chat, recorded
    // with this Mac's acpmux host, never a peer lookup or an unknown host.
    assert_eq!(
        session_target(&facts("local-1", Some("this-mac-name"))),
        open("local-1", Some("this-mac"))
    );
    assert_eq!(
        session_target(&facts("cloud-demo", Some("This-Mac-Name"))),
        open("local-1", Some("this-mac"))
    );
    assert_eq!(
        session_target(&facts("this-mac-name/local-1", None)),
        open("local-1", Some("this-mac"))
    );
    // A new session's id no lane lists yet still opens here.
    assert_eq!(
        session_target(&facts("fresh-id", Some("this-mac-name"))),
        open("fresh-id", Some("this-mac"))
    );
    // With this Mac's acpmux host not read yet, it still opens here, with no host.
    let mut unread = facts("local-1", Some("this-mac-name"));
    unread.local_host = None;
    assert_eq!(session_target(&unread), open("local-1", None));
}

#[test]
fn no_session_is_refused() {
    assert_eq!(refusal(session_target(&facts("  ", None))), SessionTargetRefusal::SessionRequired);
}

#[test]
fn the_op_answers_in_the_apps_wire_shape() {
    let request = json!({
        "session": "01a16a4d", "host": "peer-b", "localHost": "this-mac", "lanesLive": true,
        "lanes": [{"id": "01a16a4d", "name": "peer-b/cx3-s10-dots", "peer": "peer-b"}],
    });
    let reply = call(&format!("{PREFIX}session_target"), request)
        .unwrap_or_else(|_| panic!("session_target op"));
    assert_eq!(reply, json!({"kind": "open", "session": "01a16a4d", "host": null}));
    let refused = call(
        &format!("{PREFIX}session_target"),
        json!({"session": "x", "host": "nope", "lanesLive": true}),
    )
    .unwrap_or_else(|_| panic!("session_target op"));
    assert_eq!(refused["kind"], "refused");
    assert_eq!(refused["refusal"]["kind"], "unknownHost");
}
