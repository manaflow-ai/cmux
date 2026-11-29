//! Ported from the App's CloudStartChatMachineTests and AgentPaneCloudStartTests
//! (cmux#28111), which these Rust tests replace.

use std::cell::RefCell;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use super::ledger::{LIMIT, Ledger, Send, WORKSPACE_LIMIT};
use super::pick::{self, Candidate, Destination};
use super::trust::{level_at, trusted_at};
use super::{
    Ensure, Flags, Keys, Lease, StartCopy, ensure_answer, ensured_in_environment, github_repo,
    import, made_no_machine, origin_url, percent_segment, pin, plan, plan_with, refused,
    remote_name, setup_state, too_broad, valid_environment, valid_key, valid_repo, valid_workspace,
};

const ME: &str = "user-leo";
const TEAMMATE: &str = "user-austin";
/// The account a send began in, as the App spells it: the user and the team.
const ACCOUNT: &str = "user-leo/team-a";

#[test]
fn a_lost_create_answer_keeps_its_name_team_and_pending_create_before_a_workspace_pick() {
    let scratch = scratch();
    let path = ledger_in(scratch.path());
    let key = key();
    assert_eq!(
        super::create_begin(&path, &key, ACCOUNT, "cloud-chats", &Keys::of(&key).create),
        json!({"ok": true})
    );
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "billed-team", &Keys::of(&key).create, None),
        json!({"ok": true})
    );
    assert_eq!(
        super::create_begin(&path, &key, ACCOUNT, "cloud-chats-2", &Keys::of(&key).create),
        json!({"ok": true})
    );
    Ledger::update(&path, |pins| pins.bind("ws-1", ACCOUNT, "other-vm")).expect("bind");
    let retry = json!({"key": key, "account": ACCOUNT, "workspace": "ws-1", "loaded": true,
        "user": ME, "machines": [{"id": "other-vm", "title": "cloud-chats", "created_by": ME, "status": "running"}]}).to_string();
    let answer = plan(&path, &retry);
    assert_eq!(answer["machine"], Value::Null);
    assert_eq!(answer["new_name"], "cloud-chats");
    assert_eq!(answer["create_team"], "billed-team");
    assert_eq!(answer["create_sent"], true);
    assert_eq!(answer["create_key"], Keys::of(&key).create);
    assert_eq!(pin(&path, &key, ACCOUNT, "created-vm", None)["ok"], true);
    assert_eq!(
        plan(&path, &json!({"key": key, "account": ACCOUNT, "loaded": false}).to_string())["machine"],
        "created-vm"
    );
}

#[test]
fn a_settings_retry_pins_the_signed_in_machine_from_the_current_list() {
    let scratch = scratch();
    let path = ledger_in(scratch.path());
    let key = key();
    assert_eq!(pin(&path, &key, ACCOUNT, "vm-a", None)["ok"], true);
    let mut request = json!({
        "key": key, "account": ACCOUNT, "machine": "vm-b", "loaded": true,
        "machines": [{"id": "vm-a"}, {"id": "vm-b"}]
    });
    let retry = plan(&path, &request.to_string());
    assert_eq!(retry["machine"], "vm-b");
    assert!(retry["ensured"].is_null(), "an existing VM must not be deleted on failure");
    request["machines"] = json!([{"id": "vm-a"}]);
    let missing = plan(&path, &request.to_string());
    assert_eq!(missing["ok"], false);
    assert_eq!(missing["error_code"], "not_found");
}

#[test]
fn a_definitive_create_refusal_rotates_only_that_attempt_and_allows_a_fresh_pick() {
    let scratch = scratch();
    let path = ledger_in(scratch.path());
    let key = key();
    let original = Keys::of(&key);
    assert_eq!(
        super::create_begin(&path, &key, ACCOUNT, "cloud-chats", &Keys::of(&key).create)["ok"],
        true
    );
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "team-a", &original.create, None)["ok"],
        true
    );
    assert_eq!(super::create_refused(&path, &key, ACCOUNT, &original.create)["ok"], true);
    let request = json!({"key": key, "account": ACCOUNT, "loaded": true, "user": ME,
        "machines": [{"id": "other", "title": "cloud-chats", "created_by": TEAMMATE, "status": "running"}]}).to_string();
    let fresh = plan(&path, &request);
    assert_eq!(fresh["machine"], Value::Null);
    assert_eq!(fresh["new_name"], "cloud-chats-2");
    assert_ne!(fresh["create_key"], original.create);
    assert_eq!(fresh["tab_key"], original.tab);
    let new_key = fresh["create_key"].as_str().expect("rotated key");
    assert_eq!(super::create_begin(&path, &key, ACCOUNT, "cloud-chats-2", new_key)["ok"], true);
    assert_eq!(
        super::create_begin(&path, &key, ACCOUNT, "stale-name", &original.create)["ok"],
        false
    );
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "team-a", &original.create, None)["ok"],
        false
    );
    assert_eq!(super::create_sent(&path, &key, ACCOUNT, "team-a", new_key, None)["ok"], true);
    assert_eq!(super::create_sent(&path, &key, ACCOUNT, "team-b", new_key, None)["ok"], false);
    assert_eq!(super::create_refused(&path, &key, ACCOUNT, &original.create)["ok"], false);
    assert_eq!(plan(&path, &request)["create_key"], new_key);
    assert_eq!(plan(&path, &request)["create_sent"], true);
    assert_eq!(super::create_refused(&path, &key, ACCOUNT, new_key)["ok"], true);
    // The person's own machine, the workspace's, is reused: the fresh pick goes there.
    Ledger::update(&path, |pins| pins.bind("ws-1", ACCOUNT, "other")).expect("bind");
    let request = json!({"key": key, "account": ACCOUNT, "workspace": "ws-1", "loaded": true,
        "user": ME, "machines": [{"id": "other", "title": "cloud-chats", "created_by": ME, "status": "running"}]}).to_string();
    assert_eq!(plan(&path, &request)["machine"], "other");
}

/// The server keeps a create's key per caller: the person's session (direct) and the Mac's
/// install (relay) are two. A retry of a sent create on the other route would be a second
/// machine, so the ledger keeps the first send's route, the plan names it, and the other is refused.
#[test]
fn a_sent_create_keeps_its_route_and_a_retry_on_the_other_route_is_refused() {
    let scratch = scratch();
    let path = ledger_in(scratch.path());
    let key = key();
    let create = Keys::of(&key).create;
    let request =
        json!({"key": key, "account": ACCOUNT, "loaded": true, "user": ME, "machines": []})
            .to_string();
    let fresh = plan(&path, &request);
    assert_eq!(fresh["create_routes"], true, "{fresh}");
    assert_eq!(fresh["create_route"], Value::Null);
    assert_eq!(super::create_begin(&path, &key, ACCOUNT, "cloud-chats", &create)["ok"], true);
    assert_eq!(plan(&path, &request)["create_route"], Value::Null, "nothing went out yet");
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "team-a", &create, Some("direct"))["ok"],
        true
    );
    let retry = plan(&path, &request);
    assert_eq!(retry["create_key"], create.as_str());
    assert_eq!(retry["create_sent"], true);
    assert_eq!(retry["create_route"], "direct");
    assert_eq!(retry["create_routes"], true);
    // The retry's own send: the same route passes, the relay (named or not) is refused.
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "team-a", &create, Some("direct"))["ok"],
        true
    );
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "team-a", &create, Some("relay"))["ok"],
        false
    );
    assert_eq!(super::create_sent(&path, &key, ACCOUNT, "team-a", &create, None)["ok"], false);
    assert_eq!(plan(&path, &request)["create_route"], "direct");
    // A refusal that made no machine gives a new key, which may take either route.
    assert_eq!(super::create_refused(&path, &key, ACCOUNT, &create)["ok"], true);
    let rotated = plan(&path, &request);
    let new_key = rotated["create_key"].as_str().expect("rotated key").to_string();
    assert_ne!(new_key, create);
    assert_eq!(rotated["create_route"], Value::Null);
    assert_eq!(super::create_begin(&path, &key, ACCOUNT, "cloud-chats", &new_key)["ok"], true);
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "team-a", &new_key, Some("relay"))["ok"],
        true
    );
    assert_eq!(plan(&path, &request)["create_route"], "relay");
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "team-a", &new_key, Some("direct"))["ok"],
        false
    );
}

/// A create sent before routes were kept went on the relay, the only route then.
#[test]
fn a_create_sent_with_no_route_is_the_relays() {
    let scratch = scratch();
    let path = ledger_in(scratch.path());
    let key = key();
    let create = Keys::of(&key).create;
    assert_eq!(super::create_begin(&path, &key, ACCOUNT, "cloud-chats", &create)["ok"], true);
    assert_eq!(super::create_sent(&path, &key, ACCOUNT, "team-a", &create, None)["ok"], true);
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "team-a", &create, Some("relay"))["ok"],
        true
    );
    assert_eq!(
        super::create_sent(&path, &key, ACCOUNT, "team-a", &create, Some("direct"))["ok"],
        false
    );
}

#[test]
fn a_tab_retry_keeps_its_target_pane_on_the_pinned_machine() {
    let scratch = scratch();
    let path = ledger_in(scratch.path());
    let key = key();
    assert_eq!(pin(&path, &key, ACCOUNT, "vm-a", None)["ok"], true);
    assert_eq!(super::target_pane(&path, &key, ACCOUNT, "vm-a", "pane_durable")["ok"], true);
    assert_eq!(super::target_pane(&path, &key, ACCOUNT, "vm-a", "pane_reordered")["ok"], false);
    assert_eq!(super::target_pane(&path, &key, ACCOUNT, "vm-b", "pane_durable")["ok"], false);
    let retry = json!({"key": key, "account": ACCOUNT, "loaded": false}).to_string();
    let answer = plan(&path, &retry);
    assert_eq!(answer["machine"], "vm-a");
    assert_eq!(answer["target_pane"], "pane_durable");
    assert_eq!(pin(&path, &key, ACCOUNT, "vm-b", None)["ok"], true);
    assert_eq!(plan(&path, &retry)["target_pane"], Value::Null);
}

/// Codex review F1 on #40957: a start that can't go on deletes the machine made for it only when
/// it is still that start's alone. Since #40159 every new start plans a machine of its own, so a
/// second chat shares one only when it is pinned there (the person picked it); that chat keeps
/// it, and one that plans after the strand never finds it.
#[test]
fn a_stranded_start_deletes_its_machine_only_when_no_other_send_took_it() {
    let scratch = scratch();
    let path = ledger_in(scratch.path());
    let on = |key: &str| {
        json!({"key": key, "account": ACCOUNT, "workspace": "ws-1", "user": ME, "loaded": true,
            "machines": [{"id": "vm-new", "title": "cloud-chats", "created_by": ME, "status": "running"}]})
        .to_string()
    };
    // The first start made vm-new and pinned it; a second chat of ws-1 was pinned to it while the first copied.
    let (first, second) = (key(), key());
    assert_eq!(pin(&path, &first, ACCOUNT, "vm-new", Some("ws-1"))["ok"], true);
    assert_eq!(
        plan(&path, &on(&key()))["machine"],
        "vm-new",
        "a new start reuses the person's machine"
    );
    assert_eq!(pin(&path, &second, ACCOUNT, "vm-new", Some("ws-1"))["ok"], true);
    assert_eq!(plan(&path, &on(&second))["machine"], "vm-new");
    // The first start fails for good: the machine is the second chat's too, so it is released, not deleted.
    assert_eq!(
        super::strand(&path, &first, ACCOUNT, "vm-new"),
        json!({"ok": true, "delete": false})
    );
    assert_eq!(
        plan(&path, &on(&second))["machine"],
        "vm-new",
        "the pinned retry keeps its machine"
    );
    // Released, not deleted: it is still the person's running machine, so a fresh send reuses it.
    assert_eq!(
        plan(&path, &on(&key()))["machine"],
        "vm-new",
        "a fresh send reuses the person's machine"
    );
    // The second fails for good too, after a third was pinned to it: still shared.
    let third = key();
    assert_eq!(pin(&path, &third, ACCOUNT, "vm-new", Some("ws-1"))["ok"], true);
    assert_eq!(plan(&path, &on(&third))["machine"], "vm-new");
    assert_eq!(super::strand(&path, &second, ACCOUNT, "vm-new")["delete"], false);

    // Alone on its machine: the strand deletes it, and the workspace's next send never finds it.
    let lone = scratch_ledger();
    let mine = key();
    assert_eq!(pin(&lone.1, &mine, ACCOUNT, "vm-new", Some("ws-1"))["ok"], true);
    assert_eq!(
        super::strand(&lone.1, &mine, ACCOUNT, "vm-new"),
        json!({"ok": true, "delete": true})
    );
    // Deleted, it is no longer listed: a later send makes a new machine.
    let gone = json!({"key": key(), "account": ACCOUNT, "workspace": "ws-1", "user": ME, "loaded": true,
        "machines": []});
    assert_eq!(
        plan(&lone.1, &gone.to_string())["machine"],
        Value::Null,
        "a later send makes a new machine"
    );
    // A strand of a send whose pin is already gone deletes nothing another send holds.
    let other = key();
    assert_eq!(pin(&lone.1, &other, ACCOUNT, "vm-kept", None)["ok"], true);
    assert_eq!(super::strand(&lone.1, &key(), ACCOUNT, "vm-kept")["delete"], false);
}

fn scratch_ledger() -> (tempfile::TempDir, PathBuf) {
    let dir = scratch();
    let path = ledger_in(dir.path());
    (dir, path)
}

fn send(key: &str) -> Send {
    Send::new(key, ACCOUNT)
}

fn machine(id: &str, title: &str) -> Candidate {
    Candidate { id: id.into(), title: title.into(), ..Candidate::default() }
}

fn key() -> String {
    // Any UUID-shaped key; distinct per call.
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(1);
    format!("0000000A-0000-4000-8000-{:012X}", NEXT.fetch_add(1, Ordering::Relaxed))
}

pub(super) fn scratch() -> tempfile::TempDir {
    tempfile::tempdir().expect("tempdir")
}

pub(super) fn ledger_in(dir: &Path) -> PathBuf {
    dir.join("cloud-start-chat").join("destinations.json")
}

/// Leo, 2026-10-31: "1 workspace per vm for now". `pick::destination` alone
/// never hands a new workspace a listed machine: not a teammate's, not this
/// person's free one or one named for chats, not one paused by the idle
/// timer, not a lane VM. Reusing the person's own machine is `pick::reuse`'s,
/// after it (cmux#51731).
#[test]
fn a_free_machine_of_mine_is_not_reused_for_a_new_workspace() {
    let listed = [
        machine("vm-free", "spare"),
        machine("vm-chats", "cloud-chats"),
        machine("vm-idle", "spare-2"),
        machine("vm-lane", "fs-lane-3"),
        machine("vm-probe", "sr2-tunnel-probe"),
        machine("vm-nobody", "spare-3"),
        machine("vm-team", "austin-box"),
    ];
    let mut pins = Ledger::default();
    pins.record("vm-free", &send(&key()));
    assert_eq!(
        pick::destination(&send(&key()), &mut pins, &listed, &[], true, None),
        Destination::New
    );
    assert_eq!(pins.workspace_machine("ws-new", ACCOUNT), None);
}

#[test]
fn a_new_machine_for_chats_gets_a_free_name() {
    assert_eq!(pick::new_machine_name(["fs-lane-1"]), "cloud-chats");
    assert_eq!(pick::new_machine_name(["Cloud-Chats", "cloud-chats-2"]), "cloud-chats-3");
    assert_eq!(pick::new_machine_name([" cloud-chats "]), "cloud-chats-2");
}

/// #28845: the first try took vm-a; then vm-a dropped its link and the list's
/// order changed. The retry still goes to vm-a, where its tab key gets the
/// first try's tab back.
#[test]
fn a_retry_of_the_same_send_stays_on_its_first_trys_machine() {
    let mut pins = Ledger::default();
    let key = key();
    let first = [machine("vm-a", "spare-a"), machine("vm-b", "spare-b")];
    assert_eq!(
        pick::destination(&send(&key), &mut pins, &first, &[], true, None),
        Destination::New
    );
    // The App made vm-a for it and pinned it.
    pins.record("vm-a", &send(&key));
    let later = [machine("vm-b", "spare-b"), machine("vm-a", "spare-a")];
    assert_eq!(
        pick::destination(&send(&key), &mut pins, &later, &[], true, None),
        Destination::Machine("vm-a".into())
    );
    assert_eq!(
        pick::destination(&send(&key.to_lowercase()), &mut pins, &later, &[], false, None),
        Destination::Machine("vm-a".into())
    );
    assert_eq!(
        pick::destination(&send(&self::key()), &mut pins, &later, &[], true, None),
        Destination::New
    );
}

#[test]
fn a_retry_whose_machine_is_gone_picks_afresh_and_a_retry_of_a_new_machine_stays_on_it() {
    let mut pins = Ledger::default();
    let key = key();
    pins.record("vm-gone", &send(&key));
    let now = [machine("vm-b", "spare-b")];
    assert_eq!(pick::destination(&send(&key), &mut pins, &now, &[], true, None), Destination::New);
    assert_eq!(pins.machine(&send(&key)), None);
    // A machine made for the first try (the list is not loaded yet) is kept for its retry.
    pins.record("vm-new", &send(&key));
    assert_eq!(
        pick::destination(&send(&key), &mut pins, &now, &[], false, None),
        Destination::Machine("vm-new".into())
    );
}

#[test]
fn the_ledger_survives_a_relaunch_and_keeps_only_the_newest() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let keys: Vec<String> = (0..=LIMIT).map(|_| key()).collect();
    for (index, key) in keys.iter().enumerate() {
        Ledger::update(&path, |pins| pins.record(&format!("vm-{index}"), &send(key))).unwrap();
    }
    let relaunched = Ledger::update(&path, |pins| pins.clone()).unwrap();
    assert_eq!(relaunched.machine(&send(&keys[0])), None);
    assert_eq!(relaunched.machine(&send(&keys[1])).as_deref(), Some("vm-1"));
    assert_eq!(relaunched.machine(&send(keys.last().unwrap())), Some(format!("vm-{LIMIT}")));
    // Only this user may read it.
    use std::os::unix::fs::PermissionsExt as _;
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
}

/// A retry after the copy finished opens its chat without copying again.
#[test]
fn a_finished_copy_is_kept_per_send_and_machine_across_a_relaunch() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let key = key();
    Ledger::update(&path, |pins| {
        pins.record("vm-a", &send(&key));
        assert_eq!(pins.copied_chat(&send(&key), "vm-a"), None);
        pins.record_copy(
            "/home/cmux/work/chats/k/paint",
            "/home/cmux/work/chats/k/paint",
            &send(&key),
            "vm-a",
            "chats/k",
        );
        // Pinning the same machine again (the retry) keeps the finished copy.
        pins.record("vm-a", &send(&key));
    })
    .unwrap();
    Ledger::update(&path, |pins| {
        assert_eq!(
            pins.copied_chat(&send(&key.to_lowercase()), "vm-a").as_deref(),
            Some("/home/cmux/work/chats/k/paint")
        );
        assert_eq!(pins.copied_chat(&send(&key), "vm-b"), None);
        pins.record("vm-b", &send(&key));
        assert_eq!(pins.copied_chat(&send(&key), "vm-a"), None);
        assert_eq!(pins.copied_chat(&send(&key), "vm-b"), None);
    })
    .unwrap();
}

#[test]
fn a_sends_keys_are_its_own_and_the_same_for_its_retry() {
    let key = key();
    let first = Keys::of(&key);
    assert_eq!(first, Keys::of(&key.to_lowercase()));
    assert_ne!(first, Keys::of(&self::key()));
    assert_eq!(first.create, format!("cloud-start-chat-{}", key.to_lowercase()));
    assert_eq!(first.tab, format!("cloud-start-chat-{}", key.to_lowercase()));
    assert_eq!(first.place, format!("chats/{}", key.to_lowercase()));
    assert!(first.create.len() <= 128);
    assert!(valid_key(&key));
    assert!(!valid_key("not-a-uuid"));
    assert!(!valid_key("0000000A-0000-4000-8000-00000000000G"));
}

#[test]
fn plan_pins_a_machine_that_exists_and_names_a_new_one_otherwise() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let key = key();
    let request = json!({"key": key, "account": ACCOUNT, "user": ME, "loaded": true, "machines": [
        {"id": "vm-busy", "title": "cloud-chats-x", "created_by": TEAMMATE, "status": "running", "connected": true, "chats": 2},
        {"id": "vm-other", "title": "cloud-chats", "created_by": TEAMMATE, "status": "running", "connected": true, "chats": 0},
    ]});
    let answer = plan(&path, &request.to_string());
    assert_eq!(answer["ok"], json!(true));
    assert_eq!(answer["machine"], Value::Null);
    assert_eq!(answer["new_name"], json!("cloud-chats-2"));
    assert_eq!(answer["create_key"], json!(format!("cloud-start-chat-{}", key.to_lowercase())));
    // The App made vm-new for it and pinned it; the retry, before the list shows it, goes there.
    assert_eq!(pin(&path, &key, ACCOUNT, "vm-new", None)["ok"], json!(true));
    let retry = json!({"key": key.to_uppercase(), "account": ACCOUNT, "user": ME, "loaded": false, "machines": []});
    assert_eq!(plan(&path, &retry.to_string())["machine"], json!("vm-new"));

    // The person's own machine is reused, even by a send from no workspace.
    let free = json!({"key": self::key(), "account": ACCOUNT, "user": ME, "loaded": true, "machines": [
        {"id": "vm-free", "title": "spare", "created_by": ME, "status": "running", "connected": true, "chats": 0},
    ]});
    let answer = plan(&path, &free.to_string());
    assert_eq!(answer["machine"], json!("vm-free"), "{answer}");
    assert_eq!(plan(&path, "{")["error_code"], json!("bad_request"));
    assert_eq!(
        plan(&path, &json!({"key": "nope"}).to_string())["error_code"],
        json!("bad_request")
    );
}

#[test]
fn an_explicit_provider_never_reuses_the_default_machine() {
    for provider in ["gcp", "own-host", "freestyle"] {
        let dir = scratch();
        let path = ledger_in(dir.path());
        let request = json!({"key": key(), "account": ACCOUNT, "user": ME, "loaded": true,
        "provider": provider, "machines": [{"id": "vm-free", "title": "cloud-chats", "created_by": ME,
        "status": "running", "connected": true}]})
    .to_string();
        let answer = plan(&path, &request);
        assert_eq!(answer["ok"], true, "{answer}");
        assert_eq!(answer["machine"], Value::Null, "explicit provider must cold-create");
    }
}

#[test]
fn an_unknown_provider_is_rejected_before_selection() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let answer = plan(
        &path,
        &json!({"key": key(), "account": ACCOUNT, "provider": "hetzner", "machines": []})
            .to_string(),
    );
    assert_eq!(answer["error_code"], "bad_request");
}

#[test]
fn a_copied_folder_keeps_its_basename_under_the_sends_unique_place() {
    let paint = remote_name("/Users/me/src/paint");
    assert_eq!(paint, "paint");
    let folder = remote_name("/");
    assert_eq!(folder, "folder");
    assert_eq!(remote_name("/tmp/.."), "folder");
    assert_eq!(remote_name("/tmp/."), "folder");
    for basename in ["a".repeat(255), "é".repeat(127)] {
        let remote = remote_name(&format!("/tmp/{basename}"));
        assert_eq!(remote, basename);
    }
    let copy = copy_of("/Users/me/src/paint", "web/app");
    let place = copy.fresh_place();
    let send = format!("chats/{}/", copy.key.to_lowercase());
    assert!(place.starts_with(&send) && place.len() == send.len() + 8, "{place}");
    assert_ne!(copy.fresh_place(), place, "each copy gets a folder of its own");
    let (folder, chat) = copy.remote("/home/cmux/work", &place);
    assert_eq!(folder, format!("/home/cmux/work/{place}/{paint}"));
    assert_eq!(chat, format!("/home/cmux/work/{place}/{paint}/web/app"));
    let top = StartCopy { subpath: String::new(), ..copy };
    assert_eq!(top.remote("/root/work/", &place).1, format!("/root/work/{place}/{paint}"));
}

pub(super) fn copy_of(local: &str, subpath: &str) -> StartCopy {
    StartCopy {
        key: key(),
        account: ACCOUNT.into(),
        machine: "vm-a".into(),
        socket: PathBuf::from("/tmp/machine.sock"),
        local: local.into(),
        subpath: subpath.into(),
        work_roots: vec!["/home/cmux/work".into(), "/root/work".into()],
        acpmux_home: None,
        seed_only: false,
    }
}

/// One push's outcome: Ok, or the error code it fails with.
type Outcome = Result<(), &'static str>;

/// A push that fails with a code per call, recording where it pushed.
fn pushes(results: Vec<Outcome>) -> (RefCell<Vec<String>>, RefCell<Vec<Outcome>>) {
    (RefCell::new(Vec::new()), RefCell::new(results))
}

#[test]
fn a_copy_tries_the_next_work_root_only_when_the_first_is_not_the_machines_home() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "");
    let (seen, results) = pushes(vec![Err("fs.permission_denied"), Ok(())]);
    let push = |_: &Path, _: &Path, remote: &str| {
        seen.borrow_mut().push(remote.to_string());
        results.borrow_mut().remove(0).map(|()| json!({})).map_err(|code| refused(code, "refused"))
    };
    let answer = copy.run(&path, &push);
    assert_eq!(answer["ok"], json!(true));
    assert_eq!(answer["copied"], json!(true));
    assert_eq!(seen.borrow().len(), 2);
    assert!(seen.borrow()[1].starts_with("/root/work/chats/"));
    // Both roots were tried with the same folder of the send's own.
    let place = seen.borrow()[1].strip_prefix("/root/work/").unwrap().to_string();
    assert_eq!(seen.borrow()[0], format!("/home/cmux/work/{place}"));
    let suffix = format!("/{}", remote_name(&copy.local));
    let place = place.strip_suffix(&suffix).unwrap();
    assert_eq!(answer["chat"], json!(copy.remote("/root/work", place).1));

    // Another failure stops at once, with its code (the App's outdated-machine retry reads it).
    let other = copy_of("/Users/me/src/paint", "");
    let (seen, results) = pushes(vec![Err("machine_outdated")]);
    let push = |_: &Path, _: &Path, remote: &str| {
        seen.borrow_mut().push(remote.to_string());
        results.borrow_mut().remove(0).map(|()| json!({})).map_err(|code| refused(code, "old"))
    };
    let answer = other.run(&path, &push);
    assert_eq!(answer["ok"], json!(false));
    assert_eq!(answer["error_code"], json!("machine_outdated"));
    assert_eq!(seen.borrow().len(), 1);
}

/// A second push would overwrite what the chat changed on the machine since.
#[test]
fn a_retry_after_a_finished_copy_never_copies_again() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "sub");
    let count = RefCell::new(0);
    let push = |_: &Path, _: &Path, _: &str| {
        *count.borrow_mut() += 1;
        Ok(json!({}))
    };
    let first = copy.run(&path, &push);
    let retry = StartCopy { key: copy.key.to_lowercase(), ..copy.clone() }.run(&path, &push);
    assert_eq!(*count.borrow(), 1);
    assert_eq!(retry["copied"], json!(false));
    assert_eq!(retry["chat"], first["chat"]);
    assert_eq!(retry["folder"], first["folder"]);
    assert_eq!(first["chat"], format!("{}/sub", first["folder"].as_str().unwrap()));
    // On another machine (the first is gone) it copies again.
    let elsewhere = StartCopy { machine: "vm-b".into(), ..copy }.run(&path, &push);
    assert_eq!(elsewhere["copied"], json!(true));
    assert_eq!(*count.borrow(), 2);
}

#[test]
fn a_projected_chat_opens_at_the_selected_subpath_and_retries_at_the_same_path() {
    for subpath in ["", "web/app"] {
        let dir = scratch();
        let path = ledger_in(dir.path());
        let copy = copy_of("/Users/me/src/paint", subpath);
        let first = copy.run(&path, &|_: &Path, _: &Path, _: &str| {
            Ok(super::pushed_fields(&json!({
                "mode": "projected", "projected": {"name": "chat-key"},
                "chat": "chat-key", "folder": "wrong", "copied": false,
            })))
        });
        assert_eq!(first["ok"], true, "{first}");
        assert_eq!(first["mode"], "projected");
        assert_eq!(first["projected"]["name"], "chat-key");
        assert_eq!(first["copied"], true, "the first preparation is complete, not cached");
        let folder = first["folder"].as_str().unwrap();
        let expected =
            if subpath.is_empty() { folder.to_string() } else { format!("{folder}/{subpath}") };
        assert_eq!(first["chat"], expected);
        let retry = copy.run(&path, &|_: &Path, _: &Path, _: &str| {
            panic!("a prepared projection must not be replaced on retry")
        });
        assert_eq!(retry["chat"], first["chat"]);
        assert_eq!(retry["folder"], first["folder"]);
        assert_eq!(retry["copied"], false);
    }
}

/// A seed that answered at the chat's head is the send's copy: the chat opens in that
/// folder while the machine fills the rest, so a retry never pushes a second seed over it.
#[test]
fn a_seed_answered_at_its_head_is_the_sends_copy_and_says_filling() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "app/web");
    let count = RefCell::new(0);
    let push = |_: &Path, _: &Path, _: &str| {
        *count.borrow_mut() += 1;
        Ok(super::pushed_fields(&json!({
            "ok": true, "mode": "seed", "unchanged": false, "bundle_bytes": 10,
            "head": null, "work": "w", "skipped_files": [], "filling": true,
        })))
    };
    let first = copy.run(&path, &push);
    assert_eq!(first["copied"], json!(true), "{first}");
    assert_eq!(first["filling"], json!(true), "{first}");
    assert_eq!(first["mode"], json!("seed"));
    let retry = copy.run(&path, &push);
    assert_eq!(*count.borrow(), 1, "a retry never seeds over a filling folder");
    assert_eq!(retry["copied"], json!(false));
    assert_eq!(retry["chat"], first["chat"]);
}

#[test]
fn a_finished_copy_keeps_its_original_folder_when_retry_arguments_change() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "web/sub");
    let first = copy.run(&path, &|_: &Path, _: &Path, _: &str| Ok(json!({})));
    assert_eq!(first["ok"], true, "{first}");
    // Pinning again must keep the copy's root, just as it keeps its chat and place.
    assert_eq!(pin(&path, &copy.key, ACCOUNT, &copy.machine, None)["ok"], true);
    let retry = StartCopy {
        local: "/Users/me/renamed-project".into(),
        subpath: "other".into(),
        work_roots: vec!["/new/work-root".into()],
        ..copy
    }
    .run(&path, &|_: &Path, _: &Path, _: &str| panic!("a finished copy must not push again"));
    assert_eq!(retry["ok"], true, "{retry}");
    assert_eq!(retry["copied"], false);
    assert_eq!(retry["chat"], first["chat"]);
    assert_eq!(retry["folder"], first["folder"]);
}

#[test]
fn a_finished_copy_from_an_older_ledger_recovers_its_original_folder() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "web/sub");
    let place = format!("{}/01234567", Keys::of(&copy.key).place);
    let (folder, chat) = copy.remote("/old/work-root", &place);
    // Older ledgers kept only the place and the chat, with no copied-folder field.
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(
        &path,
        json!({"sends": [{"key": copy.key.to_lowercase(), "account": ACCOUNT, "machine_id": copy.machine,
            "place": place, "copied_chat": chat}]})
        .to_string(),
    )
    .unwrap();
    let retry = StartCopy {
        local: "/Users/me/renamed-project".into(),
        subpath: "other".into(),
        work_roots: vec!["/new/work-root".into()],
        ..copy
    }
    .run(&path, &|_: &Path, _: &Path, _: &str| {
        panic!("a legacy finished copy must not push again")
    });
    assert_eq!(retry["ok"], true, "{retry}");
    assert_eq!(retry["copied"], false);
    assert_eq!(retry["chat"], chat);
    assert_eq!(retry["folder"], folder);
}

/// A copy cannot report machine boot or harness startup: both are outside its lifetime.
fn assert_copy_timings(answer: &Value) {
    let started = answer["seed_started_at"].as_f64().expect("copy start timestamp");
    let finished = answer["seed_finished_at"].as_f64().expect("copy finish timestamp");
    assert!(started > 0.0);
    assert!(finished >= started);
    for key in
        ["machine_started_at", "machine_finished_at", "harness_started_at", "harness_finished_at"]
    {
        assert!(answer.get(key).is_none(), "copy must not report {key}");
    }
}

#[test]
fn copy_answer_reports_clone_timing_only() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "");
    let answer = copy.run(&path, &|_: &Path, _: &Path, _: &str| Ok(json!({})));
    assert_eq!(answer["seed_state"], json!("done"));
    assert_eq!(answer["seed_phase"], json!("complete"));
    assert_copy_timings(&answer);

    let cached = copy.run(&path, &|_: &Path, _: &Path, _: &str| panic!("must reuse copy"));
    assert_eq!(cached["seed_state"], json!("done"));
    assert_eq!(cached["seed_phase"], json!("cached"));
    assert_eq!(cached["copied"], json!(false));
    assert_copy_timings(&cached);
}

/// Capture at ff3f8c9b (2026-11-01): a send to Cloud from a folder this Mac trusts opened its copy on
/// the machine behind "Trust the cloud-proof repo?", and the first message never went. The copy
/// answers whether this Mac's acpmux trusts the chat's folder (its own record, as `acp.trust.get`
/// reads it), so the App records the same answer for the copy there; anything else is asked there.
#[test]
fn a_copy_answers_whether_this_macs_acpmux_trusts_the_chats_folder() {
    let dir = scratch();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let project = root.join("paint");
    let app = project.join("web");
    std::fs::create_dir_all(&app).unwrap();
    let home = root.join("acpmux");
    std::fs::create_dir_all(&home).unwrap();
    let paths = |record: &Path| acpmux::trust::Paths {
        claude_json: root.join("claude.json"),
        codex_config: root.join("codex.toml"),
        record: record.to_path_buf(),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    };
    let record = home.join("trust.json");
    let folder = project.to_string_lossy().into_owned();
    // No answer yet: asked on the machine.
    assert!(!trusted_at(&paths(&record), &folder));
    std::fs::write(&record, json!({ (folder.clone()): "trusted" }).to_string()).unwrap();
    assert!(trusted_at(&paths(&record), &folder));
    std::fs::write(&record, json!({ (folder.clone()): "untrusted" }).to_string()).unwrap();
    assert!(!trusted_at(&paths(&record), &folder));
    std::fs::write(&record, "not json").unwrap();
    assert!(!trusted_at(&paths(&record), &folder), "unreadable trust is not trusted");

    // The answer is for the chat's folder (`subpath` in the copied one), and only with a home given.
    let mut copy = copy_of(&folder, "web");
    assert_eq!(copy.local_chat(), app.to_string_lossy());
    assert!(!copy.source_trusted(), "no acpmux home: never trusted");
    copy.acpmux_home = Some(home);
    let ledger = ledger_in(dir.path());
    let answer = copy.run(&ledger, &|_: &Path, _: &Path, _: &str| Ok(json!({})));
    assert_eq!(answer["source_trusted"], json!(false), "{answer}");
    let chat = app.to_string_lossy().into_owned();
    std::fs::write(&record, json!({ (chat): "trusted" }).to_string()).unwrap();
    let trusted = copy.run(&ledger, &|_: &Path, _: &Path, _: &str| panic!("must reuse copy"));
    assert_eq!(trusted["source_trusted"], json!(true), "{trusted}");
    let failed = StartCopy { key: key(), ..copy }
        .run(&ledger, &|_: &Path, _: &Path, _: &str| Err(refused("sync_failed", "no")));
    assert!(failed.get("source_trusted").is_none(), "a failed copy answers no trust: {failed}");
}

/// Live journey (2026-11-10): `cmux chat --on vm:new --from-folder` from a folder this Mac had never
/// trusted leased a machine, copied the folder, and only then was refused "… is not a trusted folder on
/// chat-…. Trust it on that machine". The copy is trusted there only when this Mac trusts the folder, so
/// `trust` reads this Mac's answer before any machine is taken: the App refuses the start here, with the fix
/// on this Mac. Unreadable trust answers `trust_unreadable`, never a level the App would refuse on.
#[test]
fn trust_reads_this_macs_level_before_any_machine() {
    let dir = scratch();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let project = root.join("paint");
    std::fs::create_dir_all(&project).unwrap();
    let record = root.join("trust.json");
    let paths = acpmux::trust::Paths {
        claude_json: root.join("claude.json"),
        codex_config: root.join("codex.toml"),
        record: record.clone(),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    };
    let folder = project.to_string_lossy().into_owned();
    let unknown = level_at(&paths, &folder);
    assert_eq!(unknown["ok"], json!(true), "{unknown}");
    assert_eq!(unknown["level"], json!("unknown"), "{unknown}");
    assert_eq!(unknown["folder"], json!(folder));
    std::fs::write(&record, json!({ (folder.clone()): "trusted" }).to_string()).unwrap();
    assert_eq!(level_at(&paths, &folder)["level"], json!("trusted"));
    std::fs::write(&record, json!({ (folder.clone()): "untrusted" }).to_string()).unwrap();
    assert_eq!(level_at(&paths, &folder)["level"], json!("untrusted"));
    std::fs::write(&record, "not json").unwrap();
    let unreadable = level_at(&paths, &folder);
    assert_eq!(unreadable["ok"], json!(false), "{unreadable}");
    assert_eq!(unreadable["error_code"], json!("trust_unreadable"));

    // Usage: an absolute folder and an absolute acpmux home, each once.
    let flags = |args: &[&str]| {
        Flags::parse(&args.iter().map(|s| s.to_string()).collect::<Vec<_>>()).unwrap()
    };
    assert!(super::trust::cli(&flags(&["--folder", "paint", "--acpmux-home", "/h"])).is_none());
    assert!(super::trust::cli(&flags(&["--folder", "/w/paint", "--acpmux-home", "h"])).is_none());
    assert!(super::trust::cli(&flags(&["--folder", "/w/paint"])).is_none());
}

#[test]
fn failed_copy_and_ledger_answers_finish_the_clone_clock() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "");
    let failed =
        copy.run(&path, &|_: &Path, _: &Path, _: &str| Err(refused("sync_failed", "copy refused")));
    assert_eq!(failed["ok"], json!(false));
    assert_eq!(failed["seed_state"], json!("failed"));
    assert_eq!(failed["seed_phase"], json!("copy"));
    assert_eq!(failed["error"], json!("copy refused"));
    assert_copy_timings(&failed);

    // A regular file cannot contain a ledger directory.
    let file = dir.path().join("not-a-directory");
    std::fs::write(&file, "file").unwrap();
    let failed = copy.run(&file.join("ledger.json"), &|_: &Path, _: &Path, _: &str| {
        panic!("cannot copy without a ledger")
    });
    assert_eq!(failed["ok"], json!(false));
    assert_eq!(failed["seed_state"], json!("failed"));
    assert_eq!(failed["seed_phase"], json!("ledger"));
    assert_copy_timings(&failed);
}

#[test]
fn copy_refuses_paths_that_could_escape() {
    let send = key();
    let flags = |extra: &[&str]| {
        let mut args: Vec<String> = [
            "--key",
            send.as_str(),
            "--account",
            ACCOUNT,
            "--machine",
            "vm-a",
            "--socket",
            "/s",
            "--work-root",
            "/home/cmux/work",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        args.extend(extra.iter().map(|s| s.to_string()));
        Flags::parse(&args).unwrap()
    };
    assert!(StartCopy::of(&flags(&["--local", "/Users/me/src/paint"])).is_some());
    assert!(StartCopy::of(&flags(&["--local", "relative"])).is_none());
    assert!(StartCopy::of(&flags(&["--local", "/"])).is_none());
    assert!(StartCopy::of(&flags(&["--local", "/a", "--subpath", "../etc"])).is_none());
    assert!(StartCopy::of(&flags(&["--local", "/a", "--work-root", "relative"])).is_none());
}

/// #28111: a team switch keeps the person signed in. A send of team A never
/// takes, or counts as the person's, team B's machine, and switching back
/// finds team A's pin again.
#[test]
fn a_send_is_kept_under_the_account_it_began_in() {
    const TEAM_B: &str = "user-leo/team-b";
    let mut pins = Ledger::default();
    let key = key();
    pins.record("vm-a", &send(&key));
    let in_b = Send::new(&key, TEAM_B);
    let listed = [machine("vm-a", "spare-a"), machine("vm-b", "spare-b")];
    assert_eq!(pins.machine(&in_b), None);
    assert_eq!(
        pick::destination(&in_b, &mut pins, &listed[1..], &[], true, None),
        Destination::New
    );
    pins.record("vm-b", &in_b);
    assert_eq!(pins.machine(&send(&key)).as_deref(), Some("vm-a"));
    assert_eq!(pins.machine(&in_b).as_deref(), Some("vm-b"));

    // A machine an account's workspace has is that account's binding, not
    // another's; a new send in either account still gets a new machine.
    let only_a = [machine("vm-a", "spare-a")];
    pins.bind("ws-a", ACCOUNT, "vm-a");
    assert_eq!(
        pick::destination(&send(&self::key()), &mut pins, &only_a, &[], true, None),
        Destination::New
    );
    assert_eq!(
        pick::destination(&Send::new(&self::key(), TEAM_B), &mut pins, &only_a, &[], true, None),
        Destination::New
    );
    assert_eq!(pins.workspace_machine("ws-a", TEAM_B), None);
    assert_eq!(pins.workspace_machine("ws-a", &ACCOUNT.to_uppercase()).as_deref(), Some("vm-a"));
}

/// A pin to a machine the App made since its list was read (in its store,
/// not listed yet) is kept; one in neither is gone, and the send gets a new one.
#[test]
fn a_pin_to_a_machine_made_since_the_list_was_read_is_kept() {
    let mut pins = Ledger::default();
    let key = key();
    pins.record("vm-new", &send(&key));
    let listed = [machine("vm-free", "spare")];
    let stored = ["vm-new".to_string()];
    assert_eq!(
        pick::destination(&send(&key), &mut pins, &listed, &stored, true, None),
        Destination::Machine("vm-new".into())
    );
    assert_eq!(
        pick::destination(&send(&key), &mut pins, &listed, &[], true, None),
        Destination::New
    );
    assert_eq!(pins.machine(&send(&key)), None);
}

#[test]
fn plan_and_pin_need_the_account_the_send_began_in() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let key = key();
    let machines = json!([
        {"id": "vm-free", "title": "spare", "created_by": ME, "status": "running", "connected": true, "chats": 0},
    ]);
    let request = |account: Value| {
        json!({"key": key, "account": account, "user": ME, "loaded": true, "machines": machines})
            .to_string()
    };
    assert_eq!(plan(&path, &request(json!(ACCOUNT)))["machine"], json!("vm-free"));
    assert_eq!(pin(&path, &key, ACCOUNT, "vm-free", None)["ok"], json!(true));
    // The same send in another team is another send: its pin is not this one's (it reuses
    // the person's machine the App lists for that team).
    let other = plan(&path, &request(json!("user-leo/team-b")));
    assert_eq!(other["machine"], json!("vm-free"), "{other}");
    // Every answer carries the send's own keys (`moves::cli` refuses one without them), lowercased
    // by `Keys::of`; the App reads them back from the plan, never rebuilds them from its UUID.
    let create_key = format!("cloud-start-chat-{}", key.to_lowercase());
    assert_eq!(other["create_key"], json!(create_key), "{other}");
    let retry =
        json!({"key": key, "account": ACCOUNT, "user": ME, "loaded": false, "machines": []});
    assert_eq!(plan(&path, &retry.to_string())["machine"], json!("vm-free"));
    assert_eq!(plan(&path, &request(json!("user-leo/\u{7}")))["error_code"], json!("bad_request"));
    assert_eq!(plan(&path, &request(json!("x".repeat(513))))["error_code"], json!("bad_request"));
    let missing = json!({"key": key, "user": ME, "loaded": true, "machines": machines});
    assert_eq!(plan(&path, &missing.to_string())["error_code"], json!("bad_request"));
    assert_eq!(pin(&path, &key, "user-leo/team-b", "vm-made", None)["ok"], json!(true));
    let in_b =
        Ledger::update(&path, |pins| pins.machine(&Send::new(&key, "user-leo/team-b"))).unwrap();
    assert_eq!(in_b.as_deref(), Some("vm-made"));
}

/// SW-00 (#29046): a ledger that cannot be read never reads as empty, which
/// would make a retry pick and copy afresh. The send is refused and the file's
/// bytes are kept as they were.
#[test]
fn an_unreadable_ledger_refuses_the_send_and_keeps_its_bytes() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "");
    let pushed = RefCell::new(Vec::<String>::new());
    let push = |_: &Path, _: &Path, remote: &str| {
        pushed.borrow_mut().push(remote.to_string());
        Ok(json!({}))
    };
    assert_eq!(pin(&path, &copy.key, ACCOUNT, "vm-a", None)["ok"], json!(true));
    assert_eq!(copy.run(&path, &push)["copied"], json!(true));
    let whole = std::fs::read(&path).unwrap();
    let cut = &whole[..whole.len() / 2];
    std::fs::write(&path, cut).unwrap();

    let retry =
        json!({"key": copy.key, "account": ACCOUNT, "user": ME, "loaded": true, "machines": []});
    let answer = plan(&path, &retry.to_string());
    assert_eq!(answer["error_code"], json!("ledger_failed"), "{answer}");
    assert!(!path.exists(), "the unreadable ledger is moved aside, not written over");
    let aside: Vec<_> = std::fs::read_dir(path.parent().unwrap())
        .unwrap()
        .filter_map(|entry| entry.ok().map(|entry| entry.path()))
        .filter(|kept| kept.to_string_lossy().contains(".unreadable-"))
        .collect();
    assert_eq!(aside.len(), 1, "{aside:?}");
    assert_eq!(std::fs::read(&aside[0]).unwrap(), cut);
    // Later sends start again; a copy then goes to a new folder, never over the first one.
    let again = copy.run(&path, &push);
    assert_eq!(again["copied"], json!(true));
    assert_eq!(pushed.borrow().len(), 2);
    assert_ne!(pushed.borrow()[0], pushed.borrow()[1]);

    // A ledger that cannot be read at all refuses and is left alone.
    let busy = scratch();
    let unreadable = ledger_in(busy.path());
    std::fs::create_dir_all(&unreadable).unwrap();
    assert_eq!(plan(&unreadable, &retry.to_string())["error_code"], json!("ledger_failed"));
    assert_eq!(
        pin(&unreadable, &copy.key, ACCOUNT, "vm-a", None)["error_code"],
        json!("ledger_failed")
    );
    assert!(unreadable.is_dir());
}

/// A copy that did not finish (cut off, or its answer lost: SW-00, #29046)
/// is resumed by its retry, after a relaunch too: the retry pushes into the
/// same folder, where the push's saved record skips what already landed. No
/// chat opened there yet (a chat opens only once its copy finished), so
/// nothing a chat changed is written over.
#[test]
fn a_retry_of_a_copy_that_did_not_finish_resumes_its_folder() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "app");
    let (seen, results) = pushes(vec![Err("timeout"), Ok(())]);
    let push = |_: &Path, _: &Path, remote: &str| {
        seen.borrow_mut().push(remote.to_string());
        results.borrow_mut().remove(0).map(|()| json!({})).map_err(|code| refused(code, "lost"))
    };
    assert_eq!(copy.run(&path, &push)["error_code"], json!("timeout"));
    let retry = StartCopy { key: copy.key.to_uppercase(), ..copy.clone() }.run(&path, &push);
    assert_eq!(retry["copied"], json!(true));
    let seen = seen.borrow();
    assert_eq!(seen.len(), 2);
    assert_eq!(seen[0], seen[1], "the retry started over in a new folder");
    assert_eq!(retry["folder"], json!(seen[1]));
    // Once finished, it is the send's copy: no third push.
    let count = RefCell::new(0);
    let never = |_: &Path, _: &Path, _: &str| {
        *count.borrow_mut() += 1;
        Ok(json!({}))
    };
    assert_eq!(copy.run(&path, &never)["chat"], retry["chat"]);
    assert_eq!(*count.borrow(), 0);
}

/// Two copies of one send at once (the CLI can be run twice) each get a folder
/// of their own: neither writes over the other.
#[test]
fn two_copies_of_one_send_at_once_never_share_a_folder() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "");
    let seen = RefCell::new(Vec::<String>::new());
    let inner = |_: &Path, _: &Path, remote: &str| {
        seen.borrow_mut().push(remote.to_string());
        Ok(json!({}))
    };
    let outer = |_: &Path, _: &Path, remote: &str| {
        // The second copy starts while the first one's push runs.
        assert_eq!(copy.run(&path, &inner)["copied"], json!(true));
        seen.borrow_mut().push(remote.to_string());
        Ok(json!({}))
    };
    assert_eq!(copy.run(&path, &outer)["copied"], json!(true));
    let seen = seen.borrow();
    assert_eq!(seen.len(), 2);
    assert_ne!(seen[0], seen[1]);
}

/// A retry finds its unfinished copy's folder held by a copy still running
/// (another process): it takes a folder of its own; once that copy is gone
/// (its process ended), the next retry resumes the folder.
#[test]
fn a_retry_resumes_its_folder_only_when_no_live_copy_holds_it() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "");
    let seen = RefCell::new(Vec::<String>::new());
    let fails = |_: &Path, _: &Path, remote: &str| {
        seen.borrow_mut().push(remote.to_string());
        Err(refused("fs.failure", "cut off"))
    };
    assert_eq!(copy.run(&path, &fails)["error_code"], json!("fs.failure"));
    let place =
        Ledger::update(&path, |pins| pins.copy_place(&send(&copy.key), "vm-a")).unwrap().unwrap();
    // A live copy holds it (its lease, as another process would).
    let held = Lease::take(&path, &send(&copy.key), "vm-a", &place).unwrap();
    assert!(Lease::take(&path, &send(&copy.key), "vm-a", &place).is_none());
    assert_eq!(copy.run(&path, &fails)["error_code"], json!("fs.failure"));
    drop(held);
    let ok = |_: &Path, _: &Path, remote: &str| {
        seen.borrow_mut().push(remote.to_string());
        Ok(json!({}))
    };
    let done = copy.run(&path, &ok);
    assert_eq!(done["copied"], json!(true), "{done}");
    let seen = seen.borrow();
    assert_eq!(seen.len(), 3);
    assert_ne!(seen[1], seen[0], "a live copy's folder was shared");
    // The second try's folder was left by a copy now gone, so the third
    // resumes that one (the newest unfinished copy).
    assert_eq!(seen[2], seen[1]);
}

/// The disk's root, the system's top folders and the home folder itself are
/// never copied; a project below one is.
#[test]
fn a_copy_of_the_root_a_system_folder_or_home_is_refused() {
    let home = Path::new("/Users/me");
    for broad in [
        "/",
        "/System",
        "/Library",
        "/Applications",
        "/usr",
        "/bin",
        "/sbin",
        "/private",
        "/etc",
        "/var",
        "/Volumes",
        "/Volumes/",
        "/Users/me",
        "/Users/me/",
    ] {
        assert!(too_broad(broad, Some(home)), "{broad}");
    }
    for project in ["/Users/me/src/paint", "/Volumes/ssd/paint", "/usr/local/src/app", "/opt/proj"]
    {
        assert!(!too_broad(project, Some(home)), "{project}");
    }
    let dir = scratch();
    let path = ledger_in(dir.path());
    let never = |_: &Path, _: &Path, _: &str| -> Result<Value, Value> { panic!("copied") };
    let answer = copy_of("/System", "").run(&path, &never);
    assert_eq!(answer["error_code"], json!("folder_too_broad"), "{answer}");
}

/// Router review at 83b8b35: the sends the App kept in its user defaults
/// before cmux-tui did carry over on upgrade. A send in flight keeps its
/// machine and its finished copy under the account it began in; a send kept
/// under no account is left out.
#[test]
fn the_sends_the_app_kept_before_carry_over_once() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let (pinned, copied, newer) = (key(), key(), key());
    // As the App's `JSONEncoder` wrote `CloudStartChat.Destinations`, oldest first.
    let kept = json!([
        {"key": format!("{}@{ACCOUNT}", key()), "machineID": "vm-overwritten"},
        {"key": format!("{pinned}@{ACCOUNT}"), "machineID": "vm-pinned"},
        {"key": format!("{copied}@user-leo/team-b"), "machineID": "vm-b", "place": "chats/x/1", "copiedChat": "/w/chats/x/1/paint"},
        {"key": newer, "machineID": "vm-no-account"},
        {"key": format!("{newer}@{ACCOUNT}"), "machineID": "vm-old-try"},
    ]);
    assert_eq!(pin(&path, &newer, ACCOUNT, "vm-newer", None)["ok"], json!(true));
    let answer = import(&path, &kept.to_string());
    assert_eq!(answer["imported"], json!(3), "{answer}");
    let ledger = Ledger::update(&path, |pins| pins.clone()).unwrap();
    assert_eq!(ledger.machine(&send(&pinned)).as_deref(), Some("vm-pinned"));
    // This ledger's own entry for a send wins over the App's older one.
    assert_eq!(ledger.machine(&send(&newer)).as_deref(), Some("vm-newer"));
    let in_b = Send::new(&copied, "user-leo/team-b");
    assert_eq!(ledger.copied_chat(&in_b, "vm-b").as_deref(), Some("/w/chats/x/1/paint"));
    assert_eq!(ledger.machine(&send(&copied)), None, "kept under team-b only");
    // The retry of the pinned send goes back to its machine; the copied one does not copy again.
    let retry =
        json!({"key": pinned, "account": ACCOUNT, "user": ME, "loaded": false, "machines": []});
    assert_eq!(plan(&path, &retry.to_string())["machine"], json!("vm-pinned"));
    let copy = StartCopy {
        key: copied,
        account: "user-leo/team-b".into(),
        machine: "vm-b".into(),
        ..copy_of("/a", "")
    };
    let never = |_: &Path, _: &Path, _: &str| -> Result<Value, Value> { panic!("copied again") };
    assert_eq!(copy.run(&path, &never)["copied"], json!(false));
    // Taking the same list in again changes nothing; one that is not a list is refused.
    assert_eq!(import(&path, &kept.to_string())["imported"], json!(0));
    assert_eq!(import(&path, "{")["error_code"], json!("bad_request"));
}

/// `pick::destination` alone never hands a new send a machine: a Mac workspace's later sends
/// never take the machine an earlier send made, busy, paused or not yet listed. Only a retry of a
/// send stays on its first try's machine. Reusing the person's open machine is `pick::reuse`'s
/// separate step in `plan` (two_cloud_chats_share_one_machine).
#[test]
fn destination_alone_gives_a_new_send_no_machine_even_in_a_workspace_that_has_one() {
    let mut pins = Ledger::default();
    let to = |pins: &mut Ledger, listed: &[Candidate], loaded: bool| {
        pick::destination(&send(&key()), pins, listed, &[], loaded, None)
    };
    assert_eq!(to(&mut pins, &[], true), Destination::New);
    // The App made vm-a and pinned it to the workspace (`pin --workspace`).
    assert!(pick::claim(&mut pins, "ws-a", ACCOUNT, "vm-a"));
    let listed = [machine("vm-a", "cloud-chats"), machine("vm-free", "spare")];
    assert_eq!(to(&mut pins, &listed, true), Destination::New);
    assert!(pick::claim(&mut pins, "ws-b", ACCOUNT, "vm-b"));
    let listed = [listed[0].clone(), listed[1].clone(), machine("vm-b", "cloud-chats-2")];
    // A second send in ws-a or ws-b, its machine listed or not yet listed: a new one.
    assert_eq!(to(&mut pins, &listed, true), Destination::New);
    assert_eq!(to(&mut pins, &listed[..1], true), Destination::New);
    assert_eq!(to(&mut pins, &[], false), Destination::New);
    // The bindings still record each workspace's first machine.
    assert_eq!(pins.workspace_machine("ws-a", ACCOUNT).as_deref(), Some("vm-a"));
    assert_eq!(pins.workspace_machine("ws-b", ACCOUNT).as_deref(), Some("vm-b"));
}

/// The user, 2026-11-24, on a machine list of cloud-chats … cloud-chats-7: "i should be making a
/// new machine every time i press enter on the chat?" Two Cloud chats share one machine: the
/// second plan reuses the machine the first made (open, or paused: the start resumes it), and a
/// retry of the first send still answers its machine.
#[test]
fn two_cloud_chats_share_one_machine() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let request = |key: &str, machines: &Value, loaded: bool| {
        json!({"key": key, "account": ACCOUNT, "workspace": "ws-a", "user": ME, "loaded": loaded,
            "machines": machines})
        .to_string()
    };
    let (first, second) = (key(), key());
    let planned = plan(&path, &request(&first, &json!([]), true));
    assert_eq!(planned["ok"], json!(true), "{planned}");
    assert_eq!(planned["machine"], Value::Null, "{planned}");
    assert_eq!(planned["create_key"], json!(Keys::of(&first).create));
    // The App made vm-a for the first send and pinned it to it and the workspace.
    assert_eq!(pin(&path, &first, ACCOUNT, "vm-a", Some("ws-a"))["ok"], json!(true));

    let listed = json!([
        {"id": "vm-a", "title": "cloud-chats", "created_by": ME, "status": "running", "connected": true},
    ]);
    let next = plan(&path, &request(&second, &listed, true));
    assert_eq!(next["ok"], json!(true), "{next}");
    assert_eq!(next["machine"], json!("vm-a"), "{next}");
    assert_eq!(next["new_name"], Value::Null, "{next}");
    // A third chat, its machine paused: the same machine (the start resumes it), never a new one.
    let paused = json!([
        {"id": "vm-a", "title": "cloud-chats", "created_by": ME, "status": "paused", "connected": false},
    ]);
    assert_eq!(plan(&path, &request(&key(), &paused, true))["machine"], json!("vm-a"));
    // An open machine of the person's goes before a paused one; a teammate's, a fleet VM and a
    // failed one never.
    let several = json!([
        {"id": "vm-paused", "title": "cloud-chats-2", "created_by": ME, "status": "paused"},
        {"id": "vm-mate", "title": "cloud-chats-3", "created_by": TEAMMATE, "status": "running", "connected": true},
        {"id": "vm-fleet", "title": "fs-lane-1", "created_by": ME, "status": "running", "connected": true},
        {"id": "vm-failed", "title": "cloud-chats-4", "created_by": ME, "status": "failed", "connected": true},
        {"id": "vm-open", "title": "auto-demo", "created_by": ME, "status": "running"},
    ]);
    assert_eq!(plan(&path, &request(&key(), &several, true))["machine"], json!("vm-open"));
    let none_mine = json!([
        {"id": "vm-mate", "title": "cloud-chats", "created_by": TEAMMATE, "status": "running", "connected": true},
        {"id": "vm-fleet", "title": "fs-lane-1", "created_by": ME, "status": "running", "connected": true},
    ]);
    let fresh = plan(&path, &request(&key(), &none_mine, true));
    assert_eq!(fresh["machine"], Value::Null, "{fresh}");
    assert_eq!(fresh["new_name"], json!("cloud-chats-2"), "{fresh}");
    // A send that asks for what the open machine may not be makes a new one: a Cloud image of its
    // own (the Environment picker), or a size above the chat size.
    for asks in [json!({"environment": "env_0123456789abcdef01234567"}), json!({"size": "lg"})] {
        let mut body: Value = serde_json::from_str(&request(&key(), &listed, true)).unwrap();
        body.as_object_mut().unwrap().extend(asks.as_object().unwrap().clone());
        let own = plan(&path, &body.to_string());
        assert_eq!(own["machine"], Value::Null, "{asks}: {own}");
    }
    // A retry of the first send stays on its machine.
    assert_eq!(plan(&path, &request(&first, &listed, true))["machine"], json!("vm-a"));
    assert_eq!(plan(&path, &request(&first, &json!([]), false))["machine"], json!("vm-a"));
}

/// Production GUI environments probe, run 46120614401: the automatic path's first Cloud chat reused the
/// person's paused `probe-link-connect`, which never came up, and the send ended on "probe-link-connect
/// didn't connect. Retry once it's online." A reused machine that can't connect is left for a new one
/// (cmux#64395's general fix): the plan says the machine `falls_back`, and planned again with it
/// `unreachable` the send makes a new `cloud-chats-N`, or reuses another machine of the person's. A
/// machine the person named, or one made for this send, never falls back.
#[test]
fn a_reused_machine_that_cannot_connect_falls_back_to_a_new_one() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let request = |key: &str, machines: &Value, extra: Value| {
        let mut body = json!({"key": key, "account": ACCOUNT, "workspace": "ws-a", "user": ME,
            "loaded": true, "machines": machines});
        body.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        body.to_string()
    };
    let paused = json!([
        {"id": "vm-stuck", "title": "probe-link-connect", "created_by": ME, "status": "paused"},
        {"id": "vm-chats", "title": "cloud-chats", "created_by": TEAMMATE, "status": "running", "connected": true},
    ]);
    let send = key();
    let first = plan(&path, &request(&send, &paused, json!({})));
    assert_eq!(first["machine"], json!("vm-stuck"), "{first}");
    assert_eq!(first["falls_back"], json!(true), "{first}");
    // It didn't connect: planned again with it unreachable, the same send makes a new machine named
    // apart from every listed one, and its pin to the stuck machine is gone.
    let again = plan(&path, &request(&send, &paused, json!({"unreachable": ["vm-stuck"]})));
    assert_eq!(again["ok"], json!(true), "{again}");
    assert_eq!(again["machine"], Value::Null, "{again}");
    assert_eq!(again["new_name"], json!("cloud-chats-2"), "{again}");
    let kept = Ledger::update(&path, |pins| pins.clone()).unwrap();
    assert_eq!(kept.machine(&self::send(&send)), None);
    // With another machine of the person's open, the fallback reuses that one instead.
    let two = json!([
        {"id": "vm-stuck", "title": "probe-link-connect", "created_by": ME, "status": "paused"},
        {"id": "vm-other", "title": "cloud-chats", "created_by": ME, "status": "paused"},
    ]);
    let other = key();
    assert_eq!(plan(&path, &request(&other, &two, json!({})))["machine"], json!("vm-stuck"));
    let moved = plan(&path, &request(&other, &two, json!({"unreachable": ["vm-stuck"]})));
    assert_eq!(moved["machine"], json!("vm-other"), "{moved}");
    assert_eq!(moved["falls_back"], json!(true), "{moved}");
    // A machine the person named stays theirs: no fallback, and `unreachable` doesn't move it.
    let named = key();
    let chosen = plan(
        &path,
        &request(&named, &paused, json!({"machine": "vm-stuck", "unreachable": ["vm-stuck"]})),
    );
    assert_eq!(chosen["machine"], json!("vm-stuck"), "{chosen}");
    assert_eq!(chosen["falls_back"], json!(false), "{chosen}");
    // A machine made for this send keeps its pin (its own start bounds and replaces it): no fallback.
    let made = key();
    let planned = plan(&path, &request(&made, &json!([]), json!({})));
    assert_eq!(planned["machine"], Value::Null, "{planned}");
    assert_eq!(
        super::create_begin(&path, &made, ACCOUNT, "cloud-chats", &Keys::of(&made).create)["ok"],
        json!(true)
    );
    assert_eq!(pin(&path, &made, ACCOUNT, "vm-made", Some("ws-b"))["ok"], json!(true));
    let listed =
        json!([{"id": "vm-made", "title": "cloud-chats", "created_by": ME, "status": "starting"}]);
    let retry = plan(&path, &request(&made, &listed, json!({"unreachable": ["vm-made"]})));
    assert_eq!(retry["machine"], json!("vm-made"), "{retry}");
    assert_eq!(retry["falls_back"], json!(false), "{retry}");
}

/// A machine one workspace has is never given to another: not by a plan, and
/// not by a pin (a send of workspace B pinned to A's machine runs there, but
/// the machine stays A's alone).
#[test]
fn a_machine_bound_to_one_workspace_is_not_taken_by_another() {
    let mut pins = Ledger::default();
    assert!(pick::claim(&mut pins, "ws-a", ACCOUNT, "vm-a"));
    let listed = [machine("vm-a", "cloud-chats")];
    assert_eq!(
        pick::destination(&send(&key()), &mut pins, &listed, &[], true, None),
        Destination::New
    );
    assert!(!pick::claim(&mut pins, "ws-b", ACCOUNT, "vm-a"));
    assert_eq!(pins.workspace_machine("ws-b", ACCOUNT), None);
    // The same workspace may claim it again; another account's workspace of that id is apart.
    assert!(pick::claim(&mut pins, "ws-a", ACCOUNT, "vm-a"));
    assert!(pick::claim(&mut pins, "ws-b", "user-leo/team-b", "vm-a"));

    let dir = scratch();
    let path = ledger_in(dir.path());
    let first = key();
    assert_eq!(pin(&path, &first, ACCOUNT, "vm-a", Some("ws-a"))["ok"], json!(true));
    // A retry of ws-a's send from ws-b stays on vm-a, but ws-b does not get it.
    let retry = json!({"key": first, "account": ACCOUNT, "workspace": "ws-b", "user": ME, "loaded": false, "machines": []});
    assert_eq!(plan(&path, &retry.to_string())["machine"], json!("vm-a"));
    assert_eq!(pin(&path, &key(), ACCOUNT, "vm-a", Some("ws-b"))["ok"], json!(true));
    let kept = Ledger::update(&path, |pins| pins.clone()).unwrap();
    assert_eq!(kept.workspace_machine("ws-a", ACCOUNT).as_deref(), Some("vm-a"));
    assert_eq!(kept.workspace_machine("ws-b", ACCOUNT), None);
}

#[test]
fn a_retry_stays_on_its_first_trys_machine_even_after_its_workspace_moved_on() {
    let mut pins = Ledger::default();
    let first = key();
    pins.record("vm-a", &send(&first));
    pins.bind("ws-a", ACCOUNT, "vm-b");
    let listed = [machine("vm-a", "a"), machine("vm-b", "b")];
    assert_eq!(
        pick::destination(&send(&first), &mut pins, &listed, &[], true, None),
        Destination::Machine("vm-a".into())
    );
}

#[test]
fn plan_and_pin_keep_a_retrys_machine_across_a_relaunch() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let first = key();
    let request = |key: &str, workspace: &str, machines: &Value| {
        json!({"key": key, "account": ACCOUNT, "workspace": workspace, "user": ME, "loaded": true, "machines": machines})
            .to_string()
    };
    let busy = json!([
        {"id": "vm-busy", "title": "spare", "created_by": TEAMMATE, "status": "running", "connected": true, "chats": 1},
    ]);
    let answer = plan(&path, &request(&first, "ws-a", &busy));
    assert_eq!(answer["ok"], json!(true));
    assert_eq!(answer["machine"], Value::Null, "{answer}");
    assert_eq!(pin(&path, &first, ACCOUNT, "vm-a", Some("ws-a"))["ok"], json!(true));

    let listed = json!([
        {"id": "vm-free", "title": "spare", "created_by": ME, "status": "running", "connected": true, "chats": 0},
        {"id": "vm-a", "title": "cloud-chats", "created_by": ME, "status": "running", "connected": true, "chats": 1},
    ]);
    // A new send in ws-a reuses ws-a's vm-a; one in ws-b reuses the machine sent to last (vm-a).
    assert_eq!(plan(&path, &request(&key(), "ws-a", &listed))["machine"], json!("vm-a"));
    let second = key();
    assert_eq!(plan(&path, &request(&second, "ws-b", &listed))["machine"], json!("vm-a"));
    assert_eq!(pin(&path, &second, ACCOUNT, "vm-b", Some("ws-b"))["ok"], json!(true));
    // After a relaunch, each send's retry stays on its own machine.
    let relaunched = Ledger::update(&path, |pins| pins.clone()).unwrap();
    assert_eq!(relaunched.machine(&send(&first)).as_deref(), Some("vm-a"));
    assert_eq!(relaunched.machine(&send(&second)).as_deref(), Some("vm-b"));
    assert_eq!(relaunched.workspace_machine("ws-a", ACCOUNT).as_deref(), Some("vm-a"));
    assert_eq!(relaunched.workspace_machine("ws-b", ACCOUNT).as_deref(), Some("vm-b"));
    assert_eq!(plan(&path, &request(&first, "ws-a", &listed))["machine"], json!("vm-a"));
    // Router review at 6b62dda: two first sends of one workspace that both planned a new
    // machine race to pin; the first pin wins the workspace and the later machine keeps only its send.
    let racing = key();
    assert_eq!(pin(&path, &racing, ACCOUNT, "vm-race", Some("ws-a"))["ok"], json!(true));
    let raced = Ledger::update(&path, |pins| pins.clone()).unwrap();
    assert_eq!(raced.workspace_machine("ws-a", ACCOUNT).as_deref(), Some("vm-a"));
    assert_eq!(raced.machine(&send(&racing)).as_deref(), Some("vm-race"));
    // vm-a fails: a retry of the first send whose machine is gone from the list picks afresh,
    // the person's other machine.
    let failed = json!([
        {"id": "vm-other", "title": "spare", "created_by": ME, "status": "running", "connected": true},
    ]);
    assert_eq!(plan(&path, &request(&first, "ws-a", &failed))["machine"], json!("vm-other"));

    // A ledger written before workspaces (the sends' list alone) still reads.
    let older = scratch();
    let older_path = ledger_in(older.path());
    std::fs::create_dir_all(older_path.parent().unwrap()).unwrap();
    let pinned = key();
    std::fs::write(
        &older_path,
        json!([{"key": pinned.to_lowercase(), "account": ACCOUNT, "machine_id": "vm-old"}])
            .to_string(),
    )
    .unwrap();
    let retry = json!({"key": pinned, "account": ACCOUNT, "workspace": "ws-a", "user": ME, "loaded": false, "machines": []});
    assert_eq!(plan(&older_path, &retry.to_string())["machine"], json!("vm-old"));
    let relaunched = Ledger::update(&older_path, |pins| pins.clone()).unwrap();
    assert_eq!(relaunched.workspace_machine("ws-a", ACCOUNT).as_deref(), Some("vm-old"));

    for bad in ["", &"w".repeat(129), "ws\u{0}a"] {
        assert!(!valid_workspace(bad));
        assert_eq!(
            plan(&path, &request(&key(), bad, &json!([])))["error_code"],
            json!("bad_request")
        );
    }
}

#[test]
fn the_ledger_keeps_the_newest_workspaces_apart_from_the_sends() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    Ledger::update(&path, |pins| {
        pins.bind("ws-first", ACCOUNT, "vm-first");
        for index in 0..=LIMIT {
            pins.record(&format!("vm-{index}"), &send(&key()));
        }
    })
    .unwrap();
    // Many sends later, the workspace still has its machine.
    let kept = Ledger::update(&path, |pins| pins.clone()).unwrap();
    assert_eq!(kept.workspace_machine("ws-first", ACCOUNT).as_deref(), Some("vm-first"));
    Ledger::update(&path, |pins| {
        for index in 0..WORKSPACE_LIMIT {
            pins.bind(&format!("ws-{index}"), ACCOUNT, &format!("vm-ws-{index}"));
        }
    })
    .unwrap();
    let kept = Ledger::update(&path, |pins| pins.clone()).unwrap();
    assert_eq!(kept.workspace_machine("ws-first", ACCOUNT), None);
    assert_eq!(kept.workspace_machine("ws-0", ACCOUNT).as_deref(), Some("vm-ws-0"));
}

/// Leo, 2026-10-31: he "picked zesty-indigo-lemur in the machine picker, but the chat stayed on
/// sr2-tunnel-probe". Another machine picked for a send whose first try did not run there re-pins
/// the send (`pin`): its retry plans the picked machine, copies afresh there, and the workspace takes
/// the picked machine too.
#[test]
fn a_repick_moves_a_sends_retry_to_the_picked_machine() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let send_key = key();
    let machines = json!([
        {"id": "vm-sr2", "title": "sr2-tunnel-probe", "created_by": ME, "status": "running", "connected": true, "chats": 0},
        {"id": "vm-zesty", "title": "zesty-indigo-lemur", "created_by": ME, "status": "running", "connected": true, "chats": 0},
    ]);
    let request = json!({"key": send_key, "account": ACCOUNT, "workspace": "ws-a", "user": ME, "loaded": true, "machines": machines})
        .to_string();
    // A first send reuses the person's open machine (pick.rs: never a fleet VM such as sr2-*).
    assert_eq!(plan(&path, &request)["machine"], json!("vm-zesty"));
    let (from, to) = ("vm-sr2", "vm-zesty");
    assert_eq!(pin(&path, &send_key, ACCOUNT, from, Some("ws-a"))["ok"], json!(true));
    // The first try's copy finished there.
    let copy = StartCopy {
        key: send_key.clone(),
        machine: from.into(),
        ..copy_of("/Users/me/src/paint", "")
    };
    let pushes = RefCell::new(0);
    let push = |_: &Path, _: &Path, _: &str| {
        *pushes.borrow_mut() += 1;
        Ok(json!({}))
    };
    assert_eq!(copy.run(&path, &push)["copied"], json!(true));
    // Without the repick, the retry stays where it was.
    assert_eq!(plan(&path, &request)["machine"], json!(from));
    // The person picks the other machine.
    assert_eq!(pin(&path, &send_key, ACCOUNT, to, Some("ws-a"))["ok"], json!(true));
    assert_eq!(plan(&path, &request)["machine"], json!(to));
    let moved = StartCopy { machine: to.into(), ..copy }.run(&path, &push);
    assert_eq!(moved["copied"], json!(true), "{moved}");
    assert_eq!(*pushes.borrow(), 2);
    let pins = Ledger::update(&path, |pins| pins.clone()).unwrap();
    assert_eq!(pins.workspace_machine("ws-a", ACCOUNT).as_deref(), Some(to));
}

const ENV: &str = "env_0123456789abcdef01234567";

#[test]
fn the_folders_github_remote_is_the_repo() {
    for url in [
        "https://github.com/manaflow-ai/cmux.git",
        "https://github.com/manaflow-ai/cmux",
        "https://github.com/manaflow-ai/cmux/",
        "git@github.com:manaflow-ai/cmux.git",
        "ssh://git@github.com/manaflow-ai/cmux.git",
        "https://user@GitHub.com/manaflow-ai/cmux",
        "HTTPS://github.com/manaflow-ai/cmux.git",
        "github.com:manaflow-ai/cmux",
    ] {
        assert_eq!(github_repo(url).as_deref(), Some("manaflow-ai/cmux"), "{url}");
    }
    for url in [
        "https://gitlab.com/manaflow-ai/cmux.git",
        "https://github.com/manaflow-ai",
        "https://github.com/a/b/c",
        "https://github.com/../x",
        "/srv/git/cmux.git",
        "https://github.com.evil.example/a/b",
        "git@gitlab.com:a/b.git",
        "",
    ] {
        assert_eq!(github_repo(url), None, "{url}");
    }
    assert!(valid_repo("a.b/c_d-e"));
    assert!(!valid_repo(&format!("o/{}", "n".repeat(140))));
    assert!(valid_environment(ENV));
    assert!(valid_environment("denv_0123456789abcdef01234567"));
    for bad in ["env_0123", "env_0123456789ABCDEF01234567", "abc_0123456789abcdef01234567"] {
        assert!(!valid_environment(bad), "{bad}");
    }
}

#[test]
fn plan_answers_the_folders_repo_and_echoes_the_environment() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let folder = dir.path().join("project");
    let sub = folder.join("web");
    std::fs::create_dir_all(folder.join(".git")).unwrap();
    std::fs::create_dir_all(&sub).unwrap();
    std::fs::write(folder.join(".git/config"), "[core]\n\tbare = false\n").unwrap();
    let request = |environment: Value| {
        json!({"key": key(), "account": ACCOUNT, "user": ME, "loaded": true, "machines": [],
               "local": folder.to_str().unwrap(), "environment": environment})
        .to_string()
    };
    // No origin: no repo, and the send still plans.
    let answer = plan(&path, &request(Value::Null));
    assert_eq!(answer["ok"], json!(true), "{answer}");
    assert_eq!(answer["repo"], Value::Null);
    assert_eq!(answer["environment"], Value::Null);
    std::fs::write(
        folder.join(".git/config"),
        "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = git@github.com:manaflow-ai/cmux.git\n",
    )
    .unwrap();
    let answer = plan(&path, &request(json!(ENV)));
    assert_eq!(answer["repo"], json!("manaflow-ai/cmux"), "{answer}");
    assert_eq!(answer["environment"], json!(ENV));
    assert_eq!(plan(&path, &request(json!("env_nope")))["error_code"], json!("bad_request"));
    // A subfolder of the repository, and a worktree whose `.git` file points at it, answer its repo.
    let in_sub =
        json!({"key": key(), "account": ACCOUNT, "local": sub.to_str().unwrap()}).to_string();
    assert_eq!(plan(&path, &in_sub)["repo"], json!("manaflow-ai/cmux"));
    let worktree = dir.path().join("wt");
    std::fs::create_dir_all(folder.join(".git/worktrees/wt")).unwrap();
    std::fs::create_dir_all(&worktree).unwrap();
    std::fs::write(folder.join(".git/worktrees/wt/commondir"), "../..\n").unwrap();
    std::fs::write(
        worktree.join(".git"),
        format!("gitdir: {}\n", folder.join(".git/worktrees/wt").display()),
    )
    .unwrap();
    let in_worktree =
        json!({"key": key(), "account": ACCOUNT, "local": worktree.to_str().unwrap()}).to_string();
    assert_eq!(plan(&path, &in_worktree)["repo"], json!("manaflow-ai/cmux"));
    // A folder that is not there, an empty one and a relative one answer no repo.
    for local in ["/nonexistent/cmux-test", "", "project"] {
        let request = json!({"key": key(), "account": ACCOUNT, "local": local}).to_string();
        assert_eq!(plan(&path, &request)["repo"], Value::Null, "{local:?}");
    }
    let config = "[remote \"upstream\"]\n url = a\n[Remote \"origin\"]\n URL = \"b\"\n[branch \"main\"]\n url = c\n";
    assert_eq!(origin_url(config), Some("b".into()));
    assert_eq!(origin_url("[remote \"upstream\"]\n url = a\n"), None);
}

fn flags(args: &[&str]) -> Flags {
    Flags::parse(&args.iter().map(|arg| arg.to_string()).collect::<Vec<_>>()).expect("flags")
}

#[test]
fn ensure_asks_for_the_workspaces_machine_under_the_plans_create_key() {
    let key = key();
    let ensure = Ensure::of(&flags(&[
        "--workspace",
        "ws-1",
        "--key",
        &key,
        "--repo",
        "manaflow-ai/cmux",
        "--environment",
        ENV,
    ]))
    .expect("ensure");
    assert_eq!(
        ensure.body(),
        json!({"clientKey": Keys::of(&key).create, "repo": "manaflow-ai/cmux", "environment": ENV})
    );
    let with_ref = Ensure::of(&flags(&[
        "--workspace",
        "ws-1",
        "--key",
        &key,
        "--repo",
        "a/b",
        "--ref",
        "main",
    ]))
    .unwrap();
    assert_eq!(
        with_ref.body(),
        json!({"clientKey": Keys::of(&key).create, "repo": "a/b", "ref": "main"})
    );
    // `cloud new-machine --environment`: no folder, so no repository; the environment alone names the machine's setup.
    let in_environment =
        Ensure::of(&flags(&["--workspace", &key, "--key", &key, "--environment", ENV])).unwrap();
    assert_eq!(
        in_environment.body(),
        json!({"clientKey": Keys::of(&key).create, "environment": ENV})
    );
    for bad in [
        vec!["--key", key.as_str(), "--repo", "a/b"],
        vec!["--workspace", "ws-1", "--repo", "a/b"],
        vec!["--workspace", "ws-1", "--key", key.as_str()],
        vec!["--workspace", "ws-1", "--key", key.as_str(), "--repo", "not-a-repo"],
        vec![
            "--workspace",
            "ws-1",
            "--key",
            key.as_str(),
            "--repo",
            "a/b",
            "--environment",
            "env_x",
        ],
        vec!["--workspace", "ws-1", "--key", key.as_str(), "--repo", "a/b", "--ref", ""],
    ] {
        assert!(Ensure::of(&flags(&bad)).is_none(), "{bad:?}");
    }
    assert_eq!(percent_segment("ws 1/ä"), "ws%201%2F%C3%A4");
}

#[test]
fn ensures_line_names_the_machine_or_the_platforms_code() {
    use crate::cli::PlatformCallError as E;
    let made = ensure_answer(Ok(json!({
        "workspace": "ws-1", "machine": {"id": "vm-1", "provider": "freestyle"}, "team": "team_p",
        "snapshot": "snap_x", "environment": {"id": "denv_1", "status": "ready"}, "created": true, "boundAt": 1,
    })));
    assert_eq!(
        made,
        json!({"ok": true, "machine": "vm-1", "team": "team_p", "created": true, "snapshot": "snap_x",
               "environment": {"id": "denv_1", "status": "ready"}, "environment_id": "denv_1",
               "setup": {"state": "done", "status": "ready"}})
    );
    let bound = ensure_answer(Ok(json!({"machine": {"id": "vm-1"}, "created": false})));
    assert_eq!(
        (bound["created"].clone(), bound["environment"].clone()),
        (json!(false), Value::Null)
    );
    assert_eq!(ensure_answer(Ok(json!({"created": true})))["error_code"], json!("bad_answer"));
    let not_found = ensure_answer(Err(E::Status {
        status: 404,
        code: "cloud_environment.not_found",
        facts: None,
    }));
    assert_eq!(not_found["error_code"], json!("cloud_environment.not_found"));
    assert_eq!(
        ensure_answer(Err(E::Status { status: 404, code: "", facts: None }))["error_code"],
        json!("unavailable")
    );
    assert_eq!(
        ensure_answer(Err(E::Status { status: 404, code: "not_found", facts: None }))["error_code"],
        json!("unavailable")
    );
    assert_eq!(
        ensure_answer(Err(E::Status { status: 500, code: "", facts: None }))["error_code"],
        json!("refused")
    );
    assert_eq!(ensure_answer(Err(E::Unreachable("x".into())))["error_code"], json!("unreachable"));
}

/// Zero-setup hot start: a new machine for a send from a repository's folder, on the personal account, is the
/// platform's workspace machine, pinned like one the App made; a team's send or a
/// platform that made none keeps the App's own create; one that may have made it refuses the send.
#[test]
fn plan_makes_a_personal_repository_sends_machine_through_the_platform() {
    use crate::cli::PlatformCallError as E;
    let dir = scratch();
    let path = ledger_in(dir.path());
    let folder = dir.path().join("paint");
    std::fs::create_dir_all(folder.join(".git")).unwrap();
    std::fs::write(
        folder.join(".git/config"),
        "[remote \"origin\"]\n\turl = https://github.com/me/paint\n",
    )
    .unwrap();
    let local = folder.to_str().unwrap().to_string();
    let request = |key: &str, account: &str| {
        json!({"key": key, "account": account, "user": ME, "loaded": true, "machines": [], "workspace": "ws-1",
               "local": local, "environment": ENV, "credential_on_stdin": true})
        .to_string()
    };
    let asked = RefCell::new(Vec::new());
    let made = |ensure: &Ensure, credential: &str| -> Result<Value, E> {
        asked.borrow_mut().push((ensure.body(), credential.to_string()));
        Ok(
            json!({"machine": {"id": "vm-hot"}, "team": "team_p", "created": true, "snapshot": "snap_x",
                  "environment": {"id": "denv_1", "status": "ready"}}),
        )
    };
    let key = key();
    let answer = plan_with(&path, &request(&key, "user-leo/"), &mut "token-1\n".as_bytes(), &made);
    assert_eq!(answer["ok"], json!(true), "{answer}");
    assert_eq!(answer["machine"], json!("vm-hot"));
    assert_eq!(answer["ensured"]["environment"], json!({"id": "denv_1", "status": "ready"}));
    assert_eq!(answer["ensured"]["environment_id"], json!("denv_1"));
    assert_eq!(answer["ensured"]["setup"], json!({"state": "done", "status": "ready"}));
    assert_eq!(answer["repo"], json!("me/paint"));
    assert_eq!(
        asked.borrow().as_slice(),
        [(
            json!({"clientKey": Keys::of(&key).create, "repo": "me/paint", "environment": ENV}),
            "token-1".to_string()
        )]
    );
    // Pinned: the retry, before the App's list shows the machine, stays on it and asks the platform nothing.
    let retry =
        json!({"key": key, "account": "user-leo/", "user": ME, "loaded": false, "machines": [],
                       "workspace": "ws-1", "local": local, "credential_on_stdin": true})
        .to_string();
    assert_eq!(
        plan_with(&path, &retry, &mut "token-1\n".as_bytes(), &made)["machine"],
        json!("vm-hot")
    );
    assert_eq!(asked.borrow().len(), 1);

    // With the install token on stdin after the session's, the ensure sends the install token: the
    // platform's machine route verifies a team claim, which the session's lacks (its 401 in production).
    let with_install = plan_with(
        &path,
        &request(&self::key(), "user-leo/"),
        &mut "session-1\ninstall-1\n".as_bytes(),
        &made,
    );
    assert_eq!(with_install["machine"], json!("vm-hot"), "{with_install}");
    assert_eq!(asked.borrow().last().map(|(_, credential)| credential.as_str()), Some("install-1"));

    // A team's send, and a personal one without the credential flag, keep the App's create.
    let never = |_: &Ensure, _: &str| -> Result<Value, E> { panic!("no ensure") };
    let team =
        plan_with(&path, &request(&self::key(), "user-leo/team-a"), &mut "t\n".as_bytes(), &never);
    assert_eq!(
        (team["machine"].clone(), team["new_name"].is_string()),
        (Value::Null, true),
        "{team}"
    );
    let flagless = json!({"key": self::key(), "account": "user-leo/", "local": local}).to_string();
    assert_eq!(plan_with(&path, &flagless, &mut "t\n".as_bytes(), &never)["machine"], Value::Null);

    // A platform that made no machine (no route here, no sign-in) leaves it to the App; no credential reads as 401.
    let no_route = |_: &Ensure, _: &str| -> Result<Value, E> {
        Err(E::Status { status: 404, code: "", facts: None })
    };
    let fallback =
        plan_with(&path, &request(&self::key(), "user-leo/"), &mut "t\n".as_bytes(), &no_route);
    assert_eq!(
        (fallback["ok"].clone(), fallback["machine"].clone()),
        (json!(true), Value::Null),
        "{fallback}"
    );
    let empty = plan_with(&path, &request(&self::key(), "user-leo/"), &mut "".as_bytes(), &never);
    assert_eq!(
        (empty["ok"].clone(), empty["machine"].clone()),
        (json!(true), Value::Null),
        "{empty}"
    );

    // A refused environment, or a failure after which the machine may exist, refuses the send.
    let theirs = |_: &Ensure, _: &str| -> Result<Value, E> {
        Err(E::Status { status: 404, code: "cloud_environment.not_found", facts: None })
    };
    let refused =
        plan_with(&path, &request(&self::key(), "user-leo/"), &mut "t\n".as_bytes(), &theirs);
    assert_eq!(refused["error_code"], json!("cloud_environment.not_found"));
    let lost =
        |_: &Ensure, _: &str| -> Result<Value, E> { Err(E::Unreachable("timed out".into())) };
    assert_eq!(
        plan_with(&path, &request(&self::key(), "user-leo/"), &mut "t\n".as_bytes(), &lost)["error_code"],
        json!("unreachable")
    );
    assert!(made_no_machine(&E::Status {
        status: 503,
        code: "workspace_machine.unconfigured",
        facts: None
    }));
    assert!(!made_no_machine(&E::Status {
        status: 503,
        code: "machine.placement_unavailable",
        facts: None
    }));
    assert!(!made_no_machine(&E::Status { status: 400, code: "machine.conflict", facts: None }));

    // A cap: the App's own create would meet the same cap, so the send is refused with its code.
    let capped = |_: &Ensure, _: &str| -> Result<Value, E> {
        let facts = cmux_cloud_machine::refusals::Facts {
            retryable: Some(false),
            limit: Some(20),
            used: Some(20),
            orphans: Some(3),
            ..Default::default()
        };
        Err(E::Status { status: 403, code: "cloud.quota.vm_limit", facts: Some(facts) })
    };
    let refused =
        plan_with(&path, &request(&self::key(), "user-leo/"), &mut "t\n".as_bytes(), &capped);
    assert_eq!(
        (refused["ok"].clone(), refused["error_code"].clone()),
        (json!(false), json!("cloud.quota.vm_limit")),
        "{refused}"
    );
    // Shown with its reason, final.
    let error = refused["error"].as_str().unwrap();
    assert!(
        error.contains("20 of 20 machines") && error.contains("3 of them left over"),
        "{error}"
    );
    assert_eq!(
        (refused["handling"].clone(), refused["retryable"].clone()),
        (json!("final"), json!(false))
    );

    // A rate limit: the line says to wait its window.
    let limited = ensure_answer(Err(E::Status {
        status: 429,
        code: "cloud.rate_limited",
        facts: Some(cmux_cloud_machine::refusals::Facts {
            retryable: Some(true),
            retry_after_s: Some(42),
            ..Default::default()
        }),
    }));
    assert_eq!(
        (
            limited["handling"].clone(),
            limited["retryable"].clone(),
            limited["retry_after_s"].clone()
        ),
        (json!("retry_after"), json!(true), json!(42)),
        "{limited}"
    );
}

/// Every code of cmux-platform's refusal table (cmux-platform#1192) is the platform's answer for
/// the send: a cap, a plan, a rate limit or a machine's state is shown or retried, never left to
/// the App's own create, which would meet it again. Only a refused sign-in (`auth.forbidden`,
/// the case #30574 wrote the fallback for) still falls back.
#[test]
fn no_platform_refusal_falls_back_to_the_apps_create() {
    use crate::cli::PlatformCallError as E;
    for row in cmux_cloud_machine::refusals::PLATFORM {
        let error = E::Status { status: row.status, code: row.code, facts: None };
        assert_eq!(
            made_no_machine(&error),
            row.code == "auth.forbidden",
            "{} {}",
            row.status,
            row.code
        );
    }
}

/// The reserve's and the bind's plan refusal reach the App with its code (the pane's "This team has
/// no Cloud plan"), not a generic `refused`.
#[test]
fn a_reservation_plan_refusal_keeps_its_code() {
    use crate::cli::PlatformCallError as E;
    let answer = super::reservations::answer(Err(E::Status {
        status: 403,
        code: "cloud.plan.required",
        facts: None,
    }));
    assert_eq!(answer["error_code"], json!("cloud.plan.required"));
    assert_eq!(answer["ok"], json!(false));
}

#[test]
fn setup_state_distinguishes_ran_cached_running_failed_and_no_script() {
    let ran = setup_state(
        &json!({"status": "building", "steps": [
            {"id": "install", "state": "done", "started_at": 1000, "finished_at": 3500}
        ]}),
        false,
    )
    .unwrap();
    assert_eq!(ran, json!({"state": "done", "started_at": 1000, "finished_at": 3500}));

    let cached = setup_state(&json!({"status": "ready", "steps": []}), true).unwrap();
    assert_eq!(cached, json!({"state": "done", "status": "ready"}));

    let running = setup_state(&json!({"status": "building", "steps": []}), false).unwrap();
    assert_eq!(running, json!({"state": "running", "status": "building"}));

    let failed = setup_state(
        &json!({"status": "failed", "steps": [
            {"id": "install", "state": "failed", "detail": "setup exited 1"}
        ]}),
        false,
    )
    .unwrap();
    assert_eq!(failed, json!({"state": "failed", "status": "failed", "error": "setup exited 1"}));

    assert_eq!(setup_state(&json!({"status": "ready", "steps": []}), false), None);
}
/// The copy's answer carries how the push went: a seed, or the copy with why
/// and the GitHub App's install link, and the files left on this Mac.
#[test]
fn a_copy_answers_how_the_push_went() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "");
    let push = |_: &Path, _: &Path, _: &str| {
        Ok(super::pushed_fields(&json!({
            "ok": true, "mode": "copy", "unchanged": false, "bundle_bytes": 0,
            "head": null, "fallback_code": "seed.needs_github", "fallback_why": "private",
            "install_url": "https://github.com/apps/cmux/installations/new",
            "skipped_files": [{"path": ".env", "kind": "secret", "why": "secret"}],
        })))
    };
    let answer = copy.run(&path, &push);
    assert_eq!(answer["copied"], json!(true), "{answer}");
    assert_eq!(answer["mode"], json!("copy"));
    assert_eq!(answer["fallback_code"], json!("seed.needs_github"));
    assert_eq!(answer["install_url"], json!("https://github.com/apps/cmux/installations/new"));
    assert_eq!(answer["skipped_files"][0]["path"], json!(".env"));
    assert!(answer.get("head").is_none() && answer.get("bundle_bytes").is_none(), "{answer}");
}

#[test]
fn project_identity_unifies_git_transports_without_leaking_credentials() {
    for remote in [
        "https://GitHub.com/Owner/Repo.git/",
        "git@github.com:owner/repo",
        "ssh://git@GITHUB.COM:22/OWNER/REPO.GIT",
        "https://user:secret@github.com:443/owner/repo",
        "http://github.com:80/owner/repo",
    ] {
        assert_eq!(
            super::project::remote_key(remote).as_deref(),
            Some("git:github.com/owner/repo"),
            "{remote}"
        );
    }
    assert_eq!(
        super::project::remote_key("git@gitlab.com:Group/Nested/Repo.git").as_deref(),
        Some("git:gitlab.com/group/nested/repo")
    );
    for remote in [
        "",
        "/tmp/repo",
        "file:///tmp/repo",
        "ssh://host:2222/a/b",
        "https://host/a/../b",
        "https://host/a/b?token=secret",
        "https://host/a/b#main",
        "host:a",
        "https://host//a/b",
    ] {
        assert_eq!(super::project::remote_key(remote), None, "{remote}");
    }
}

#[test]
fn project_folder_identity_survives_relaunch_and_distinguishes_installations() {
    let dir = scratch();
    let folder = dir.path().join("project");
    std::fs::create_dir(&folder).unwrap();
    let local = folder.to_str().unwrap();
    let ledger = ledger_in(dir.path());
    let first = super::project::folder_key(&ledger, local).unwrap().unwrap();
    assert!(first.starts_with("folder:"));
    assert_eq!(
        super::project::folder_key(&ledger, local).unwrap().as_deref(),
        Some(first.as_str())
    );
    let another_install = dir.path().join("another-install/destinations.json");
    assert_ne!(
        super::project::folder_key(&another_install, local).unwrap().as_deref(),
        Some(first.as_str())
    );
    let alias = dir.path().join("alias");
    std::os::unix::fs::symlink(&folder, &alias).unwrap();
    assert_eq!(
        super::project::folder_key(&ledger, alias.to_str().unwrap()).unwrap().as_deref(),
        Some(first.as_str())
    );
}

/// One workspace per machine (Leo, 2026-11-06): two workspaces on one project each ensure their own machine,
/// naming no project, and a machine one workspace holds never becomes the other's.
#[test]
fn each_workspace_on_a_project_ensures_its_own_machine() {
    let dir = scratch();
    let ledger = ledger_in(dir.path());
    let folder = dir.path().join("project");
    std::fs::create_dir_all(folder.join(".git")).unwrap();
    std::fs::write(
        folder.join(".git/config"),
        "[remote \"origin\"]\n url = git@gitlab.com:Me/Project.git\n",
    )
    .unwrap();
    let asked = RefCell::new(Vec::new());
    let ensure = |ensure: &Ensure, _: &str| {
        asked.borrow_mut().push(ensure.body());
        let id = format!("machine-{}", asked.borrow().len());
        Ok(json!({"machine": {"id": id}, "created": true}))
    };
    for (workspace, machine) in [("ws-a", "machine-1"), ("ws-b", "machine-2")] {
        let request = json!({"key": key(), "account": "user-leo/", "workspace": workspace,
            "local": folder, "credential_on_stdin": true});
        let answer = plan_with(&ledger, &request.to_string(), &mut "token\n".as_bytes(), &ensure);
        assert_eq!(answer["machine"], json!(machine), "{answer}");
        assert_eq!(answer["project_key"], json!("git:gitlab.com/me/project"), "{answer}");
    }
    assert_eq!(asked.borrow().len(), 2);
    for body in asked.borrow().iter() {
        assert!(body.get("projectKey").is_none(), "{body}");
        assert!(body.get("repo").is_none());
    }
    Ledger::update(&ledger, |pins| {
        assert_eq!(pins.workspace_machine("ws-a", "user-leo/").as_deref(), Some("machine-1"));
        assert_eq!(pins.workspace_machine("ws-b", "user-leo/").as_deref(), Some("machine-2"));
        assert!(!pick::claim(pins, "ws-c", "user-leo/", "machine-1"));
    })
    .unwrap();
}

#[test]
fn project_ensure_accepts_a_folder_without_a_remote() {
    let dir = scratch();
    let ledger = ledger_in(dir.path());
    let request = json!({"key": key(), "account": "user-leo/", "workspace": "ws-folder",
        "local": dir.path(), "credential_on_stdin": true});
    let answer =
        plan_with(&ledger, &request.to_string(), &mut "token\n".as_bytes(), &|ensure, _| {
            assert!(ensure.body().get("projectKey").is_none());
            assert!(ensure.body().get("repo").is_none());
            Ok(json!({"machine": {"id": "folder-machine"}, "created": true}))
        });
    assert_eq!(answer["machine"], json!("folder-machine"), "{answer}");
}

#[test]
fn project_key_cli_keeps_folder_ids_and_normalizes_git_keys() {
    for (input, expected) in [
        ("folder:local-ID", "folder:local-ID"),
        ("git:GitLab.com/Group/Repo.GIT", "git:gitlab.com/group/repo"),
    ] {
        let ensure =
            Ensure::of(&flags(&["--workspace", "ws", "--key", &key(), "--project-key", input]))
                .unwrap();
        assert_eq!(ensure.body()["projectKey"], json!(expected));
        assert!(ensure.body().get("repo").is_none());
    }
    for bad in ["folder:", "git:host/../repo", "folder:path/to/folder", "git:host/a/b?token=secret"]
    {
        assert!(
            Ensure::of(&flags(&["--workspace", "ws", "--key", &key(), "--project-key", bad]))
                .is_none()
        );
    }
}

#[test]
fn a_reserved_machine_binds_once_before_the_send_is_pinned() {
    use super::reservations::{Action, Call};
    let dir = scratch();
    let path = ledger_in(dir.path());
    let compose = key();
    let send = key();
    let team = "team_0123456789abcdef0123";
    let request = json!({"key": send, "account": ACCOUNT, "workspace": "new-ws", "loaded": false,
        "reservation_key": compose, "credential_on_stdin": true,
        "platform": "https://cmux-platform-development.debussy.workers.dev"})
    .to_string();
    let calls = RefCell::new(Vec::new());
    let bind = |call: &Call, token: &str| {
        calls.borrow_mut().push((
            call.action,
            call.compose_key.clone(),
            call.send_key.clone(),
            call.team.clone(),
            token.to_string(),
        ));
        Ok(json!({"leaseId": "lease-1", "machine": "vm_0123456789abcdef0123", "expiresAt": 123}))
    };
    let never_ensure = |_: &Ensure, _: &str| panic!("team sends never ensure personal projects");
    let first = super::plan_with_calls(
        &path,
        &request,
        &mut format!("stack-session\n{}\n", super::spare_warm::install_token(team)).as_bytes(),
        &never_ensure,
        &bind,
    );
    assert_eq!(first["machine"], "vm_0123456789abcdef0123", "{first}");
    assert_eq!(
        Ledger::update(&path, |pins| pins.machine(&Send::new(&send, ACCOUNT))).unwrap(),
        Some("vm_0123456789abcdef0123".into())
    );
    assert_eq!(
        calls.borrow().as_slice(),
        &[(
            Action::Bind,
            compose.to_lowercase(),
            Some(send.to_lowercase()),
            Some(team.into()),
            "stack-session".into()
        )]
    );
    let retry = super::plan_with_calls(
        &path,
        &request,
        &mut "stack-session\n".as_bytes(),
        &never_ensure,
        &bind,
    );
    assert_eq!(retry["machine"], "vm_0123456789abcdef0123");
    assert_eq!(calls.borrow().len(), 1, "a pinned retry must not bind again");
}

#[test]
fn an_uncertain_bind_never_turns_into_a_second_paid_cold_create() {
    use super::reservations::Call;
    use crate::cli::PlatformCallError as E;
    let dir = scratch();
    let path = ledger_in(dir.path());
    let send = key();
    let compose = key();
    let request = json!({"key": send, "account": ACCOUNT, "loaded": false,
        "reservation_key": compose, "credential_on_stdin": true})
    .to_string();
    let never_ensure = |_: &Ensure, _: &str| panic!("no project");
    for error in [
        E::Unreachable("answer lost".into()),
        E::Unreadable(200),
        E::Status { status: 500, code: "", facts: None },
        E::Status { status: 409, code: "reservation.bound", facts: None },
    ] {
        let bind = |call: &Call, _: &str| {
            assert_eq!(call.send_key.as_deref(), Some(send.to_lowercase().as_str()));
            Err(error.clone())
        };
        let answer = super::plan_with_calls(
            &path,
            &request,
            &mut "token\n".as_bytes(),
            &never_ensure,
            &bind,
        );
        assert_eq!(answer["ok"], false, "{answer}");
        assert!(answer.get("new_name").is_none(), "{answer}");
    }
    // A retry uses the same compose/send keys and recovers the already-bound machine.
    let recovered = |call: &Call, _: &str| {
        assert_eq!(call.compose_key, compose.to_lowercase());
        assert_eq!(call.send_key.as_deref(), Some(send.to_lowercase().as_str()));
        Ok(json!({"machine": "vm_0123456789abcdef0123"}))
    };
    assert_eq!(
        super::plan_with_calls(
            &path,
            &request,
            &mut "token\n".as_bytes(),
            &never_ensure,
            &recovered
        )["machine"],
        "vm_0123456789abcdef0123"
    );
    for error in [
        E::Status { status: 404, code: "lease.not_found", facts: None },
        E::Status { status: 409, code: "reservation.expired", facts: None },
        E::Status { status: 409, code: "reservation.terminal", facts: None },
    ] {
        let request = json!({"key": key(), "account": ACCOUNT, "reservation_key": key(), "credential_on_stdin": true}).to_string();
        let bind = |_: &Call, _: &str| Err(error.clone());
        let answer = super::plan_with_calls(
            &path,
            &request,
            &mut "token\n".as_bytes(),
            &never_ensure,
            &bind,
        );
        assert_eq!(answer["ok"], true, "{answer}");
        assert!(answer["machine"].is_null());
        assert!(answer["new_name"].is_string());
    }
}

/// A workspace that already has a machine does not lend it to a new send: the send binds its
/// own reservation, a new machine.
#[test]
fn a_workspace_with_a_machine_still_binds_a_new_sends_reservation() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    Ledger::update(&path, |pins| pins.bind("ws", ACCOUNT, "vm-existing")).unwrap();
    let request = json!({"key": key(), "account": ACCOUNT, "workspace": "ws", "loaded": false,
        "reservation_key": key(), "credential_on_stdin": true})
    .to_string();
    let bind =
        |_: &super::reservations::Call, _: &str| Ok(json!({"machine": "vm_0123456789abcdef0123"}));
    let answer = super::plan_with_calls(
        &path,
        &request,
        &mut "token\n".as_bytes(),
        &|_, _| panic!("no ensure without a folder"),
        &bind,
    );
    assert_eq!(answer["machine"], "vm_0123456789abcdef0123", "{answer}");
}

#[test]
fn a_malformed_bind_answer_is_never_pinned_or_replaced_by_a_cold_create() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    for machine in [
        Value::Null,
        json!(""),
        json!("provider-id"),
        json!("vm_short"),
        json!({"id": "vm_0123456789abcdef0123"}),
    ] {
        let send = key();
        let request = json!({"key": send, "account": ACCOUNT, "reservation_key": key(), "credential_on_stdin": true}).to_string();
        let bind = |_: &super::reservations::Call, _: &str| Ok(json!({"machine": machine}));
        let answer = super::plan_with_calls(
            &path,
            &request,
            &mut "token\n".as_bytes(),
            &|_, _| panic!("no project"),
            &bind,
        );
        assert_eq!(answer["ok"], false, "{answer}");
        assert_eq!(answer["error_code"], "bad_answer");
        assert!(answer.get("new_name").is_none());
        assert_eq!(
            Ledger::update(&path, |pins| pins.machine(&Send::new(&send, ACCOUNT))).unwrap(),
            None
        );
    }
}

#[test]
fn project_ensure_carries_the_reservation_and_its_send_key_without_enabling_new_ensure_paths() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let folder = dir.path().join("project");
    std::fs::create_dir(&folder).unwrap();
    let send = key();
    let compose = key();
    let mut request = json!({"key": send, "account": "user-leo/", "loaded": false,
        "local": folder.to_str().unwrap(), "credential_on_stdin": true,
        "reservation_key": compose, "ensure_project": true});
    let ensure = |ask: &Ensure, _: &str| {
        assert_eq!(ask.body()["reservationKey"], compose);
        assert_eq!(ask.body()["reservationSendKey"], send.to_lowercase());
        Ok(json!({"machine": {"id": "vm-project"}, "created": false}))
    };
    let answer = super::plan_with_calls(
        &path,
        &request.to_string(),
        &mut "token\n".as_bytes(),
        &ensure,
        &|_, _| panic!("the project ensure owns binding"),
    );
    assert_eq!(answer["machine"], "vm-project", "{answer}");
    request["key"] = json!(key());
    request["ensure_project"] = json!(false);
    let answer = super::plan_with_calls(
        &path,
        &request.to_string(),
        &mut "token\n".as_bytes(),
        &|_, _| panic!("reservation credentials must not enable production project ensure"),
        &|_, _| Ok(json!({"machine": "vm_0123456789abcdef0123"})),
    );
    assert_eq!(answer["machine"], "vm_0123456789abcdef0123", "{answer}");
}

#[test]
fn reservation_accepts_cloud_machine_ids_with_letters() {
    let id = "vm_m0123456789abcdef012";
    assert_eq!(super::reservations::machine(&json!({"machine": id})), Some(id));
}

#[test]
fn reservation_bind_preserves_the_environment_authorization_input() {
    let call = super::reservations::Call {
        action: super::reservations::Action::Bind,
        compose_key: key(),
        send_key: Some(key()),
        environment: Some("env_project".into()),
        platform: None,
        team: None,
    };
    assert_eq!(call.bind_payload()["environment"], "env_project");
    assert_eq!(call.bind_payload()["sendKey"], json!(call.send_key));
}

#[test]
fn a_refused_seed_answers_its_fallback_code_and_what_a_copy_would_send() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "");
    let refused = json!({
        "ok": false,
        "error": "The machine can't clone this folder: it is not a git working copy",
        "error_code": "seed_refused",
        "fallback_code": "not_git",
        "copy_files": 2,
        "copy_bytes": 5,
    });
    let answer = copy.run(&path, &|_: &Path, _: &Path, _: &str| Err(refused.clone()));
    assert_eq!(answer["ok"], json!(false), "{answer}");
    assert_eq!(answer["error_code"], json!("seed_refused"), "{answer}");
    assert_eq!(answer["fallback_code"], json!("not_git"), "the log names why: {answer}");
    assert_eq!(answer["copy_files"], json!(2), "{answer}");
    assert_eq!(answer["copy_bytes"], json!(5), "{answer}");
    assert_eq!(answer["seed_state"], json!("failed"), "{answer}");
}

/// A folder the chat size cannot hold asks the platform for its size (`preflight`'s `needed_size`), and never with a
/// warm spare's reservation: every spare is `sm`. The chat size itself, or none, sends no size (an older platform's body).
#[test]
fn a_larger_size_goes_with_the_ensure_and_takes_no_spare() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let folder = dir.path().join("project");
    std::fs::create_dir(&folder).unwrap();
    let bodies = RefCell::new(Vec::new());
    let ensure = |ask: &Ensure, _: &str| {
        bodies.borrow_mut().push(ask.body());
        Ok(json!({"machine": {"id": format!("vm-{}", bodies.borrow().len())}, "created": true}))
    };
    for size in [Some("lg"), Some("sm"), None] {
        let mut request = json!({"key": key(), "account": "user-leo/", "loaded": false,
            "local": folder.to_str().unwrap(), "credential_on_stdin": true, "reservation_key": key()});
        if let Some(size) = size {
            request["size"] = json!(size);
        }
        let answer = super::plan_with_calls(
            &path,
            &request.to_string(),
            &mut "token\n".as_bytes(),
            &ensure,
            &|_, _| panic!("the ensure made the machine"),
        );
        assert!(answer["machine"].is_string(), "{answer}");
    }
    let bodies = bodies.borrow();
    assert_eq!(bodies[0][super::ENSURE_SIZE_FIELD], "lg");
    assert!(bodies[0].get("reservationKey").is_none(), "{}", bodies[0]);
    for body in &bodies[1..] {
        assert!(body.get(super::ENSURE_SIZE_FIELD).is_none(), "{body}");
        assert!(body.get("reservationKey").is_some(), "{body}");
    }
}

/// Under a plan known (`plan_max`), a size whose own disk is below the folder's needed disk asks it grown, in GiB rounded
/// up to 4 and at most the plan's largest disk (`disk_gib`); with no plan known, a folder the size holds, unknown bytes
/// or the chat size, none.
#[test]
fn a_folder_past_its_sizes_disk_asks_a_grown_disk() {
    const GIB: u64 = 1024 * 1024 * 1024;
    let dir = scratch();
    let path = ledger_in(dir.path());
    let folder = dir.path().join("project");
    std::fs::create_dir(&folder).unwrap();
    let bodies = RefCell::new(Vec::new());
    let ensure = |ask: &Ensure, _: &str| {
        bodies.borrow_mut().push(ask.body());
        Ok(json!({"machine": {"id": format!("vm-{}", bodies.borrow().len())}, "created": true}))
    };
    let asks = [
        // cmux NEXT Pro, 48 GiB: `lg` grown to 72.
        (Some("lg"), Some(48 * GIB), Some("lg"), Some(72)),
        // cmux NEXT Pro, 60 GiB: `lg` grown to 92.
        (Some("lg"), Some(60 * GIB), Some("lg"), Some(92)),
        // cmux NEXT Pro, 100 GiB: `lg` grown to Pro's 128 at most.
        (Some("lg"), Some(100 * GIB), Some("lg"), Some(128)),
        // cmux NEXT Max, 90 GiB: `xl` grown to 136; 200 GiB: `2xl` grown to Max's 256 at most.
        (Some("xl"), Some(90 * GIB), Some("2xl"), Some(136)),
        (Some("2xl"), Some(200 * GIB), Some("2xl"), Some(256)),
        // No plan known: the size's own disk, as before.
        (Some("lg"), Some(48 * GIB), None, None),
        (Some("xl"), Some(100 * GIB), None, None),
        (Some("lg"), None, Some("lg"), None),
        (Some("sm"), Some(50 * GIB), Some("lg"), None),
    ];
    for (size, bytes, plan_max, _) in asks {
        let mut request = json!({"key": key(), "account": "user-leo/", "loaded": false,
            "local": folder.to_str().unwrap(), "credential_on_stdin": true});
        if let Some(size) = size {
            request["size"] = json!(size);
        }
        if let Some(bytes) = bytes {
            request["bytes"] = json!(bytes);
        }
        if let Some(plan_max) = plan_max {
            request["plan_max"] = json!(plan_max);
        }
        let answer = super::plan_with_calls(
            &path,
            &request.to_string(),
            &mut "token\n".as_bytes(),
            &ensure,
            &|_, _| panic!("the ensure made the machine"),
        );
        assert!(answer["machine"].is_string(), "{answer}");
    }
    let bodies = bodies.borrow();
    assert_eq!(bodies.len(), asks.len());
    for ((size, _, _, disk), body) in asks.iter().zip(bodies.iter()) {
        if *size != Some("sm") {
            assert_eq!(body[super::ENSURE_SIZE_FIELD], json!(size), "{body}");
        }
        match disk {
            Some(disk) => assert_eq!(body[super::ENSURE_DISK_FIELD], json!(disk), "{body}"),
            None => assert!(body.get(super::ENSURE_DISK_FIELD).is_none(), "{body}"),
        }
    }
}

/// A larger size whose ensure made no machine never binds a spare: the App makes it cold.
#[test]
fn a_larger_size_never_binds_a_spare_and_an_unknown_size_is_refused() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let request = json!({"key": key(), "account": "user-leo/team-a", "loaded": false,
        "credential_on_stdin": true, "reservation_key": key(), "size": "md"});
    let answer = super::plan_with_calls(
        &path,
        &request.to_string(),
        &mut "token\n".as_bytes(),
        &|_, _| panic!("a team send ensures nothing"),
        &|_, _| panic!("a larger size binds no spare"),
    );
    assert_eq!(answer["machine"], Value::Null, "{answer}");
    let bad = json!({"key": key(), "account": "user-leo/", "size": "huge"});
    assert_eq!(plan(&path, &bad.to_string())["error_code"], "bad_request");
}

/// The platform refusing the workspace machine's size: the line names the size asked, the largest the plan gives and
/// the plan that lifts it, for the App's start card (`cloud_size_locked`).
#[test]
fn a_size_refusal_names_its_sizes_for_the_start_card() {
    use crate::cli::PlatformCallError as E;
    let facts = cmux_cloud_machine::refusals::Facts::read(
        Some(&json!({"code": "cloud.size.locked", "retryable": false,
            "details": {"needed": "xl", "allowed": "lg", "upgrade_plan": "max"}})),
        None,
    );
    let line = ensure_answer(Err(E::Status {
        status: 403,
        code: "cloud.size.locked",
        facts: Some(facts),
    }));
    assert_eq!(line["error_code"], "cloud.size.locked", "{line}");
    assert_eq!(
        line["size_locked"],
        json!({"needed": "xl", "allowed": "lg", "upgrade_plan": "max"}),
        "{line}"
    );
    // No plan lifts it (null) is `nothing`; a field the platform left out stays out.
    let top = cmux_cloud_machine::refusals::Facts::read(
        Some(
            &json!({"code": "cloud.size.locked", "details": {"needed": "2xl", "upgrade_plan": null}}),
        ),
        None,
    );
    let line =
        ensure_answer(Err(E::Status { status: 403, code: "cloud.size.locked", facts: Some(top) }));
    assert_eq!(line["size_locked"], json!({"needed": "2xl", "upgrade_plan": "nothing"}), "{line}");
}

#[test]
fn a_projection_goes_first_and_only_a_folder_not_projected_is_seeded_or_copied() {
    // Projected: the seed or copy never runs.
    let projected = json!({"mode": "projected", "projected": {"name": "chat-k"}});
    let answer = super::projected_or(
        || Ok(projected.clone()),
        || panic!("a projected folder is never seeded or copied too"),
    );
    assert_eq!(answer, Ok(projected));

    // Not projected (off, a machine without projection-v1, or projecting failed): the
    // head-first seed or held copy runs, and its answer or failure is the push's.
    // A projection that failed is never silent: its first error line rides on the answer.
    let ran = std::cell::Cell::new(false);
    let fell = crate::link::sync_cli::project::Fallback {
        code: "projection.failed",
        why: "the machine did not mount the manifest".into(),
    };
    let answer = super::projected_or(
        || Err(Some(fell.clone())),
        || {
            ran.set(true);
            Err(anyhow::anyhow!("the machine went away"))
        },
    );
    assert!(ran.get(), "a folder not projected is seeded or copied");
    let failure = answer.unwrap_err();
    assert_eq!(failure["ok"], json!(false), "{failure}");
    assert_eq!(failure["projection_fallback"]["code"], json!("projection.failed"), "{failure}");

    // Projection off is a choice, not a fallback: the copy's answer carries none.
    let answer =
        super::projected_or(|| Err(None), || Err(anyhow::anyhow!("the machine went away")));
    assert!(answer.unwrap_err().get("projection_fallback").is_none());
}

#[test]
fn claude_plans_keep_the_explicit_machine_and_environment() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let mut request = json!({
        "key": key(), "account": ACCOUNT, "loaded": true, "environment": ENV, "claude_machine_login": true,
        "machines": [
            {"id": "vm_a", "claude_ready": true, "environment": "env_fedcba9876543210fedcba98"},
            {"id": "vm_b", "claude_ready": true, "environment": ENV},
            {"id": "vm_c", "claude_ready": true},
            {"id": "vm_d", "environment": ENV}
        ],
    });
    assert_eq!(plan(&path, &request.to_string())["machine"], "vm_b");
    request["machine"] = json!("vm_d");
    assert_eq!(plan(&path, &request.to_string())["machine"], "vm_d");
    request["machine"] = json!("vm_a");
    assert_eq!(plan(&path, &request.to_string())["error_code"], "environment_mismatch");
    request["machine"] = Value::Null;
    assert_eq!(plan(&path, &request.to_string())["machine"], "vm_d");
    request["environment"] = json!("env_fedcba9876543210fedcba98");
    assert_eq!(plan(&path, &request.to_string())["error_code"], "environment_mismatch");
    request["key"] = json!(key());
    request["machines"] = json!([{"id": "vm_c", "claude_ready": true}]);
    assert_eq!(plan(&path, &request.to_string())["machine"], Value::Null);
}

#[test]
fn an_explicit_machine_requires_environment_proof_before_it_can_be_pinned() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let mut request = json!({
        "key": key(), "account": ACCOUNT, "loaded": true, "environment": ENV,
        "machine": "vm_a", "machines": [{"id": "vm_a"}]
    });
    assert_eq!(plan(&path, &request.to_string())["error_code"], "environment_mismatch");
    request["machines"] = json!([{"id": "vm_a", "environment": ENV}]);
    assert_eq!(plan(&path, &request.to_string())["machine"], "vm_a");
    request["machine"] = Value::Null;
    assert_eq!(plan(&path, &request.to_string())["machine"], "vm_a");
    request["machines"] = json!([]);
    request["stored"] = json!(["vm_a"]);
    assert_eq!(plan(&path, &request.to_string())["machine"], "vm_a");
    request["machines"] = json!([{"id": "vm_a", "environment": "env_fedcba9876543210fedcba98"}]);
    assert_eq!(plan(&path, &request.to_string())["error_code"], "environment_mismatch");
}

#[test]
fn a_ready_machine_releases_the_unused_compose_reservation() {
    use super::reservations::{Action, Call};
    let dir = scratch();
    let path = ledger_in(dir.path());
    let compose = key();
    let team = "team_0123456789abcdef0123";
    let request = json!({
        "key": key(), "account": ACCOUNT, "loaded": true, "claude_machine_login": true,
        "size": "md", "machines": [{"id": "vm_ready", "claude_ready": true, "disk_mb": 131072}],
        "reservation_key": compose, "credential_on_stdin": true
    })
    .to_string();
    let calls = std::cell::Cell::new(0);
    let credential = format!("test-session\n{}\n", super::spare_warm::install_token(team));
    let release = |call: &Call, token: &str| {
        calls.set(calls.get() + 1);
        assert_eq!(call.action, Action::Release);
        assert_eq!(call.compose_key, compose.to_lowercase());
        assert!(call.send_key.is_none());
        assert_eq!(call.team.as_deref(), Some(team));
        assert_eq!(token, "test-session");
        Ok(Value::Null)
    };
    for _ in 0..2 {
        let result = super::plan_with_calls(
            &path,
            &request,
            &mut credential.as_bytes(),
            &|_, _| panic!("ready machine needs no ensure"),
            &release,
        );
        assert_eq!(result["machine"], "vm_ready");
        assert_eq!(calls.get(), 1);
    }
}

#[test]
fn a_cloud_route_keeps_the_default_plan_even_if_a_machine_has_a_claude_login() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let mut request = json!({
        "key": key(), "account": ACCOUNT, "loaded": true, "claude_machine_login": false,
        "machines": [{"id": "vm_signed_in", "title": "cloud-chats", "claude_ready": true}],
    });
    let gateway = plan(&path, &request.to_string());
    assert_eq!(gateway["ok"], true, "{gateway}");
    assert_eq!(gateway["machine"], Value::Null, "{gateway}");
    assert_eq!(gateway["new_name"], "cloud-chats-2", "{gateway}");

    request["key"] = json!(key());
    request["claude_machine_login"] = json!(true);
    let own = plan(&path, &request.to_string());
    assert_eq!(own["machine"], "vm_signed_in", "{own}");
}

#[test]
fn an_existing_binding_needs_environment_proof_before_it_can_receive_a_send() {
    let derived = "denv_0123456789abcdef01234567";
    let mut line = json!({"environment_id": derived, "created": false});
    assert!(!ensured_in_environment(&line, ENV));
    assert!(ensured_in_environment(&line, derived));
    line["created"] = json!(true);
    assert!(ensured_in_environment(&line, ENV));
    line["environment_id"] = Value::Null;
    assert!(!ensured_in_environment(&line, ENV));
}

#[test]
fn an_automatic_claude_send_tries_ready_machines_that_can_hold_the_folder() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let mut request = json!({
        "key": key(), "account": ACCOUNT, "loaded": true, "size": "md", "environment": ENV, "claude_machine_login": true,
        "machines": [
            {"id": "vm_a", "claude_ready": true, "environment": ENV, "disk_mb": 4096},
            {"id": "vm_b", "claude_ready": true, "environment": ENV, "disk_mb": 131072}
        ]
    });
    assert_eq!(plan(&path, &request.to_string())["machine"], "vm_b");
    request["machine"] = json!("vm_a");
    assert_eq!(plan(&path, &request.to_string())["fallback_code"], "machine.too_small");
}
