use super::*;

fn machine(id: &str, status: &str) -> Machine {
    Machine { id: id.into(), title: format!("{id} box"), status: status.into() }
}

fn chat() -> Chat {
    Chat {
        offered: true,
        started: true,
        machines: vec![
            machine("a", "running"),
            machine("b", "stopped"),
            machine("c", "failed"),
            machine("d", "deleting"),
        ],
        ..Chat::default()
    }
}

fn ids(targets: &[Target]) -> Vec<&str> {
    targets.iter().map(|target| target.id.as_str()).collect()
}

#[test]
fn a_chat_of_this_mac_lists_every_live_cloud_machine() {
    let targets = targets(&chat());
    assert_eq!(ids(&targets), ["a", "b"]);
    assert_eq!(targets[1].status, "stopped");
    assert_eq!(targets[0].kind, "cloud");
}

#[test]
fn a_cloud_chat_lists_this_mac_first_and_never_its_own_machine() {
    let chat = Chat { running: Some("a".into()), moved_here: true, back_home: true, ..chat() };
    let targets = targets(&chat);
    assert_eq!(ids(&targets), ["local", "b"]);
    assert_eq!((targets[0].kind, targets[0].label.as_str()), ("local", ""));
}

#[test]
fn a_cloud_chat_that_cannot_come_back_lists_only_machines() {
    let chat = Chat { running: Some("b".into()), moved_here: true, ..chat() };
    assert_eq!(ids(&targets(&chat)), ["a"]);
}

#[test]
fn nothing_moves_unstarted_chief_unloaded_or_elsewhere() {
    for chat in [
        Chat { started: false, ..chat() },
        Chat { chief: true, ..chat() },
        Chat { offered: false, ..chat() },
        Chat { elsewhere: true, ..chat() },
        Chat { running: Some("a".into()), back_home: true, ..chat() },
    ] {
        assert!(targets(&chat).is_empty(), "{chat:?}");
    }
}

fn ssh_machine(id: &str, names: &[&str]) -> SshMachine {
    SshMachine {
        id: id.into(),
        title: String::new(),
        online: true,
        names: names.iter().map(|n| (*n).into()).collect(),
        ..SshMachine::default()
    }
}

/// Leo's Macs only (RFD 0292): a machine whose daemon says it is not a Mac, or that it takes no
/// agent sessions (a CI server), is never a Move row, even when a second entry names it; a
/// row says it is live.
#[test]
fn only_macs_that_take_agent_sessions_are_move_rows() {
    let mac =
        |id: &str, name: &str| SshMachine { os: Some("macos".into()), ..ssh_machine(id, &[name]) };
    let chat = Chat {
        offered: false,
        started: true,
        ssh: vec![
            mac("peer:mac-b", "mac-b"),
            SshMachine { os: Some("linux".into()), ..ssh_machine("ssh-ci", &["ci-1"]) },
            SshMachine { agent_sessions: Some(false), ..mac("peer:mini", "mini") },
            mac("peer:mac-c", "mac-c"),
            SshMachine { agent_sessions: Some(false), ..ssh_machine("ssh:mac-c", &["mac-c"]) },
            ssh_machine("ssh-unknown", &["box"]),
        ],
        ..Chat::default()
    };
    let targets = targets(&chat);
    assert_eq!(ids(&targets), ["peer:mac-b", "ssh-unknown"]);
    assert!(targets.iter().all(|t| t.status == LIVE), "{targets:?}");
    assert!(takes_moved_chats(&SshMachine { os: Some("Darwin".into()), ..SshMachine::default() }));
}

#[test]
fn an_ssh_machine_without_a_title_is_labelled_by_its_first_name() {
    let chat =
        Chat { offered: false, ssh: vec![ssh_machine("ssh-a", &["a.example", "a"])], ..chat() };
    let targets = targets(&chat);
    assert_eq!((ids(&targets), targets[0].label.as_str()), (vec!["ssh-a"], "a.example"));
}

#[test]
fn a_peer_is_matched_by_name_before_url_and_any_case() {
    let machine = ssh_machine("ssh-a", &["A.example."]);
    let peers = [
        Peer { name: "other".into(), url: "ssh://me@a.example".into() },
        Peer { name: "a.example".into(), url: "ssh://elsewhere".into() },
    ];
    assert_eq!(peer_of(&machine, &peers), Some("a.example"));
    assert_eq!(peer_of(&machine, &peers[..1]), Some("other"));
    assert_eq!(peer_of(&machine, &[]), None);
}

/// Mac to Mac needs no Cloud (Leo, 2026-12-08: "we have cloud feature flagged and therefore move to cloud feature
/// flagged but theres' nothing stopping us in anything yet"): signed out, a chat of this Mac lists every connected Mac
/// and Linux host its acpmux reaches, never one that is down, and each one moves through acpmux's own transfer.
#[test]
fn signed_out_a_chat_of_this_mac_lists_every_connected_mac() {
    let chat = Chat {
        offered: false,
        started: true,
        ssh: vec![
            ssh_machine("peer:mac-b", &["mac-b"]),
            SshMachine { online: false, ..ssh_machine("peer:mac-a", &["mac-a"]) },
            ssh_machine("ssh-linux", &["linux-box"]),
        ],
        ..Chat::default()
    };
    let targets = targets(&chat);
    assert_eq!(ids(&targets), ["peer:mac-b", "ssh-linux"]);
    assert!(targets.iter().all(|t| t.kind == "ssh" && t.action == action::SSH_MOVE), "{targets:?}");
}

/// A chat another Mac runs (shown here through its peer) lists this Mac first, then the other Macs, never its own.
#[test]
fn signed_out_a_chat_of_another_mac_lists_this_mac_and_the_others() {
    let chat = Chat {
        offered: false,
        started: true,
        session: Some("mac-a/chat-a".into()),
        ssh: vec![ssh_machine("peer:mac-a", &["mac-a"]), ssh_machine("peer:mac-b", &["mac-b"])],
        ..Chat::default()
    };
    let targets = targets(&chat);
    assert_eq!(ids(&targets), ["local", "peer:mac-b"]);
    assert!(targets.iter().all(|t| t.action == action::SSH_MOVE), "{targets:?}");
}

/// Signed in, the same chat lists Cloud's machines first and the Macs after them: one menu.
#[test]
fn signed_in_the_macs_follow_the_cloud_machines() {
    let chat = Chat { ssh: vec![ssh_machine("peer:mac-b", &["mac-b"])], ..chat() };
    let targets = targets(&chat);
    assert_eq!(ids(&targets), ["a", "b", "peer:mac-b"]);
    assert_eq!(targets[2].action, action::SSH_MOVE);
}

/// A second Mac on the same account is a hub machine, not an ssh peer: `machine ls` lists it `via hub`
/// with no url. Move to <that Mac> resolved no peer for it ("That chat can't move to that machine now.",
/// pair-e2e move leg, cmux run 48440400702), so no Mac-to-Mac move over the hub ever ran from the app.
#[test]
fn a_hub_mac_with_no_url_is_a_move_target_and_a_ws_peer_is_not() {
    let machine = ssh_machine("peer:mac-b", &["mac-b"]);
    let hub = [Peer { name: "mac-b".into(), url: String::new() }];
    assert_eq!(peer_of(&machine, &hub), Some("mac-b"));
    let ws = [Peer { name: "mac-b".into(), url: "wss://relay.example/mac-b".into() }];
    assert_eq!(peer_of(&machine, &ws), None);
    let chat = Chat {
        offered: false,
        started: true,
        session: Some("chat-a".into()),
        ssh: vec![machine],
        ..Chat::default()
    };
    for target in ["peer:mac-b", "mac-b"] {
        let call = ssh_move(&SshMove {
            chat: chat.clone(),
            target: Some(target.into()),
            peers: hub.to_vec(),
            ..SshMove::default()
        })
        .unwrap_or_else(|e| panic!("{target}: {e}"));
        assert_eq!(
            call.args,
            ["--json", "session", "move", "chat-a", "--machine", "mac-b"],
            "{target}"
        );
        assert_eq!(call.moved, "mac-b/chat-a");
    }
}

/// The hub Mac need not be a peer at all: the app's peer list (`_acpmux/peers`) holds only peer links, and the
/// Mac `machine ls` lists via the hub is not one. Named by its hub name, the move goes to acpmux, which resolves
/// it through the hub (pair-e2e move leg, cmux run 48454077137: still "can't move to that machine now").
#[test]
fn a_hub_mac_no_peer_link_names_moves_by_its_hub_name() {
    let chat =
        Chat { offered: false, started: true, session: Some("chat-a".into()), ..Chat::default() };
    let call = ssh_move(&SshMove {
        chat: chat.clone(),
        target: Some("mac-b".into()),
        ..SshMove::default()
    })
    .expect("a hub machine's name moves");
    assert_eq!(call.args, ["--json", "session", "move", "chat-a", "--machine", "mac-b"]);
    let offline = Chat {
        ssh: vec![SshMachine { online: false, ..ssh_machine("peer:mac-b", &["mac-b"]) }],
        ..chat
    };
    let refused = ssh_move(&SshMove {
        chat: offline,
        target: Some("peer:mac-b".into()),
        ..SshMove::default()
    });
    assert_eq!(refused, Err("not_offered"));
}
