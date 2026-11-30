use super::*;
use crate::sender_program::{ProcArgs, launcher_in};

fn script(via: Option<&str>) -> CreatedBy {
    CreatedBy {
        kind: CreatorKind::Script,
        host: Some("origin-host".into()),
        process: Some("next_autoland".into()),
        via: via.map(str::to_owned),
        ..Default::default()
    }
}

fn agent() -> CreatedBy {
    CreatedBy {
        kind: CreatorKind::Agent,
        session: Some("sub-session".into()),
        lead: Some("lead-session".into()),
        host: Some("origin-host".into()),
        ..Default::default()
    }
}

/// What one create writes to a fresh ledger: `bypass` then `record_to`, as `session/new` does.
fn creates(by: &CreatedBy, local: bool, over: Option<(usize, u64)>, params: &Value) -> Vec<Value> {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("router-ledger.jsonl");
    if let Some(reason) = bypass(by, local, over, params) {
        let (live, max) = over.map_or((1, Some(8)), |(l, m)| (l, Some(m)));
        record_to(&path, &event(reason, by, "sess-1", live, max, params)).expect("record");
    }
    read(&path, 0)
}

#[test]
fn pinned_over_cap_create_writes_one_event() {
    // `acpmux new --host full-host` from an agent: forwarded by its daemon, not placed.
    let params = json!({"_meta": {"acpmux": {"name": "pinned", "createdBy": {"kind": "agent"}}}});
    let rows = creates(&agent(), false, Some((8, 8)), &params);
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(rows[0]["reason"], "over_cap");
    assert_eq!(rows[0]["kind"], "workaround");
    assert_eq!(rows[0]["live"], 8);
    assert_eq!(rows[0]["max"], 8);
    assert_eq!(rows[0]["why"], "pinned past max_lanes");
    assert_eq!(rows[0]["createdBy"]["session"], "sub-session");
    assert_eq!(rows[0]["lead"], "lead-session");
    assert_eq!(rows[0]["createdBy"]["host"], "origin-host");
    assert_eq!(rows[0]["name"], "pinned");
}

#[test]
fn unrouted_ssh_create_writes_one_event() {
    // A bare `ssh HOST acpmux new`, under the cap; `placeRedirect` alone is no placement.
    let params =
        json!({"_meta": {"acpmux": {"placeRedirect": true, "bypassWhy": "router was down"}}});
    let rows = creates(&script(Some("ssh")), true, None, &params);
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(rows[0]["reason"], "unrouted");
    assert_eq!(rows[0]["why"], "router was down");
    assert_eq!(launcher_of(&rows[0]), "script:next_autoland/ssh");
    // Over the cap too: still one event.
    let rows = creates(&script(Some("ssh")), true, Some((9, 8)), &json!({}));
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(rows[0]["why"], "unrouted");
}

#[test]
fn routed_create_writes_none() {
    let over = Some((8, 8));
    for params in [
        json!({"_meta": {"acpmux": {"autoPlace": true}}}),
        json!({"_meta": {"acpmux": {"routed": true, "peer": "roomy"}}}),
        json!({"_meta": {"acpmux": {"placedBy": "autocloud"}}}),
    ] {
        assert!(creates(&agent(), false, over, &params).is_empty(), "{params}");
        assert!(creates(&script(Some("ssh")), true, over, &params).is_empty(), "{params}");
    }
    // Not a bypass either: a create offered to placement under the cap with no ssh login, the
    // person's own start past it, and an ssh-stamped create arriving over a peer link (its
    // daemon routed it).
    let offered = json!({"_meta": {"acpmux": {"placeRedirect": 1}}});
    assert!(creates(&script(None), true, None, &offered).is_empty());
    assert!(creates(&agent(), true, None, &offered).is_empty());
    let person = CreatedBy { kind: CreatorKind::Person, ..Default::default() };
    assert!(creates(&person, true, over, &json!({})).is_empty());
    assert!(creates(&script(Some("ssh")), false, None, &json!({})).is_empty());
}

#[test]
fn redirect_marks_the_create_routed() {
    use crate::hub::admission_redirect::{Placed, Reason};
    let placed = Placed {
        host: "roomy".into(),
        why: "placed on roomy".into(),
        reason: Reason::OverCap,
        live: 9,
        max: Some(8),
    };
    let p = crate::hub::admission_redirect::forwarded(&json!({"_meta": {"acpmux": {}}}), &placed);
    assert!(decided(&p), "{p}");
    let p = crate::hub::admission_redirect::forwarded(&json!({}), &placed);
    assert!(decided(&p), "{p}");
}

#[test]
fn read_keeps_the_window() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("l.jsonl");
    record_to(&path, &json!({"at": 10, "kind": "workaround"})).expect("record");
    record_to(&path, &json!({"at": 20, "kind": "workaround"})).expect("record");
    assert_eq!(read(&path, 15).len(), 1);
    assert_eq!(read(&path, 0).len(), 2);
}

fn chain<'a>(procs: &'a [(u32, u32, &'a str)]) -> impl Fn(u32) -> Option<ProcArgs> + Copy + 'a {
    move |pid| {
        procs.iter().find(|p| p.0 == pid).map(|p| ProcArgs {
            pid: p.0,
            ppid: p.1,
            argv: p.2.split(' ').map(str::to_owned).collect(),
        })
    }
}

#[test]
fn launcher_tells_an_ssh_login() {
    let ssh = [
        (40, 30, "acpmux new -d"),
        (30, 20, "python3 /home/x/tools/next_autoland.py"),
        (20, 10, "bash"),
        (10, 1, "sshd-session: cmux@notty"),
    ];
    let l = launcher_in(chain(&ssh), 40);
    assert!(l.ssh);
    assert_eq!(l.process.as_deref(), Some("next_autoland.py"));
    // An agent's shell stops at its harness, though the daemon itself ran under ssh.
    let agent = [(40, 30, "acpmux new"), (30, 20, "bash"), (20, 10, "claude"), (10, 1, "sshd")];
    assert!(!launcher_in(chain(&agent), 40).ssh);
    // A tmux pane is no ssh login, though tmux was started from one.
    let tmux = [(40, 30, "acpmux new"), (30, 20, "zsh"), (20, 1, "tmux: server")];
    assert!(!launcher_in(chain(&tmux), 40).ssh);
}

#[test]
fn create_with_no_placement_decision_writes_one_event() {
    // An MCP or raw-protocol `new`, never offered to placement: this host by default.
    for by in [agent(), script(None)] {
        let rows = creates(&by, true, None, &json!({"_meta": {"acpmux": {"name": "mcp"}}}));
        assert_eq!(rows.len(), 1, "{rows:?}");
        assert_eq!(rows[0]["reason"], "unrouted");
        assert_eq!(rows[0]["why"], "unrouted");
    }
    // An aside is its parent's, not a placement.
    let aside = json!({"_meta": {"acpmux": {"ephemeral": true}}});
    assert!(creates(&agent(), true, None, &aside).is_empty());
}
