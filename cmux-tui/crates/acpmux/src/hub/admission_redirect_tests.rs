use super::*;

fn ask(redirect: bool, person: bool, local: bool, peers: bool) -> Ask<'static> {
    Ask {
        force: false,
        can_force: true,
        person,
        chief: false,
        name: None,
        who: "test",
        local,
        peers,
        redirect,
        auto: false,
        waiting: None,
        harness: None,
        caller: None,
    }
}

#[test]
fn only_an_asking_agent_caller_on_a_lane_host_with_no_room_moves() {
    let agent = ask(true, false, true, true);
    assert_eq!(considered(&agent, true, true, false, false), Some(Reason::OverCap));
    assert_eq!(considered(&agent, true, false, true, false), Some(Reason::Busy));
    assert_eq!(considered(&agent, true, false, false, false), None, "room here: it stays");
    assert_eq!(
        considered(&agent, false, true, true, false),
        None,
        "no lanes entry: not a lane host"
    );
    assert_eq!(
        considered(&ask(false, false, true, true), true, true, false, false),
        None,
        "old client"
    );
    assert_eq!(
        considered(&ask(true, true, true, true), true, true, false, false),
        None,
        "a person"
    );
    assert_eq!(considered(&ask(true, false, false, true), true, true, false, false), None, "Web");
    assert_eq!(
        considered(&ask(true, false, true, false), true, true, false, false),
        None,
        "a peer"
    );
}

#[test]
fn a_create_tied_to_this_machine_never_moves() {
    let plain = json!({"cwd": "/w", "mcpServers": [], "_meta": {"acpmux": {
        "name": "r", "harness": "codex", "createKey": "k", "argv": ["acpmux"], FIELD: 1,
    }}});
    assert!(asked(&plain));
    assert!(movable(&plain));
    let without = json!({"cwd": "/w", "_meta": {"acpmux": {"name": "r"}}});
    assert!(!asked(&without) && !movable(&without), "no opt-in: an old client");
    for key in ["worktree", "env", "ephemeral", "workspaceId", "adopt", "credentials", "reportTo"] {
        let mut p = plain.clone();
        p["_meta"]["acpmux"][key] = json!(true);
        assert!(!movable(&p), "{key} ties it here");
    }
    let mut servers = plain.clone();
    servers["mcpServers"] = json!([{"name": "x"}]);
    assert!(!movable(&servers), "an MCP server of this machine");
}

#[test]
fn the_pick_must_have_room_and_no_shadow_defer() {
    let verdict = json!({"pick": "far", "why": "far: 4 cores free", "hosts": []});
    let room = |v: &Value| pick(v, Reason::OverCap, 13, Some(12));
    let p = room(&verdict).expect("a pick with room");
    assert_eq!((p.host.as_str(), p.why.as_str()), ("far", "placed on far: 4 cores free"));
    let full = json!({"pick": "far", "overloaded": true, "why": "every host is full"});
    assert_eq!(room(&full), None);
    let mut deferring = verdict.clone();
    deferring["shadow"] = json!({"would_defer": true});
    assert_eq!(room(&deferring), None);
}

#[test]
fn the_forward_names_the_peer_and_keeps_no_folder_or_opt_in() {
    let placed = Placed {
        host: "far".into(),
        why: "placed on far".into(),
        reason: Reason::OverCap,
        live: 13,
        max: Some(12),
    };
    let p = json!({"cwd": "/here", "mcpServers": [], "_meta": {"acpmux": {"name": "r", FIELD: 1}}});
    let f = forwarded(&p, &placed);
    assert_eq!(f.get("cwd"), None);
    assert_eq!(f.pointer("/_meta/acpmux/peer"), Some(&json!("far")));
    assert_eq!(f.pointer(&format!("/_meta/acpmux/{FIELD}")), None);
    assert_eq!(
        f.pointer("/_meta/acpmux/ifNameTaken"),
        Some(&json!(super::super::SUFFIX_TAKEN_NAME))
    );
    let a = answer(json!({"sessionId": "s1", "peer": "far"}), &placed);
    assert_eq!(a.pointer("/_meta/acpmux/placedOn"), Some(&json!("far")));
    assert_eq!(a.pointer("/_meta/acpmux/placement/version"), Some(&json!(VERSION)));
    assert_eq!(a.pointer("/_meta/acpmux/placement/reason"), Some(&json!("over-cap")));
}

#[test]
fn a_lane_host_under_its_disk_floor_moves_a_create_it_may_move() {
    let agent = ask(true, false, true, true);
    assert_eq!(considered(&agent, true, false, false, true), Some(Reason::UnderDiskFloor));
    assert_eq!(
        considered(&agent, true, true, true, true),
        Some(Reason::UnderDiskFloor),
        "the disk names the move first: it is what fills",
    );
    assert_eq!(considered(&agent, false, false, false, true), None, "not a lane host");
    assert_eq!(
        considered(&ask(true, true, true, true), true, false, false, true),
        None,
        "a person"
    );
    assert_eq!(
        considered(&ask(false, false, true, true), true, false, false, true),
        None,
        "old client"
    );
    assert_eq!(Reason::UnderDiskFloor.as_str(), "under-disk-floor");
}

#[test]
fn under_disk_floor_reads_this_hosts_free_bytes_against_the_registry_floor() {
    const GB: u64 = 1_000_000_000;
    // 2026-12-01: a lane host almost out of disk, sixteen lanes started there.
    let full = json!({"disk": {"freeBytes": 400_000_000u64, "totalBytes": 245 * GB}});
    assert!(under_disk_floor(&full, 40 * GB));
    let roomy = json!({"disk": {"freeBytes": 61 * GB, "totalBytes": 245 * GB}});
    assert!(!under_disk_floor(&roomy, 40 * GB));
    assert!(!under_disk_floor(&json!({}), 40 * GB), "no reading is never under it");
    assert!(!under_disk_floor(&full, 0), "no floor is never under it");
}
