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
    }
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
