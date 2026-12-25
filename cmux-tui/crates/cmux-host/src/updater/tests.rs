use std::fs;
use std::path::Path;

use base64::Engine as _;
use serde_json::json;

use super::channel::{self, CHANNEL, PURPOSE, Payload};
use super::store;
use super::*;
use crate::config::Paths;

mod rollout;

const COMMIT: &str = "0123456789abcdef0123456789abcdef01234567";
const OLD_TUI: &str = "1111111111111111111111111111111111111111111111111111111111111111";
const OLD_HOOK: &str = "2222222222222222222222222222222222222222222222222222222222222222";
const CLAUDE: &str = "3333333333333333333333333333333333333333333333333333333333333333";
const TARGET: &str = "x86_64-unknown-linux-musl";

fn key() -> ring::signature::Ed25519KeyPair {
    ring::signature::Ed25519KeyPair::from_seed_unchecked(&[7u8; 32]).unwrap()
}

fn keys() -> Vec<(String, [u8; 32])> {
    use ring::signature::KeyPair as _;
    let raw: [u8; 32] = key().public_key().as_ref().try_into().unwrap();
    vec![("test".to_owned(), raw)]
}

fn binary(name: &str, sha: &str) -> serde_json::Value {
    json!({"url": format!("https://files.cmux.com/cmux-tui/{COMMIT}/{name}-{TARGET}"), "sha256": sha, "size": 3})
}

fn payload_json(tui: &str, hook: &str) -> serde_json::Value {
    json!({
        "schema": 1, "purpose": PURPOSE, "channel": CHANNEL, "commit": COMMIT,
        "committed_at": 1_000, "published_at": 1_100, "expires_at": 10_000,
        "key": "k",
        "targets": {TARGET: {"cmux-tui": binary("cmux-tui", tui), "cmux-tui-hook": binary("cmux-tui-hook", hook)}},
    })
}

fn envelope(payload: &serde_json::Value, key_id: &str) -> Vec<u8> {
    let b64 = base64::engine::general_purpose::STANDARD;
    let bytes = serde_json::to_vec(payload).unwrap();
    let sig = key().sign(&bytes);
    serde_json::to_vec(&json!({
        "schema": 1,
        "payload": b64.encode(&bytes),
        "signatures": [{"key_id": key_id, "sig": b64.encode(sig.as_ref())}],
    }))
    .unwrap()
}

#[test]
fn a_signed_payload_verifies() {
    let payload =
        channel::verify(&envelope(&payload_json(OLD_TUI, OLD_HOOK), "test"), &keys(), 5_000)
            .unwrap();
    assert_eq!(payload.commit, COMMIT);
    let (tui, hook) = payload.binaries_for(TARGET).unwrap();
    assert_eq!((tui.sha256.as_str(), hook.sha256.as_str()), (OLD_TUI, OLD_HOOK));
    assert!(payload.binaries_for("aarch64-unknown-linux-musl").is_err());
}

#[test]
fn refuses_tampering_other_keys_purposes_and_expiry() {
    let good = payload_json(OLD_TUI, OLD_HOOK);
    // Another key id: nothing covers it.
    assert!(channel::verify(&envelope(&good, "other"), &keys(), 5_000).is_err());
    // A changed payload under the old signature.
    let mut env: serde_json::Value = serde_json::from_slice(&envelope(&good, "test")).unwrap();
    let mut changed = good.clone();
    changed["commit"] = json!("f".repeat(40));
    env["payload"] = json!(
        base64::engine::general_purpose::STANDARD.encode(serde_json::to_vec(&changed).unwrap())
    );
    assert!(channel::verify(&serde_json::to_vec(&env).unwrap(), &keys(), 5_000).is_err());
    // A web update pointer's payload (signed by the same key) is not a machine update.
    let mut web = good.clone();
    web["channel"] = json!("every-merge");
    assert!(channel::verify(&envelope(&web, "test"), &keys(), 5_000).is_err());
    let mut purpose = good.clone();
    purpose["purpose"] = json!("web");
    assert!(channel::verify(&envelope(&purpose, "test"), &keys(), 5_000).is_err());
    // A Linux release file (cmux-tui/<commit>/release.json, the same key) is not a machine update,
    // even one that names this channel.
    let mut release = good.clone();
    release["purpose"] = json!("cmux-linux-release");
    assert!(channel::verify(&envelope(&release, "test"), &keys(), 5_000).is_err());
    // Expired.
    assert!(channel::verify(&envelope(&good, "test"), &keys(), 10_000).is_err());
}

#[test]
fn a_binary_must_come_from_its_commit_publication() {
    let mut p = payload_json(OLD_TUI, OLD_HOOK);
    p["targets"][TARGET]["cmux-tui"]["url"] = json!("https://example.com/cmux-tui");
    let payload: Payload = serde_json::from_value(p).unwrap();
    assert!(payload.binaries_for(TARGET).is_err());
}

fn with_url(name: &str, url: String) -> Payload {
    let mut p = payload_json(OLD_TUI, OLD_HOOK);
    p["targets"][TARGET][name]["url"] = json!(url);
    serde_json::from_value(p).unwrap()
}

#[test]
fn a_binary_may_come_from_its_commit_machine_copy() {
    // The Cloud machine channel's own (thin LTO) build of the commit: cmux-tui/<commit>/machine/.
    let machine =
        |name: &str| format!("https://files.cmux.com/cmux-tui/{COMMIT}/machine/{name}-{TARGET}");
    let mut p = payload_json(OLD_TUI, OLD_HOOK);
    p["targets"][TARGET]["cmux-tui"]["url"] = json!(machine("cmux-tui"));
    p["targets"][TARGET]["cmux-tui-hook"]["url"] = json!(machine("cmux-tui-hook"));
    let payload = channel::verify(&envelope(&p, "test"), &keys(), 5_000).unwrap();
    let (tui, hook) = payload.binaries_for(TARGET).unwrap();
    assert_eq!(tui.url, machine("cmux-tui"));
    assert_eq!(hook.url, machine("cmux-tui-hook"));
    // One of each kind is fine too: each binary is checked on its own.
    assert!(with_url("cmux-tui", machine("cmux-tui")).binaries_for(TARGET).is_ok());
    assert!(with_url("cmux-tui-hook", machine("cmux-tui-hook")).binaries_for(TARGET).is_ok());
}

#[test]
fn a_binary_url_must_equal_one_of_the_two_exactly() {
    let other = "f".repeat(40);
    let base = "https://files.cmux.com/cmux-tui";
    let near_misses = [
        // Another commit, in either place.
        format!("{base}/{other}/cmux-tui-{TARGET}"),
        format!("{base}/{other}/machine/cmux-tui-{TARGET}"),
        // Another commit's machine copy reached through this commit's directory.
        format!("{base}/{COMMIT}/../{other}/machine/cmux-tui-{TARGET}"),
        format!("{base}/{COMMIT}/machine/../cmux-tui-{TARGET}"),
        format!("{base}/{COMMIT}/machine/../../{other}/cmux-tui-{TARGET}"),
        format!("{base}/{COMMIT}/machine/%2e%2e/cmux-tui-{TARGET}"),
        // Another name: the hook, another target, a suffix or a prefix.
        format!("{base}/{COMMIT}/machine/cmux-tui-hook-{TARGET}"),
        format!("{base}/{COMMIT}/machine/cmux-tui-aarch64-unknown-linux-musl"),
        format!("{base}/{COMMIT}/machine/cmux-tui-{TARGET}.old"),
        format!("{base}/{COMMIT}/machine/x-cmux-tui-{TARGET}"),
        // Another directory, a nested one, a doubled slash or a missing one.
        format!("{base}/{COMMIT}/machines/cmux-tui-{TARGET}"),
        format!("{base}/{COMMIT}/machine/machine/cmux-tui-{TARGET}"),
        format!("{base}/{COMMIT}/tree/cmux-tui-{TARGET}"),
        format!("{base}/{COMMIT}//cmux-tui-{TARGET}"),
        format!("{base}/{COMMIT}/machine//cmux-tui-{TARGET}"),
        format!("{base}/{COMMIT}machine/cmux-tui-{TARGET}"),
        // A query, a fragment, another scheme or host, a case change.
        format!("{base}/{COMMIT}/machine/cmux-tui-{TARGET}?v=1"),
        format!("{base}/{COMMIT}/machine/cmux-tui-{TARGET}#x"),
        format!("http://files.cmux.com/cmux-tui/{COMMIT}/machine/cmux-tui-{TARGET}"),
        format!("https://files.cmux.com.evil/cmux-tui/{COMMIT}/machine/cmux-tui-{TARGET}"),
        format!("{base}/{COMMIT}/MACHINE/cmux-tui-{TARGET}"),
        format!(" {base}/{COMMIT}/machine/cmux-tui-{TARGET}"),
    ];
    for url in near_misses {
        let payload = with_url("cmux-tui", url.clone());
        assert!(payload.binaries_for(TARGET).is_err(), "{url} passed");
    }
    // And the two allowed ones pass, built from the payload's own commit.
    for url in channel::allowed_urls(COMMIT, &format!("cmux-tui-{TARGET}")) {
        assert!(with_url("cmux-tui", url.clone()).binaries_for(TARGET).is_ok(), "{url} refused");
    }
    // A signed payload of another commit cannot name this commit's machine copy.
    let mut p = payload_json(OLD_TUI, OLD_HOOK);
    p["commit"] = json!(other);
    p["targets"][TARGET]["cmux-tui-hook"]["url"] =
        json!(format!("{base}/{other}/cmux-tui-hook-{TARGET}"));
    p["targets"][TARGET]["cmux-tui"]["url"] =
        json!(format!("{base}/{COMMIT}/machine/cmux-tui-{TARGET}"));
    let payload = channel::verify(&envelope(&p, "test"), &keys(), 5_000).unwrap();
    assert!(payload.binaries_for(TARGET).is_err());
}

#[test]
fn keys_match_the_web_update_keys() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(
        "../../../Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Resources/web-update-keys.json",
    );
    let Ok(text) = fs::read_to_string(&path) else { return };
    let file: serde_json::Value = serde_json::from_str(&text).unwrap();
    let web: Vec<(String, String)> = file["keys"]
        .as_array()
        .unwrap()
        .iter()
        .map(|k| (k["id"].as_str().unwrap().to_owned(), k["ed25519"].as_str().unwrap().to_owned()))
        .collect();
    for (id, b64) in channel::KEYS {
        assert!(
            web.contains(&((*id).to_owned(), (*b64).to_owned())),
            "{id} is not a web update key"
        );
    }
    assert_eq!(channel::trusted_keys().len(), channel::KEYS.len());
}

/// A baked image: profile 1 linking cmux-tui, its acpmux and cmux names,
/// the hook and one other program; the work user's link into `current`.
fn image(dir: &Path) -> Paths {
    let paths = Paths::new(dir);
    let bin = store::profile_dir(&paths, 1).join("bin");
    fs::create_dir_all(&bin).unwrap();
    for (name, sha, file) in [
        ("cmux-tui", OLD_TUI, "cmux-tui"),
        ("cmux", OLD_TUI, "cmux-tui"),
        ("acpmux", OLD_TUI, "cmux-tui"),
        ("cmux-tui-hook", OLD_HOOK, "cmux-tui-hook"),
        ("claude", CLAUDE, "claude"),
    ] {
        std::os::unix::fs::symlink(format!("/opt/cmux/store/{sha}/{file}"), bin.join(name))
            .unwrap();
    }
    std::os::unix::fs::symlink("profiles/1", paths.at(store::CURRENT_LINK)).unwrap();
    let link = paths.at(WORK_CMUX_TUI_LINK);
    fs::create_dir_all(link.parent().unwrap()).unwrap();
    std::os::unix::fs::symlink(CURRENT_CMUX_TUI, &link).unwrap();
    paths
}

fn sha(bytes: &[u8]) -> String {
    use sha2::Digest as _;
    sha2::Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
}

#[test]
fn decides_by_the_current_profile_and_the_record() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let state = State::default();
    let same: Payload = serde_json::from_value(payload_json(OLD_TUI, OLD_HOOK)).unwrap();
    assert_eq!(decide(&paths, &state, &same, TARGET).unwrap(), Decision::Current);
    let new_tui = "a".repeat(64);
    let newer: Payload = serde_json::from_value(payload_json(&new_tui, OLD_HOOK)).unwrap();
    let Decision::Update(plan) = decide(&paths, &state, &newer, TARGET).unwrap() else {
        panic!("expected an update")
    };
    assert_eq!((plan.from, plan.to), (1, 2));
    assert_eq!(plan.replacements(), vec![(OLD_TUI.to_owned(), new_tui.clone())]);
    let applied = State { applied_committed_at: 2_000, ..State::default() };
    assert_eq!(decide(&paths, &applied, &newer, TARGET).unwrap(), Decision::Older);
    let rolled = State { rolled_back: vec![new_tui], ..State::default() };
    assert_eq!(decide(&paths, &rolled, &newer, TARGET).unwrap(), Decision::RolledBack);
}

/// [`payload_json`] of a new cmux-tui with `rollout` and `revoked` set.
fn staged(rollout: serde_json::Value, revoked: &[&str]) -> Payload {
    let mut p = payload_json(&"a".repeat(64), OLD_HOOK);
    p["rollout"] = rollout;
    p["revoked"] = json!(revoked);
    serde_json::from_value(p).unwrap()
}

fn with_host_id(paths: &Paths, file: &str, id: &str) {
    let path = paths.at(file);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, format!("{id}\n")).unwrap();
}

#[test]
fn a_machine_with_no_id_waits_for_every_machine() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    assert_eq!(host_id(&paths), None);
    let state = State::default();
    let held = decide(&paths, &state, &staged(json!({"pct": 99}), &[]), TARGET).unwrap();
    assert!(matches!(held, Decision::Staged(_)), "{held:?}");
    let all = decide(&paths, &state, &staged(json!({"pct": 100}), &[]), TARGET).unwrap();
    assert!(matches!(all, Decision::Update(_)), "{all:?}");
}

#[test]
fn a_revoked_build_leaves_even_for_an_older_one_at_zero_pct() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    with_host_id(&paths, crate::config::MACHINE_ID_FILE, "machine-a");
    // Applied later than the channel's build: without the revoke it is Older.
    let state = State { applied_committed_at: 2_000, ..State::default() };
    let older = decide(&paths, &state, &staged(json!({"pct": 0}), &[]), TARGET).unwrap();
    assert_eq!(older, Decision::Older);
    let out = decide(&paths, &state, &staged(json!({"pct": 0}), &[OLD_TUI]), TARGET).unwrap();
    assert!(matches!(out, Decision::Update(_)), "{out:?}");
    let applied = "f".repeat(40);
    let by_commit = State { applied_commit: Some(applied.clone()), ..state };
    let out = decide(&paths, &by_commit, &staged(json!({"pct": 0}), &[&applied]), TARGET).unwrap();
    assert!(matches!(out, Decision::Update(_)), "{out:?}");
}

/// The file scripts/cmux-next/cloud-machine-revoke.py publishes: the build before the bad one, both shares at 0, the bad
/// build on the list, a commit time one second past the bad build's.
#[test]
fn a_build_taken_back_is_left_once_and_never_taken_again() {
    let (bad_tui, bad_commit) = ("b".repeat(64), "f".repeat(40));
    let mut file = payload_json(OLD_TUI, OLD_HOOK);
    file["committed_at"] = json!(2_001);
    file["rollout"] = json!({"pct": 0, "rings": {"internal": {"pct": 0}}});
    file["revoked"] = json!([bad_commit, bad_tui]);
    file["held"] = json!(true);
    let back = channel::verify(&envelope(&file, "test"), &keys(), 5_000).unwrap();
    let mut bad_file = payload_json(&bad_tui, OLD_HOOK);
    bad_file["committed_at"] = json!(2_000);
    // Its commit is in its URLs too.
    let bad: Payload =
        serde_json::from_str(&bad_file.to_string().replace(COMMIT, &bad_commit)).unwrap();

    // A machine that took the bad build goes back to the build before it, which it still holds, at once.
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    with_host_id(&paths, crate::config::MACHINE_ID_FILE, "machine-a");
    store::build_profile(&paths, 1, 2, &[(OLD_TUI.to_owned(), bad_tui.clone())]).unwrap();
    store::flip(&paths, 2).unwrap();
    let on_bad = State {
        applied_commit: Some(bad_commit.clone()),
        applied_committed_at: 2_000,
        ..State::default()
    };
    let Decision::Update(plan) = decide(&paths, &on_bad, &back, TARGET).unwrap() else {
        panic!("a machine on the bad build stays there")
    };
    assert_eq!((plan.from, plan.to), (2, 3));
    assert_eq!(plan.replacements(), vec![(bad_tui.clone(), OLD_TUI.to_owned())]);
    store::build_profile(&paths, 2, 3, &plan.replacements()).unwrap();
    store::flip(&paths, 3).unwrap();
    let returned = State {
        applied_commit: Some(plan.commit.clone()),
        applied_committed_at: plan.committed_at,
        ..State::default()
    };
    // It settles there, and the bad build, offered to every machine again, is not taken.
    assert_eq!(decide(&paths, &returned, &back, TARGET).unwrap(), Decision::Current);
    assert_eq!(decide(&paths, &returned, &bad, TARGET).unwrap(), Decision::Older);

    // A machine whose image brought the bad build has applied nothing: its bytes are on the list.
    store::flip(&paths, 2).unwrap();
    let out = decide(&paths, &State::default(), &back, TARGET).unwrap();
    assert!(matches!(out, Decision::Update(_)), "{out:?}");

    // Machines on any other build stay where they are.
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    with_host_id(&paths, crate::config::MACHINE_ID_FILE, "machine-b");
    assert_eq!(decide(&paths, &State::default(), &back, TARGET).unwrap(), Decision::Current);
    store::build_profile(&paths, 1, 2, &[(OLD_TUI.to_owned(), "c".repeat(64))]).unwrap();
    store::flip(&paths, 2).unwrap();
    let out = decide(&paths, &State::default(), &back, TARGET).unwrap();
    assert!(matches!(out, Decision::Staged(_)), "{out:?}");
}

#[test]
fn a_channel_refuses_a_bad_rollout_or_revoking_its_own_build() {
    let verify = |edit: &dyn Fn(&mut serde_json::Value)| {
        let mut p = payload_json(&"a".repeat(64), OLD_HOOK);
        edit(&mut p);
        channel::verify(&envelope(&p, "test"), &keys(), 5_000)
    };
    let ok = verify(&|p| {
        p["rollout"] = json!({"pct": 10});
        p["revoked"] = json!([OLD_TUI, "f".repeat(40)]);
    })
    .unwrap();
    assert_eq!(ok.rollout.pct, 10);
    assert_eq!(ok.revoked.len(), 2);
    assert!(verify(&|p| p["rollout"] = json!({"pct": 101})).is_err());
    assert!(verify(&|p| p["revoked"] = json!(["not-hex"])).is_err());
    assert!(verify(&|p| p["revoked"] = json!([COMMIT])).is_err());
    assert!(verify(&|p| p["revoked"] = json!(["a".repeat(64)])).is_err());
    assert!(verify(&|p| p["revoked"] = json!([OLD_HOOK])).is_err());
}

#[test]
fn an_update_adds_a_profile_flips_and_rolls_back() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    assert_eq!(off_reason(&paths), None);
    let bytes = b"new";
    let new_tui = sha(bytes);
    let download = dir.path().join("dl");
    fs::write(&download, bytes).unwrap();
    // A file whose bytes are not the sha256 is refused.
    assert!(store::add_entry(&paths, &"b".repeat(64), "cmux-tui", &download).is_err());
    store::add_entry(&paths, &new_tui, "cmux-tui", &download).unwrap();
    assert!(store::has_entry(&paths, &new_tui, "cmux-tui"));
    store::build_profile(&paths, 1, 2, &[(OLD_TUI.to_owned(), new_tui.clone())]).unwrap();
    store::flip(&paths, 2).unwrap();
    assert_eq!(store::current_generation(&paths).unwrap(), 2);
    for name in ["cmux-tui", "cmux", "acpmux"] {
        assert_eq!(store::linked_package(&paths, 2, name).unwrap(), new_tui);
    }
    assert_eq!(store::linked_package(&paths, 2, "cmux-tui-hook").unwrap(), OLD_HOOK);
    assert_eq!(store::linked_package(&paths, 2, "claude").unwrap(), CLAUDE);
    // The baked profile is untouched, so a rollback is one flip.
    assert_eq!(store::linked_package(&paths, 1, "cmux").unwrap(), OLD_TUI);
    store::flip(&paths, 1).unwrap();
    assert_eq!(store::current_generation(&paths).unwrap(), 1);
}

#[test]
fn gc_keeps_the_baked_current_and_newest_profiles() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let mut ours = Vec::new();
    for generation in 2..=6u64 {
        let bytes = format!("build {generation}");
        let entry = sha(bytes.as_bytes());
        let download = dir.path().join("dl");
        fs::write(&download, &bytes).unwrap();
        store::add_entry(&paths, &entry, "cmux-tui", &download).unwrap();
        let from = store::current_generation(&paths).unwrap();
        let old = store::linked_package(&paths, from, "cmux-tui").unwrap();
        store::build_profile(&paths, from, generation, &[(old, entry.clone())]).unwrap();
        store::flip(&paths, generation).unwrap();
        ours.push(entry);
    }
    let (profiles, packages) = store::gc(&paths, &[5], &ours);
    assert_eq!(profiles, vec![3, 2]);
    assert_eq!(store::generations(&paths), vec![1, 4, 5, 6]);
    assert_eq!(packages, vec![ours[0].clone(), ours[1].clone()]);
    assert!(!paths.at(store::STORE_DIR).join(&ours[0]).exists());
    assert!(paths.at(store::STORE_DIR).join(&ours[2]).exists());
}

/// The lead (2026-11-13): "machine id and updater outcome (seen, held with reason, busy with
/// reason, swapped) in sawBuild, so the slow mode gets read instead of inferred." Each check
/// saves its outcome as codes beside its log line, for the Cloud status report (`look.rs`).
#[cfg(target_os = "linux")]
#[test]
fn a_check_saves_its_outcome_as_codes_for_the_cloud_report() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    fs::create_dir_all(paths.at("/etc/cmux")).unwrap();
    fs::write(paths.at(OFF_FILE), "").unwrap();
    let (outcome, _) = role::check(&paths, gate::Honor::All);
    assert!(matches!(outcome, role::Outcome::Off(_)), "{outcome:?}");
    let look = load_state(&paths).look.expect("the check saved its look");
    assert_eq!(look.outcome, "off");
    assert!(look.at > 0);
}

#[test]
fn off_when_marked_or_when_the_app_replaced_the_link() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    fs::create_dir_all(paths.at("/etc/cmux")).unwrap();
    fs::write(paths.at(OFF_FILE), "").unwrap();
    assert!(off_reason(&paths).is_some());
    fs::remove_file(paths.at(OFF_FILE)).unwrap();
    let link = paths.at(WORK_CMUX_TUI_LINK);
    fs::remove_file(&link).unwrap();
    fs::write(&link, b"binary").unwrap();
    assert!(off_reason(&paths).is_some());
}

#[test]
fn a_profile_holding_a_regular_file_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    fs::write(store::profile_dir(&paths, 1).join("bin/stray"), b"x").unwrap();
    assert!(store::build_profile(&paths, 1, 2, &[]).is_err());
}

#[test]
fn busy_sessions_follow_acpmux_rules() {
    let ls = json!({"sessions": [
        {"name": "idle", "status": "idle", "turn": null, "starting": false},
        {"name": "turn", "status": "idle", "turn": {"id": 1}, "starting": false},
        {"name": "running", "status": "running", "starting": false},
        {"name": "asks", "status": "idle", "pendingPermissions": 1, "starting": false},
        {"name": "starting", "status": "idle", "turn": null, "starting": true},
        {"name": "started", "status": "ready", "turn": null, "starting": false},
        {"name": "peer", "status": "running", "peer": "mac"},
    ]});
    assert_eq!(
        busy_sessions_in(&ls.to_string()).unwrap(),
        vec!["turn".to_owned(), "running".to_owned(), "asks".to_owned(), "starting".to_owned()]
    );
    // An acpmux too old to send `starting` (the one a stale image runs): a session it made or
    // changed in the last two minutes may be starting and holds the update; an older one does not.
    let now = 10_000_000;
    let old = json!({"sessions": [
        {"name": "just-made", "status": "idle", "turn": null, "createdAt": now - 5_000, "updatedAt": now - 5_000},
        {"name": "long-idle", "status": "ready", "turn": null, "createdAt": 1, "updatedAt": now - UNREPORTED_START_MS},
    ]});
    assert_eq!(busy_sessions_at(&old.to_string(), now).unwrap(), vec!["just-made".to_owned()]);
    assert_eq!(busy_sessions_in("{\"sessions\": []}").unwrap(), Vec::<String>::new());
    assert!(busy_sessions_in("not json").is_none());
}

#[test]
fn daemon_status_replies() {
    assert_eq!(daemon_running(r#"{"pid": 41, "build": "91d3ea019"}"#), Some(true));
    assert_eq!(daemon_running(r#"{"running": false, "error": "daemon not running"}"#), Some(false));
    assert_eq!(daemon_running(r#"{"running": false}"#), Some(false));
    assert_eq!(daemon_running(r#"{"pid": null}"#), None);
    assert_eq!(daemon_running("{}"), None);
    assert_eq!(daemon_running(""), None);
    assert_eq!(daemon_running("not json"), None);
}

#[test]
fn state_and_pending_round_trip() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let mut state = State::default();
    let pending = Pending {
        from: 1,
        to: 2,
        commit: COMMIT.to_owned(),
        committed_at: 5,
        cmux_tui: "a".repeat(64),
        cmux_tui_hook: OLD_HOOK.to_owned(),
        old_cmux_tui: OLD_TUI.to_owned(),
        started_at: 9,
        turns_at_restart: None,
    };
    record_rollback(&mut state, &pending);
    record_rollback(&mut state, &pending);
    assert_eq!(state.rolled_back, vec!["a".repeat(64)]);
    save_state(&paths, &state).unwrap();
    assert_eq!(load_state(&paths), state);
    save_pending(&paths, &pending).unwrap();
    assert_eq!(load_pending(&paths), Some(pending));
    clear_pending(&paths);
    assert_eq!(load_pending(&paths), None);
}

#[cfg(target_os = "linux")]
#[test]
fn restart_reads_the_running_cmux_units_from_systemd() {
    let listed = "cmux-host.service loaded active running cmux host\n\
                  cmux-app-server@a.service loaded active running app\n\
                  cmux-host.service loaded active running cmux host\n\
                  ssh.service loaded active running OpenSSH\n\
                  \n";
    assert_eq!(
        role::running_units(listed),
        vec!["cmux-host.service".to_owned(), "cmux-app-server@a.service".to_owned()]
    );
}

#[cfg(target_os = "linux")]
#[test]
fn restart_picks_units_whose_exec_start_runs_cmux_tui() {
    assert!(role::starts_cmux_tui(
        "{ path=/home/cmux/.cmux/bin/cmux-tui ; argv[]=/home/cmux/.cmux/bin/cmux-tui host app-server a ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }"
    ));
    assert!(!role::starts_cmux_tui(
        "{ path=/usr/bin/cmux-tui-hook ; argv[]=/usr/bin/cmux-tui-hook ; ignore_errors=no }"
    ));
    assert!(!role::starts_cmux_tui(
        "{ path=/bin/sh ; argv[]=/bin/sh -c cmux-tui ; ignore_errors=no }"
    ));
    assert!(!role::starts_cmux_tui(""));
}

// `role` is Linux only (updater/mod.rs), the tests module every unix: on macOS this did not compile.
#[cfg(target_os = "linux")]
#[test]
fn a_log_line_shortens_a_hash_without_slicing_past_its_end() {
    assert_eq!(role::short_hex(OLD_TUI), "111111111111");
    assert_eq!(role::short_hex(COMMIT), "0123456789ab");
    assert_eq!(role::short_hex("abc"), "abc");
    assert_eq!(role::short_hex(""), "");
    // 11 ASCII bytes then a 2-byte character: byte 12 is inside it, so the whole text is logged.
    assert_eq!(role::short_hex("0123456789aé"), "0123456789aé");
}

#[test]
fn a_file_hash_covers_every_byte_past_one_read_buffer() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("big");
    let bytes: Vec<u8> = (0..(1usize << 16) * 3 + 17).map(|i| (i % 251) as u8).collect();
    fs::write(&path, &bytes).unwrap();
    assert_eq!(store::sha256_file(&path).unwrap(), sha(&bytes));
}

/// A claimed spare resumed at 21:28:35 and its updater restarted the services
/// at 21:28:41, killing the Mac's first dial (nightly 8d8fc7a, 2026-11-06): no
/// flip within the connect hold of a start, a bind or a resume.
#[cfg(target_os = "linux")]
#[test]
fn a_resume_holds_the_restart_while_the_first_link_comes_up() {
    use std::time::Duration;

    let gate_dir = tempfile::tempdir().unwrap();
    let held = gate::Gate::new(&Paths::new(gate_dir.path()));
    held.hold(T0_MS, role::CONNECT_HOLD, gate::HoldKind::Connect).unwrap();
    assert_eq!(held.held_left(T0_MS).unwrap(), Some(role::CONNECT_HOLD));
    assert_eq!(
        held.held_left(T0_MS + 60_000).unwrap(),
        Some(role::CONNECT_HOLD - Duration::from_secs(60))
    );
    let end = T0_MS + role::CONNECT_HOLD.as_millis() as u64;
    assert_eq!(held.held_left(end).unwrap(), None);
    // A later resume extends the hold; an earlier one never shortens it.
    held.hold(T0_MS + 120_000, role::CONNECT_HOLD, gate::HoldKind::Connect).unwrap();
    assert_eq!(held.held_left(end).unwrap(), Some(Duration::from_secs(120)));
    held.hold(T0_MS, role::CONNECT_HOLD, gate::HoldKind::Connect).unwrap();
    assert_eq!(held.held_left(end).unwrap(), Some(Duration::from_secs(120)));

    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let mut updater = role::UpdaterRole::new(paths.clone());
    cmux_server_core::role::Role::on_event(
        &mut updater,
        &cmux_server_core::role::HostEvent::Resumed,
    )
    .unwrap();
    let left = role::held_for(&paths).expect("a resume holds the next flip");
    assert!(left > role::CONNECT_HOLD - Duration::from_secs(5), "{left:?}");
}

/// Review F1 of #37256: a resume while an update downloads or stages still
/// holds that update's flip, which looks at the hold right before it.
#[cfg(target_os = "linux")]
#[test]
fn a_hold_that_starts_during_staging_holds_the_flip() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let mut updater = role::UpdaterRole::new(paths.clone());
    cmux_server_core::role::Role::on_event(
        &mut updater,
        &cmux_server_core::role::HostEvent::Resumed,
    )
    .unwrap();
    match role::held_outcome(&paths) {
        Some(role::Outcome::Busy(why)) => assert!(why[0].contains("connect hold"), "{why:?}"),
        other => panic!("the flip is not held: {other:?}"),
    }
}

/// A new machine is a restore of the bake's snapshot: `realtime - boottime`
/// jumps by the stopped time, which starts the connect hold before the
/// supervisor's `Resumed` arrives; a clock sync's drift does not.
#[cfg(target_os = "linux")]
#[test]
fn a_snapshot_restore_counts_from_the_clock_offset_not_a_sync() {
    let second = 1_000_000_000_i128;
    assert!(!role::restored_between(None, 50 * second));
    assert!(!role::restored_between(Some(50 * second), 50 * second + second / 2));
    assert!(role::restored_between(Some(50 * second), 50 * second + 3 * 24 * 3600 * second));
}

/// A restored never-bound machine's first bind runs the step before the first bind itself
/// unless the step already decided the build since the last stop (development read-back,
/// 2026-11-26: the bind went first, its connect hold refused the step, and the guest served
/// the image's build). A restore moves the clock offset or the pause count, or leaves the
/// watch waking, and each makes the bind step again.
#[cfg(target_os = "linux")]
#[test]
fn the_first_bind_steps_again_after_any_stop_since_the_last_step() {
    let second = 1_000_000_000_i128;
    let seen = |pauses, last_look_ns| crate::agent::PauseSeen {
        pauses,
        last_look_ns,
        pause_from_ns: i128::from(crate::agent::PAUSE_FROM_NONE),
        waking_after_ns: 30_000_000_000,
    };
    let (offset, boot) = (50 * second, 100 * second);
    // Never stepped in this process (or the bake's snapshot never did): step.
    assert!(!role::stepped_since_restore(None, offset, seen(0, boot), boot));
    // Stepped, no stop since: skip.
    assert!(role::stepped_since_restore(Some((offset, 2)), offset, seen(2, boot), boot));
    // A restore that moved `realtime - boottime` by the stopped time: step.
    let restored = offset + 3 * 24 * 3600 * second;
    assert!(!role::stepped_since_restore(Some((offset, 2)), restored, seen(2, boot), boot));
    // A provider whose boot clock runs through: the pause watch counted it.
    assert!(!role::stepped_since_restore(Some((offset, 2)), offset, seen(3, boot), boot));
    // The watch has not looked since well before now: still waking, not counted yet.
    assert!(!role::stepped_since_restore(
        Some((offset, 2)),
        offset,
        seen(2, boot),
        boot + 600 * second
    ));
}

/// Attached carrier sessions hold an update, an unreadable list too, and only
/// for [`carrier::CARRIER_MAX_HOLD`]: then the update goes at the next idle
/// gap of the agent turns, and the bound is reported once. No sessions ends
/// the hold, so the next attach gets a whole one.
#[test]
fn carrier_sessions_hold_the_flip_up_to_the_bound() {
    use std::time::{Duration, Instant};

    use carrier::{CARRIER_MAX_HOLD, CarrierHold};

    let t0 = Instant::now();
    let mut hold = CarrierHold::default();
    let idle = hold.look(t0, Ok(Vec::new()));
    assert_eq!(idle.busy, None);
    assert!(!idle.new_session);

    let mac = vec!["device-a/s1".to_owned()];
    let attached = hold.look(t0 + Duration::from_secs(60), Ok(mac.clone()));
    assert!(attached.busy.as_deref().is_some_and(|why| why.contains("1 carrier session")));
    assert!(attached.new_session, "a session the last look did not see is a new connect");

    let later = hold.look(t0 + Duration::from_secs(60) + CARRIER_MAX_HOLD / 2, Ok(mac.clone()));
    assert!(later.busy.is_some(), "still inside the bound");
    assert!(!later.new_session);

    let unknown = hold.look(
        t0 + Duration::from_secs(60) + CARRIER_MAX_HOLD / 2,
        Err("its admin channel answered exit status: 1".to_owned()),
    );
    assert!(unknown.busy.as_deref().is_some_and(|why| why.contains("unknown")), "{unknown:?}");

    let passed = hold.look(t0 + Duration::from_secs(60) + CARRIER_MAX_HOLD, Ok(mac.clone()));
    assert_eq!(passed.busy, None, "a stuck session holds no update past the bound");
    assert!(passed.bound_passed);
    let again = hold.look(t0 + Duration::from_secs(120) + CARRIER_MAX_HOLD, Ok(mac));
    assert_eq!(again.busy, None);
    assert!(!again.bound_passed, "the bound is reported once");

    // The Mac leaves; its next attach is held from that look on.
    let t1 = t0 + 2 * CARRIER_MAX_HOLD;
    assert_eq!(hold.look(t1, Ok(Vec::new())).busy, None);
    let back = hold.look(t1 + Duration::from_secs(5), Ok(vec!["device-a/s2".to_owned()]));
    assert!(back.busy.is_some());
    assert!(back.new_session);
}

/// The admin channel's list: connected and reconnecting (inside the resume
/// lease) sessions are attached, a restart would end both; closed ones are not.
#[test]
fn attached_carrier_sessions_are_connected_or_reconnecting() {
    let list = json!([
        {"device_id": "d1", "session_id": "a", "generation": 1, "state": "connected",
         "resume_lease_remaining_ms": null, "lane_bindings": [], "physical_link_count": 1},
        {"device_id": "d1", "session_id": "b", "generation": 2, "state": "reconnecting",
         "resume_lease_remaining_ms": 9000, "lane_bindings": [], "physical_link_count": 0},
        {"device_id": "d2", "session_id": "c", "generation": 1, "state": "closed",
         "resume_lease_remaining_ms": null, "lane_bindings": [], "physical_link_count": 0},
        {"device_id": "d2", "session_id": "d", "generation": 1, "state": "disconnected",
         "resume_lease_remaining_ms": null, "lane_bindings": [], "physical_link_count": 0},
    ]);
    assert_eq!(
        carrier::attached_sessions_in(&list.to_string()),
        Some(vec!["d1/a#1".to_owned(), "d1/b#2".to_owned()])
    );
    assert_eq!(carrier::attached_sessions_in("[]"), Some(Vec::new()));
    assert_eq!(carrier::attached_sessions_in("{\"error\": \"no daemon\"}"), None);
    assert_eq!(carrier::attached_sessions_in("remote daemon is not running"), None);
}

/// A claimed spare raises neither `Resumed` nor `Bound`; what its updater
/// sees is the person's first carrier session. A session the last look did
/// not see starts the connect hold, so the flip waits through that first
/// connect even once the carrier hold's bound has passed.
#[cfg(target_os = "linux")]
#[test]
fn a_new_carrier_session_starts_the_connect_hold() {
    use std::time::Duration;

    let _shared = SHARED_CARRIER_HOLD.lock().unwrap_or_else(|e| e.into_inner());
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    assert_eq!(role::carrier_busy_from(&paths, Ok(Vec::new())), None);
    let busy = role::carrier_busy_from(&paths, Ok(vec!["claimer/first-link".to_owned()]));
    assert!(busy.is_some(), "an attached session holds the update");
    let left = role::held_for(&paths).expect("a new carrier session holds the next flip");
    assert!(left > role::CONNECT_HOLD - Duration::from_secs(5), "{left:?}");
    match role::held_outcome(&paths) {
        Some(role::Outcome::Busy(why)) => assert!(why[0].contains("connect hold"), "{why:?}"),
        other => panic!("the flip is not held: {other:?}"),
    }
}

/// The Cloud role's bind commit (a fresh machine bound to its person) starts
/// the connect hold through the same call, which the supervisor's `Bound`
/// (an instance id change) does not cover.
#[cfg(target_os = "linux")]
#[test]
fn a_bind_commit_starts_the_connect_hold() {
    use std::time::Duration;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    assert!(
        role::hold_connects(&paths, gate::HoldKind::Connect),
        "no restart pending: the bind goes"
    );
    let left = role::held_for(&paths).expect("a bind holds the next flip");
    assert!(left > role::CONNECT_HOLD - Duration::from_secs(5), "{left:?}");
}

#[cfg(target_os = "linux")]
const SECOND_NS: i128 = 1_000_000_000;
/// A boot time of the pause tests (ns).
#[cfg(target_os = "linux")]
const B0: i128 = 5_000_000 * SECOND_NS;

/// The pause watch at `B0`, its last look, with no pause found yet.
#[cfg(target_os = "linux")]
fn watch_at_b0() -> crate::agent::PauseWatch {
    let watch = crate::agent::PauseWatch::new();
    watch.looked(B0, false);
    watch
}

/// The boot and wall clock `s` seconds after `B0` / `T0_MS`.
#[cfg(target_os = "linux")]
fn at(s: i128) -> (i128, u64) {
    (B0 + s * SECOND_NS, T0_MS + u64::try_from(s).unwrap() * 1000)
}

/// Review F1 of #38280: each look at `realtime - boottime` compares with the
/// look just before it, so many clock syncs, each below a restore's jump,
/// never start the connect hold however far they move the clock in total.
/// One real jump still does.
#[cfg(target_os = "linux")]
#[test]
fn many_small_clock_syncs_never_start_a_restore_hold() {
    let step = crate::agent::RESUME_CLOCK_JUMP_NS - 1;
    let mut last = None;
    let mut offset = 0_i128;
    assert!(!role::restore_look(&mut last, offset), "the first look has nothing to compare");
    for _ in 0..1000 {
        offset += step;
        assert!(!role::restore_look(&mut last, offset), "a sync started a hold at {offset}");
    }
    assert!(offset > 1000 * crate::agent::RESUME_CLOCK_JUMP_NS / 2, "the syncs added up");
    assert!(role::restore_look(&mut last, offset + 3600 * 1_000_000_000), "a restore");
    assert!(!role::restore_look(&mut last, offset + 3600 * 1_000_000_000 + step));
}

/// A claimed spare is a paused machine resumed, and on Freestyle the boot
/// clock runs through the pause (every production probe machine, 2026-11-07
/// to 11-08, reports one boot at 2026-10-31T03:02Z), so `realtime - boottime`
/// never moves. The worker's 60 s wait ends at once on the resume and its
/// hold ran out before the pause: 17 of 45 production chat runs flipped 1 to
/// 184 s after the create. The pause watch counted it: that holds the flip.
#[cfg(target_os = "linux")]
#[test]
fn a_pause_the_watch_found_starts_the_connect_hold() {
    use std::sync::atomic::AtomicU64;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let gate = gate::Gate::new(&paths);
    let watch = watch_at_b0();
    let handled = AtomicU64::new(watch.pause_seq());
    // An ordinary minute, the watch looking every second: no hold.
    watch.looked(at(64).0, false);
    assert!(!role::hold_if_paused(&paths, &watch, &handled, at(65)));
    assert_eq!(gate.held_left(at(65).1).unwrap(), None);
    // Paused 40 minutes in its pool, then claimed: the watch found it.
    watch.looked(at(65 + 2400).0, true);
    let resumed = at(65 + 2401);
    assert!(role::hold_if_paused(&paths, &watch, &handled, resumed));
    assert_eq!(gate.held_left(resumed.1).unwrap(), Some(gate::PAUSE_WAKE_HOLD));
    // Handled: the next look, with the watch fresh, holds no more.
    watch.looked(at(65 + 2404).0, false);
    assert!(!role::hold_if_paused(&paths, &watch, &handled, at(65 + 2405)));
}

/// The pause watch's hold is the machine's own wake, a resume hold: the
/// Scaler's refresh of the spare it just claimed
/// (`cmux host update check --skip-resume-hold`, no bind on it) flips past
/// it, and a plain check is held by it.
#[cfg(target_os = "linux")]
#[test]
fn a_pause_watch_hold_flips_with_the_flag_and_holds_without_it() {
    use std::sync::atomic::AtomicU64;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let watch = watch_at_b0();
    let handled = AtomicU64::new(watch.pause_seq());
    watch.looked(at(65 + 2400).0, true);
    let resumed = at(65 + 2401);
    assert!(role::hold_if_paused(&paths, &watch, &handled, resumed));
    let now = resumed.1 + 1_000;

    let (gated, skipped) =
        role::flip_in_gate(&paths, || now, gate::Honor::All, || Ok(Vec::new()), || false, no_flip);
    assert!(matches!(gated, role::Gated::Held(_)), "{gated:?}");
    assert_eq!(skipped, None);

    let mut flipped = false;
    let (gated, skipped) = role::flip_in_gate(
        &paths,
        || now,
        gate::Honor::AllButResume,
        || Ok(Vec::new()),
        || false,
        |_| {
            flipped = true;
            Ok::<(), ()>(())
        },
    );
    assert!(matches!(gated, role::Gated::Flipped), "{gated:?}");
    assert!(flipped);
    assert_eq!(skipped, Some(gate::HoldKind::Resume));
}

/// A wait or check that ends at the resume can look before the watch wakes
/// from the same pause: a watch that has not looked for longer than a pause
/// takes to find is still waking from one, and that holds too.
#[cfg(target_os = "linux")]
#[test]
fn a_pause_the_watch_has_not_woken_from_yet_holds() {
    use std::sync::atomic::AtomicU64;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let watch = watch_at_b0();
    let handled = AtomicU64::new(watch.pause_seq());
    // 2 s since its last look: within a tick and its slack.
    assert!(!role::hold_if_paused(&paths, &watch, &handled, at(2)));
    // 3 minutes since: the machine was stopped.
    assert!(role::hold_if_paused(&paths, &watch, &handled, at(180)));
    assert!(gate::Gate::new(&paths).held_left(at(180).1).unwrap().is_some());
}

/// Design review of #39049 (cloud-v0-lead): a spare paused 3 minutes during
/// a check and then claimed is held, whether the check returns early (its
/// busy look timed out across the pause) or goes on to its flip.
#[cfg(target_os = "linux")]
#[test]
fn a_three_minute_pause_during_a_check_that_returns_early_holds() {
    use std::sync::atomic::AtomicU64;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let watch = watch_at_b0();
    let handled = AtomicU64::new(watch.pause_seq());
    let clock = || at(182);
    let outcome = role::check_step(&paths, &watch, &handled, &clock, || {
        // The busy look: paused 3 minutes, then the watch woke and found it.
        watch.looked(at(181).0, true);
        role::Outcome::Busy(vec!["acpmux: timed out".to_owned()])
    });
    assert!(matches!(outcome, role::Outcome::Busy(_)), "{outcome:?}");
    assert_eq!(gate::Gate::new(&paths).held_left(at(182).1).unwrap(), Some(gate::PAUSE_WAKE_HOLD));

    // A quick check that returns early holds nothing.
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let watch = watch_at_b0();
    let handled = AtomicU64::new(watch.pause_seq());
    let quick = || at(2);
    role::check_step(&paths, &watch, &handled, &quick, || role::Outcome::Current("abc".to_owned()));
    assert_eq!(gate::Gate::new(&paths).held_left(at(2).1).unwrap(), None);
}

#[cfg(target_os = "linux")]
#[test]
fn a_three_minute_pause_during_a_check_holds_its_flip() {
    use std::sync::atomic::AtomicU64;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let watch = watch_at_b0();
    let handled = AtomicU64::new(watch.pause_seq());
    // Paused 3 minutes during the staging download; the watch found it.
    watch.looked(at(181).0, true);
    let mut last = Some(0);
    assert!(role::flip_look(&paths, &watch, &handled, None, &mut last, 0, at(182)));
    let gate = gate::Gate::new(&paths);
    assert_eq!(gate.held_left(at(182).1).unwrap(), Some(gate::PAUSE_WAKE_HOLD));
    // The flip runs inside the gate, which refuses it while the hold is on.
    assert!(gate.run(at(182).1, gate::Honor::All, |_| ()).is_err(), "the flip ran under the hold");
}

/// Follow-up of #39049 (cloud-v0-lead): the pause record must reach the
/// processes that flip outside the service, the operator's `cmux host update
/// check`. The service's watch writes each look and pause to the record file,
/// and a watch loaded from it holds by the same rule: a pause it found, and a
/// watch still waking from one.
#[cfg(target_os = "linux")]
#[test]
fn another_process_reads_the_pause_record_and_holds() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let file = paths.at(PAUSE_FILE);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    let service = crate::agent::PauseWatch::new();
    service.persist_to(file);
    service.looked(B0, false);

    // The operator's check, in its own process: no watch of its own.
    let check = role::OtherLook::start(&paths, 0);
    let looks = check.looks();
    assert!(looks.watch.has_looked(), "the record did not reach the other process");
    assert!(!role::hold_if_paused(&paths, looks.watch, looks.handled, at(5)));
    // Still waking from a 3-minute pause: held.
    assert!(role::hold_if_paused(&paths, looks.watch, looks.handled, at(180)));

    // The service's watch counts the pause after this check took its count:
    // held once, by the count the file carries.
    service.looked(at(181).0, true);
    assert!(role::hold_if_paused(&paths, looks.watch, looks.handled, at(182)));
    assert!(!role::hold_if_paused(&paths, looks.watch, looks.handled, at(183)));
    // A check that starts after it takes it as handled.
    let later = role::OtherLook::start(&paths, 0);
    let looks = later.looks();
    assert!(!role::hold_if_paused(&paths, looks.watch, looks.handled, at(184)));
    // No record at all: nothing to read, no hold.
    let none = crate::agent::PauseWatch::load(&dir.path().join("missing.json"));
    assert!(!none.has_looked());
}

/// The operator's check keeps its own restore look from its start: a restore
/// during it holds its flip, though the service's worker in another process
/// holds the baseline.
#[cfg(target_os = "linux")]
#[test]
fn another_process_keeps_its_own_restore_look() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let check = role::OtherLook::start(&paths, 0);
    let looks = check.looks();
    let mut last = looks.offset.lock().unwrap();
    assert!(role::flip_look(
        &paths,
        looks.watch,
        looks.handled,
        None,
        &mut last,
        3_600 * SECOND_NS,
        at(5),
    ));
    assert_eq!(gate::Gate::new(&paths).held_left(at(5).1).unwrap(), Some(role::CONNECT_HOLD));
}

/// Review F2 of #39049: a pause the watch found after the previous wait's
/// last look and before the next step began is still held. Comparing the
/// pause's time with the step's start missed it; the count the worker keeps
/// across steps does not.
#[cfg(target_os = "linux")]
#[test]
fn a_pause_found_between_two_steps_holds() {
    use std::sync::atomic::AtomicU64;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let watch = watch_at_b0();
    let handled = AtomicU64::new(watch.pause_seq());
    // The wait's last look at 60 s found nothing.
    watch.looked(at(60).0, false);
    assert!(!role::hold_if_paused(&paths, &watch, &handled, at(60)));
    // Between the wait and the check: a 3-minute pause, which the watch found.
    watch.looked(at(250).0, true);
    // The check starts after that and returns early; its look still holds.
    let clock = || at(255);
    role::check_step(&paths, &watch, &handled, &clock, || role::Outcome::Current("abc".to_owned()));
    assert_eq!(gate::Gate::new(&paths).held_left(at(255).1).unwrap(), Some(gate::PAUSE_WAKE_HOLD));
}

/// Review F1 of #39049: where a restore stops the boot clock, the pause watch
/// stays fresh and the supervisor counts the restore only when its clock-set
/// dispatch runs. A flip that looks before that dispatch is still held by
/// its own `realtime - boottime` look.
#[cfg(target_os = "linux")]
#[test]
fn a_restore_the_supervisor_has_not_dispatched_holds_the_flip() {
    use std::sync::atomic::AtomicU64;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let watch = watch_at_b0();
    let handled = AtomicU64::new(watch.pause_seq());
    // The watch looked a moment ago and counted nothing: no found() yet.
    watch.looked(at(5).0, false);
    let offset = 1_000 * SECOND_NS;
    let mut last = Some(offset);
    // A sync's drift: no hold.
    assert!(!role::flip_look(&paths, &watch, &handled, None, &mut last, offset + SECOND_NS, at(6)));
    // Restored after an hour stopped: realtime moved against the boot clock.
    assert!(role::flip_look(
        &paths,
        &watch,
        &handled,
        None,
        &mut last,
        offset + 3600 * SECOND_NS,
        at(7)
    ));
    assert_eq!(gate::Gate::new(&paths).held_left(at(7).1).unwrap(), Some(role::CONNECT_HOLD));
}

/// Review F2 of #38326: the health timeout's rollback waits while carrier
/// sessions are attached, looking again every BUSY_RETRY, and stops waiting when
/// the role stops.
#[cfg(target_os = "linux")]
#[test]
fn the_health_timeout_rollback_waits_for_carrier_sessions() {
    let mut looks =
        vec![None, Some("1 carrier session(s) attached".to_owned()), Some("1".to_owned())];
    let mut carrier = || looks.pop().flatten();
    // `wait` with no message times out after BUSY_RETRY: too slow for a test,
    // so a Check stands in for each look.
    let (tx, rx_checks) = std::sync::mpsc::channel();
    tx.send(role::Msg::Check).unwrap();
    tx.send(role::Msg::Check).unwrap();
    assert!(
        resolve::timeout_rollback_waits(&mut carrier, || None, &rx_checks),
        "it rolls back once idle"
    );
    assert!(looks.is_empty(), "it looked until the sessions left");

    let mut attached = || Some("1 carrier session(s) attached".to_owned());
    tx.send(role::Msg::Stop).unwrap();
    assert!(
        !resolve::timeout_rollback_waits(&mut attached, || None, &rx_checks),
        "a stop ends the wait"
    );
}

/// Review F2 of #38326: the guard's rollback waits for carrier sessions too,
/// and the bound ends that wait: past CARRIER_MAX_HOLD a stuck session no
/// longer keeps a build that never proved itself.
#[cfg(target_os = "linux")]
#[test]
fn the_guard_rollback_waits_for_carrier_sessions_up_to_the_bound() {
    use std::cell::Cell;
    use std::time::{Duration, Instant};

    let t0 = Instant::now();
    let clock = Cell::new(t0);
    let mut hold = carrier::CarrierHold::default();
    let mut carrier = || hold.look(clock.get(), Ok(vec!["stuck/session".to_owned()])).busy;
    let mut slept = Duration::ZERO;
    resolve::guard_rollback_waits(
        &mut carrier,
        || None,
        |d| {
            slept += d;
            clock.set(clock.get() + d);
        },
    );
    assert!(slept >= carrier::CARRIER_MAX_HOLD, "it rolled back after {slept:?}");
    assert!(slept < carrier::CARRIER_MAX_HOLD + Duration::from_secs(120), "{slept:?}");

    let mut idle = || None;
    let mut slept = Duration::ZERO;
    resolve::guard_rollback_waits(&mut idle, || None, |d| slept += d);
    assert_eq!(slept, Duration::ZERO, "no session, no wait");
}

/// Review F1 of #38326 (P2): a reconnect inside the resume lease keeps its
/// device and session ids and bumps only the generation. It is a new connect:
/// past the carrier hold's bound it still starts the connect hold.
#[test]
fn a_reconnect_in_the_resume_lease_is_a_new_session_past_the_bound() {
    use std::time::Duration;

    use carrier::{CARRIER_MAX_HOLD, CarrierHold};

    let row = |generation: u64| {
        json!([{"device_id": "mac", "session_id": "s1", "generation": generation,
                "state": "connected", "resume_lease_remaining_ms": null,
                "lane_bindings": [], "physical_link_count": 1}])
        .to_string()
    };
    let t0 = std::time::Instant::now();
    let mut hold = CarrierHold::default();
    let first = carrier::attached_sessions_in(&row(1)).unwrap();
    assert!(hold.look(t0, Ok(first.clone())).new_session);
    let past = hold.look(t0 + CARRIER_MAX_HOLD, Ok(first));
    assert_eq!(past.busy, None, "past the bound");
    assert!(!past.new_session);

    let reconnected = carrier::attached_sessions_in(&row(2)).unwrap();
    let look = hold.look(t0 + CARRIER_MAX_HOLD + Duration::from_secs(60), Ok(reconnected));
    assert!(look.new_session, "a reconnect that bumped the generation is a new connect");
}

/// Review F2 of #38326 (P2): when every read failed (here past the bound),
/// the first list that reads holds the update as a new connect: its
/// sessions were never seen, so they start the connect hold.
#[test]
fn the_first_read_after_failed_reads_counts_its_sessions_as_new() {
    use std::time::Duration;

    use carrier::{CARRIER_MAX_HOLD, CarrierHold};

    let t0 = std::time::Instant::now();
    let mut hold = CarrierHold::default();
    let unknown = || Err("its admin channel answered exit status: 1".to_owned());
    assert!(hold.look(t0, unknown()).busy.is_some(), "an unreadable list holds");
    let past = hold.look(t0 + CARRIER_MAX_HOLD, unknown());
    assert_eq!(past.busy, None, "the unreadable list's hold is bounded");
    assert!(!past.new_session);

    let read =
        hold.look(t0 + CARRIER_MAX_HOLD + Duration::from_secs(60), Ok(vec!["mac/s1#1".to_owned()]));
    assert!(read.new_session, "sessions never seen before are new");
    // The first look with nothing to compare counts its sessions too.
    let mut fresh = CarrierHold::default();
    assert!(fresh.look(t0, Ok(vec!["mac/s1#1".to_owned()])).new_session);
    assert!(!CarrierHold::default().look(t0, Ok(Vec::new())).new_session);
}

/// Review F2 of #38326, the exact sequence: reads of the session list fail
/// (past the carrier hold's bound), then the first one that reads shows an
/// attached session, and that look starts the 5-minute connect hold.
#[cfg(target_os = "linux")]
#[test]
fn failed_reads_then_an_attached_session_start_the_connect_hold() {
    use std::time::{Duration, Instant};

    use carrier::{CARRIER_MAX_HOLD, CarrierHold};

    let dir = tempfile::tempdir().unwrap();
    let held = gate::Gate::new(&Paths::new(dir.path()));
    let start = || {
        held.hold(T0_MS, role::CONNECT_HOLD, gate::HoldKind::Connect).unwrap();
    };
    let t0 = Instant::now();
    let mut hold = CarrierHold::default();
    for minute in 0..=CARRIER_MAX_HOLD.as_secs() / 60 {
        let at = t0 + Duration::from_secs(minute * 60);
        let look = hold.look(at, Err("its admin channel answered exit status: 1".to_owned()));
        role::act_on_look(look, start);
    }
    assert_eq!(held.held_left(T0_MS).unwrap(), None, "failed reads start no connect hold");

    let at = t0 + CARRIER_MAX_HOLD + Duration::from_secs(120);
    let look = hold.look(at, Ok(vec!["mac/s1#1".to_owned()]));
    role::act_on_look(look, start);
    let left =
        held.held_left(T0_MS).unwrap().expect("the first readable session starts the connect hold");
    assert_eq!(left, role::CONNECT_HOLD);
}

/// Review P1s of #38483 at b82f2bf1: the connect hold and the pending
/// restart live in the state dir (`gate::Gate`, one flock-guarded file), not
/// in a process's memory, so `cmux host update check` (its own process),
/// the guard and the service all see them. Two handles on one root stand in
/// for the service and the CLI.
fn gate_handles() -> (tempfile::TempDir, gate::Gate, gate::Gate) {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    (dir, gate::Gate::new(&paths), gate::Gate::new(&paths))
}

const T0_MS: u64 = 1_794_000_000_000;

/// (a) The CLI's check sees the service's connect hold and doesn't flip;
/// once the hold ends it does.
#[test]
fn a_cli_check_sees_the_service_connect_hold_and_does_not_flip() {
    use std::time::Duration;

    let (_dir, service, cli) = gate_handles();
    assert!(
        service.hold(T0_MS, gate::CONNECT_HOLD, gate::HoldKind::Connect).unwrap(),
        "a bind with no restart pending goes"
    );
    let mut ran = false;
    let held = cli.run(T0_MS + 60_000, gate::Honor::All, |_| ran = true);
    assert!(
        matches!(held, Err(gate::Refused::Held(left)) if left == gate::CONNECT_HOLD - Duration::from_secs(60))
    );
    assert!(!ran, "the CLI flipped during the service's connect hold");
    assert_eq!(
        cli.held_left(T0_MS + 60_000).unwrap(),
        Some(gate::CONNECT_HOLD - Duration::from_secs(60))
    );

    let after = T0_MS + gate::CONNECT_HOLD.as_millis() as u64;
    assert_eq!(cli.held_left(after).unwrap(), None);
    assert!(cli.run(after, gate::Honor::All, |_| ran = true).is_ok());
    assert!(ran, "past the hold the CLI flips");
}

/// (b) A restart the CLI queued is pending for the service: a bind there
/// refuses until the restarted service clears the mark at its start.
#[test]
fn a_cli_queued_restart_refuses_binds_until_the_service_restarts() {
    let (_dir, service, cli) = gate_handles();
    assert!(cli.run(T0_MS, gate::Honor::All, |inside| inside.restart_queued(T0_MS)).is_ok());
    assert!(
        !service.hold(T0_MS + 1_000, gate::CONNECT_HOLD, gate::HoldKind::Connect).unwrap(),
        "a bind went out with a restart pending"
    );
    assert!(
        !service.hold(T0_MS + 30_000, gate::CONNECT_HOLD, gate::HoldKind::Connect).unwrap(),
        "still pending 30 s on"
    );
    // The restarted cmux-host clears the mark before it accepts binds.
    service.service_started();
    assert!(
        service.hold(T0_MS + 31_000, gate::CONNECT_HOLD, gate::HoldKind::Connect).unwrap(),
        "the restarted service binds"
    );
}

/// (c) The pending mark lasts at most RESTART_PENDING_FOR from when the
/// restart was queued (`restart_queued`'s `now_ms`, not the run's start): a
/// restart that never came can't block binds for ever.
#[test]
fn a_pending_restart_mark_expires_after_its_bound() {
    let (_dir, service, cli) = gate_handles();
    assert!(
        cli.run(T0_MS, gate::Honor::Nothing, |inside| inside.restart_queued(T0_MS)).is_ok(),
        "a rollback runs under no hold too"
    );
    let bound = gate::RESTART_PENDING_FOR.as_millis() as u64;
    assert!(!service.hold(T0_MS + bound - 1, gate::CONNECT_HOLD, gate::HoldKind::Connect).unwrap());
    assert!(
        service.hold(T0_MS + bound, gate::CONNECT_HOLD, gate::HoldKind::Connect).unwrap(),
        "the mark outlived its bound"
    );
}

/// A bind in the service that lands while the CLI's gate runs waits on the
/// flock until the CLI queued its restart, then refuses; a rollback (which
/// the hold doesn't stop) and a `--skip-resume-hold` check are serialized
/// the same way.
#[test]
fn a_bind_waits_for_another_process_gate_and_sees_its_restart() {
    use std::sync::mpsc;
    use std::time::{Duration, Instant};

    for honor in [gate::Honor::All, gate::Honor::AllButResume, gate::Honor::Nothing] {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_owned();
        let (in_window, window) = mpsc::channel::<()>();
        let cli = std::thread::spawn(move || {
            gate::Gate::new(&Paths::new(&root)).run(T0_MS, honor, |inside| {
                in_window.send(()).unwrap();
                std::thread::sleep(Duration::from_millis(200));
                inside.restart_queued(T0_MS);
                Instant::now()
            })
        });
        window.recv().unwrap();
        let may_bind = gate::Gate::new(&Paths::new(dir.path()))
            .hold(T0_MS + 100, gate::CONNECT_HOLD, gate::HoldKind::Connect)
            .unwrap();
        let bind_done = Instant::now();
        let queued_at = cli.join().unwrap().unwrap();
        assert!(bind_done >= queued_at, "the bind did not wait for the gate");
        assert!(!may_bind, "a bind went out between the flip and the restart");
    }
}

/// Review F1 of #38326's P2s: the connection list fails closed. An entry
/// that is not a session object, an unknown state or a missing field makes
/// the whole list unreadable (`None`, which holds the update), never an
/// empty list that lets a restart cut an attached session.
#[test]
fn a_malformed_connection_list_fails_closed() {
    let row = |state: &str| {
        json!({"device_id": "d", "session_id": "s", "generation": 1, "state": state,
               "resume_lease_remaining_ms": null, "lane_bindings": [], "physical_link_count": 1})
    };
    assert_eq!(carrier::attached_sessions_in("[null]"), None, "[null]");
    assert_eq!(carrier::attached_sessions_in("[1, \"x\"]"), None);
    let unknown = json!([row("connected"), row("half-open")]);
    assert_eq!(carrier::attached_sessions_in(&unknown.to_string()), None, "an unknown state");
    for field in ["device_id", "session_id", "generation", "state"] {
        let mut entry = row("connected");
        entry.as_object_mut().unwrap().remove(field);
        let list = json!([entry]).to_string();
        assert_eq!(carrier::attached_sessions_in(&list), None, "missing {field}");
    }
    let mut wrong = row("connected");
    wrong["generation"] = json!("1");
    assert_eq!(
        carrier::attached_sessions_in(&json!([wrong]).to_string()),
        None,
        "a string generation"
    );
    // Known states still read.
    let fine = json!([row("connected"), row("closed")]).to_string();
    assert_eq!(carrier::attached_sessions_in(&fine), Some(vec!["d/s#1".to_owned()]));
}

/// Review F2 of #38483: a gate state that can't be read (here, unparsable)
/// fails closed. No update flips on it, a bind that would go out is refused,
/// and the gate replaces it with a held, restart-pending state that lapses
/// on its own, so a machine never wedges on a bad file.
#[test]
fn an_unreadable_gate_state_fails_closed_then_recovers() {
    let (dir, service, cli) = gate_handles();
    let paths = Paths::new(dir.path());
    std::fs::create_dir_all(paths.at(gate::GATE_FILE).parent().unwrap()).unwrap();
    std::fs::write(paths.at(gate::GATE_FILE), b"{not json").unwrap();
    let mut flipped = false;
    assert!(cli.run(T0_MS, gate::Honor::All, |_| flipped = true).is_err());
    assert!(!flipped, "an update flipped on an unreadable gate state");
    assert!(
        !service.hold(T0_MS, gate::CONNECT_HOLD, gate::HoldKind::Connect).unwrap(),
        "a bind went out on an unreadable gate state"
    );
    let later = T0_MS + gate::CONNECT_HOLD.as_millis() as u64 + 1;
    assert!(
        service.hold(later, gate::CONNECT_HOLD, gate::HoldKind::Connect).unwrap(),
        "the gate never recovered"
    );
    let mut ran = false;
    let after_hold = later + gate::CONNECT_HOLD.as_millis() as u64 + 1;
    assert!(cli.run(after_hold, gate::Honor::All, |_| ran = true).is_ok());
    assert!(ran);
}

/// Review F1 of #38483: a rollback refused by a bind in flight looks at
/// carrier sessions again (the bound machine's first link may be one) and
/// retries; it rolls back once the bind is done and no session holds it.
#[cfg(target_os = "linux")]
#[test]
fn a_rollback_refused_by_a_bind_in_flight_looks_again_and_retries() {
    use std::time::Duration;

    let mut looks = vec![None, Some("1 carrier session(s) attached".to_owned()), None];
    let mut carrier = || looks.pop().flatten();
    let mut tries = vec![None, Some(Duration::from_secs(5))];
    let mut waited = Vec::new();
    assert!(resolve::rollback_when_clear(
        &mut carrier,
        || tries.pop().flatten(),
        |d| {
            waited.push(d);
            true
        }
    ));
    assert!(tries.is_empty(), "it did not retry after the bind");
    assert!(looks.is_empty(), "it did not look at carrier sessions again");
    assert_eq!(waited, [Duration::from_secs(5), role::BUSY_RETRY]);
}

/// Review F1 of #38483: a rollback the gate refused for a bind in flight
/// marks the restart pending, so no new bind starts and the wait is bounded
/// by the one in flight.
#[test]
fn a_rollback_refused_by_a_bind_in_flight_stops_new_binds() {
    let (_dir, service, cli) = gate_handles();
    assert!(service.begin_bind(T0_MS).unwrap());
    let mut ran = false;
    let refused = cli.run(T0_MS + 1_000, gate::Honor::Nothing, |_| ran = true);
    assert!(matches!(refused, Err(gate::Refused::BindInFlight(_))), "{refused:?}");
    assert!(!ran);
    assert!(!service.begin_bind(T0_MS + 2_000).unwrap(), "a new bind started under the rollback");
    service.end_bind(T0_MS + 3_000).unwrap();
    assert!(cli.run(T0_MS + 4_000, gate::Honor::Nothing, |_| ran = true).is_ok());
    assert!(ran, "the rollback did not go once the bind was done");
    // A bind whose process died before clearing its mark holds for the bound only.
    let (_dir, service, cli) = gate_handles();
    assert!(service.begin_bind(T0_MS).unwrap());
    let lapsed = T0_MS + gate::BIND_IN_FLIGHT_FOR.as_millis() as u64;
    assert!(
        cli.run(lapsed, gate::Honor::Nothing, |_| ()).is_ok(),
        "a dead bind's mark outlived its bound"
    );
}

/// Review of #38731: repairing an unparsable gate state keeps the bind
/// barrier. The bind that was in flight when the file broke may still be,
/// so a rollback waits for a fresh in-flight bound before it flips.
#[test]
fn a_repaired_gate_state_keeps_a_bind_in_flight() {
    let (dir, _service, cli) = gate_handles();
    let paths = Paths::new(dir.path());
    std::fs::create_dir_all(paths.at(gate::GATE_FILE).parent().unwrap()).unwrap();
    std::fs::write(paths.at(gate::GATE_FILE), b"{not json").unwrap();
    let mut ran = false;
    let refused = cli.run(T0_MS, gate::Honor::Nothing, |_| ran = true);
    assert!(matches!(refused, Err(gate::Refused::BindInFlight(_))), "{refused:?}");
    assert!(!ran, "a rollback flipped over a repaired gate state");
    let lapsed = T0_MS + gate::BIND_IN_FLIGHT_FOR.as_millis() as u64;
    assert!(cli.run(lapsed, gate::Honor::Nothing, |_| ran = true).is_ok());
    assert!(ran, "the repaired barrier outlived its bound");
}

/// The tests that drive the forward update's carrier hold (a global) take
/// this, so they never see each other's sessions.
#[cfg(target_os = "linux")]
static SHARED_CARRIER_HOLD: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Review of #38483 (P2): a rollback's wait has its own carrier hold, started
/// when the wait begins. Past the forward update's 30-minute bound, a
/// session that just reconnected still holds the rollback, for the
/// rollback's own bound.
#[cfg(target_os = "linux")]
#[test]
fn a_rollback_wait_after_the_forward_hold_expired_still_holds_a_new_session() {
    use std::time::{Duration, Instant};

    let _shared = SHARED_CARRIER_HOLD.lock().unwrap_or_else(|e| e.into_inner());
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let t0 = Instant::now();
    let past_bound = t0 + carrier::CARRIER_MAX_HOLD + Duration::from_secs(60);
    // The forward update held for a stuck session until its bound passed.
    assert!(role::carrier_busy_at(&paths, t0, Ok(vec!["d1/a#1".to_owned()])).is_some());
    assert_eq!(role::carrier_busy_at(&paths, past_bound, Ok(vec!["d1/a#1".to_owned()])), None);

    // The rollback's wait begins; the session just reconnected.
    let mut rollback = role::RollbackCarrier::default();
    let reconnected = || Ok(vec!["d1/a#2".to_owned()]);
    assert!(
        rollback.look(&paths, past_bound, reconnected()).is_some(),
        "the rollback restarted under a session that just reconnected"
    );
    let later = past_bound + carrier::CARRIER_MAX_HOLD - Duration::from_secs(60);
    assert!(rollback.look(&paths, later, reconnected()).is_some(), "held under its own bound");
    let after = past_bound + carrier::CARRIER_MAX_HOLD + Duration::from_secs(1);
    assert_eq!(rollback.look(&paths, after, reconnected()), None, "its own bound passed");
    assert_eq!(rollback.look(&paths, after, Err("unreadable".to_owned())), None);
}

/// The flip a held check must never make.
#[cfg(target_os = "linux")]
fn no_flip(_: &gate::Inside) -> Result<(), ()> {
    panic!("flipped while a hold the check honors was on")
}

/// The Scaler's spare refresh (`cmux host update check --skip-resume-hold`)
/// after the resume it made: the resume's hold alone no longer stops the
/// flip, and the answer names the hold it went past.
#[cfg(target_os = "linux")]
#[test]
fn a_resume_hold_alone_flips_with_the_flag() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let gate = gate::Gate::new(&paths);
    gate.hold(T0_MS, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    let mut flipped = false;
    let (gated, skipped) = role::flip_in_gate(
        &paths,
        || T0_MS + 1_000,
        gate::Honor::AllButResume,
        || Ok(Vec::new()),
        || false,
        |_| {
            flipped = true;
            Ok::<(), ()>(())
        },
    );
    assert!(matches!(gated, role::Gated::Flipped), "{gated:?}");
    assert!(flipped);
    assert_eq!(skipped, Some(gate::HoldKind::Resume));

    // With no hold on, nothing was skipped.
    let past = T0_MS + gate::CONNECT_HOLD.as_millis() as u64;
    let ran = gate.run(past, gate::Honor::AllButResume, |inside| inside.skipped());
    assert_eq!(ran, Ok(None));

    let updating = role::Outcome::Updating(COMMIT.to_owned()).json(skipped);
    assert_eq!(updating["state"], "updating");
    assert_eq!(updating["skipped_hold"], "resume");
    let busy = role::Outcome::Busy(vec!["1 carrier session(s) attached".to_owned()]).json(skipped);
    assert_eq!(
        (busy["state"].as_str(), busy["skipped_hold"].as_str()),
        (Some("busy"), Some("resume"))
    );
    let plain = role::Outcome::Updating(COMMIT.to_owned()).json(None);
    assert_eq!(plain, json!({"state": "updating", "detail": format!("updating to {COMMIT}")}));
}

/// Without the flag (a plain `check`, the service's own loop) a resume hold
/// holds the flip exactly as before. The service's `Resumed` takes a resume
/// hold, its `Bound` a connect hold.
#[cfg(target_os = "linux")]
#[test]
fn a_resume_hold_without_the_flag_is_busy() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    gate::Gate::new(&paths).hold(T0_MS, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    let (gated, skipped) = role::flip_in_gate(
        &paths,
        || T0_MS + 1_000,
        gate::Honor::All,
        || Ok(Vec::new()),
        || false,
        no_flip,
    );
    assert!(matches!(gated, role::Gated::Held(_)), "{gated:?}");
    assert_eq!(skipped, None);

    let image_dir = tempfile::tempdir().unwrap();
    let paths = image(image_dir.path());
    let mut updater = role::UpdaterRole::new(paths.clone());
    let now = role::wall_ms();
    cmux_server_core::role::Role::on_event(
        &mut updater,
        &cmux_server_core::role::HostEvent::Resumed,
    )
    .unwrap();
    let gate = gate::Gate::new(&paths);
    assert!(gate.run(now, gate::Honor::All, |_| ()).is_err(), "a resume holds a plain check");
    assert_eq!(
        gate.run(now, gate::Honor::AllButResume, |inside| inside.skipped()),
        Ok(Some(gate::HoldKind::Resume)),
        "a resume's hold is a resume hold"
    );
}

/// With the flag, every hold but a resume hold still holds the flip: a bind
/// (`hold_then_bind`, a `Bound`) and a new carrier session's connect hold,
/// also when it extends an earlier resume hold.
#[cfg(target_os = "linux")]
#[test]
fn a_bind_or_carrier_connect_hold_with_the_flag_is_busy() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    gate::Gate::new(&paths).hold(T0_MS, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    assert!(
        gate::hold_connects(&paths, T0_MS + 60_000, gate::HoldKind::Connect).unwrap(),
        "the bind goes"
    );
    let end = T0_MS + 60_000 + gate::CONNECT_HOLD.as_millis() as u64;
    let (gated, skipped) = role::flip_in_gate(
        &paths,
        || end - 1_000,
        gate::Honor::AllButResume,
        || Ok(Vec::new()),
        || false,
        no_flip,
    );
    assert!(
        matches!(gated, role::Gated::Held(left) if left == std::time::Duration::from_secs(1)),
        "{gated:?}"
    );
    assert_eq!(skipped, None);

    // A new carrier session (`carrier_busy_from`, the check's look before it stages).
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let now = role::wall_ms();
    gate::Gate::new(&paths).hold(now, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    let id = format!("claimer/{}#1", T0_MS + 7);
    assert!(role::carrier_busy_from(&paths, Ok(vec![id])).is_some());
    let (gated, _) = role::flip_in_gate(
        &paths,
        || now + 1_000,
        gate::Honor::AllButResume,
        || Ok(Vec::new()),
        || false,
        no_flip,
    );
    assert!(matches!(gated, role::Gated::Held(_)), "{gated:?}");

    // A connect hold first, a later resume hold past it: once the connect
    // hold ends, the rest is the resume's and the flag skips it.
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let gate = gate::Gate::new(&paths);
    gate.hold(T0_MS, gate::CONNECT_HOLD, gate::HoldKind::Connect).unwrap();
    gate.hold(T0_MS + 120_000, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    let connect_end = T0_MS + gate::CONNECT_HOLD.as_millis() as u64;
    assert!(gate.run(connect_end - 1, gate::Honor::AllButResume, |_| ()).is_err());
    assert_eq!(
        gate.run(connect_end, gate::Honor::AllButResume, |inside| inside.skipped()),
        Ok(Some(gate::HoldKind::Resume))
    );
    assert!(gate.run(connect_end, gate::Honor::All, |_| ()).is_err());
}

/// With the flag, carrier sessions attached at the check (read live inside
/// the gate) still hold the update.
#[cfg(target_os = "linux")]
#[test]
fn an_attached_carrier_session_with_the_flag_is_busy() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let now = role::wall_ms();
    gate::Gate::new(&paths).hold(now, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    let id = format!("mac/{}#1", T0_MS + 11);
    // Seen by an earlier look (its connect hold went to another root), so
    // this look finds it attached, not new.
    let other = tempfile::tempdir().unwrap();
    role::carrier_busy_from(&Paths::new(other.path()), Ok(vec![id.clone()]));
    let (gated, skipped) = role::flip_in_gate(
        &paths,
        || now + 1_000,
        gate::Honor::AllButResume,
        || Ok(vec![id]),
        || false,
        no_flip,
    );
    match gated {
        role::Gated::Busy(why) => assert!(why.contains("attached"), "{why}"),
        other => panic!("not busy: {other:?}"),
    }
    assert_eq!(skipped, Some(gate::HoldKind::Resume), "the answer names the hold it went past");
}

/// The updater owner's ask: a carrier session that attaches after the gate
/// read the hold, before the flip, is still seen. The look runs under the
/// gate's flock (no other process can take a hold meanwhile), and a new
/// session takes its connect hold there, so the next check is held too.
#[cfg(target_os = "linux")]
#[test]
fn a_carrier_session_attaching_before_the_flip_is_seen_inside_the_gate() {
    use std::os::unix::io::AsRawFd as _;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let now = role::wall_ms();
    gate::Gate::new(&paths).hold(now, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    let lock_path = paths.at(gate::GATE_LOCK);
    let id = format!("claimer/{}#1", T0_MS + 13);
    let (gated, _) = role::flip_in_gate(
        &paths,
        || now + 1_000,
        gate::Honor::AllButResume,
        || {
            let other = fs::OpenOptions::new().write(true).open(&lock_path).unwrap();
            // SAFETY: flock on a descriptor this closure owns.
            let free = unsafe { libc::flock(other.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            assert_eq!(free, -1, "the carrier look ran outside the gate's flock");
            Ok(vec![id])
        },
        || false,
        no_flip,
    );
    assert!(matches!(gated, role::Gated::Busy(_)), "{gated:?}");
    assert!(
        gate::Gate::new(&paths).run(now + 2_000, gate::Honor::AllButResume, |_| ()).is_err(),
        "the new session's connect hold does not hold the next check"
    );
}

/// With the flag, [`OFF_FILE`] still stops the flip, read inside the gate.
#[cfg(target_os = "linux")]
#[test]
fn the_off_file_with_the_flag_stops_the_flip() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    gate::Gate::new(&paths).hold(T0_MS, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    let off = paths.at(OFF_FILE);
    fs::create_dir_all(off.parent().unwrap()).unwrap();
    fs::write(&off, "").unwrap();
    let (gated, _) = role::flip_in_gate(
        &paths,
        || T0_MS + 1_000,
        gate::Honor::AllButResume,
        || Ok(Vec::new()),
        || false,
        no_flip,
    );
    assert!(matches!(gated, role::Gated::Off(_)), "{gated:?}");
}

/// A pause or restore during the carrier look (its query can take 20 s)
/// stops the flip, with the flag too: the look after the query starts a
/// resume hold under the gate's flock, so the next plain check honors it. The
/// hold starts when the stop is seen, not at the run's start: a pause longer
/// than the hold during the query still leaves a whole hold.
#[cfg(target_os = "linux")]
#[test]
fn a_stop_during_the_carrier_look_stops_the_flip() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let seen = T0_MS + 2 * gate::CONNECT_HOLD.as_millis() as u64;
    let reads = std::cell::Cell::new(0);
    let clock = || {
        reads.set(reads.get() + 1);
        if reads.get() == 1 { T0_MS } else { seen }
    };
    let mut flipped = false;
    let (gated, _) = role::flip_in_gate(
        &paths,
        clock,
        gate::Honor::AllButResume,
        || Ok(Vec::new()),
        || true,
        |_| {
            flipped = true;
            Ok::<(), ()>(())
        },
    );
    assert!(matches!(gated, role::Gated::Held(_)), "{gated:?}");
    assert!(!flipped, "flipped across a stop");
    let (gated, _) = role::flip_in_gate(
        &paths,
        || seen + 1_000,
        gate::Honor::All,
        || Ok(Vec::new()),
        || false,
        no_flip,
    );
    assert!(matches!(gated, role::Gated::Held(_)), "the stop's hold did not last: {gated:?}");
}

/// A carrier session the flip's last look finds takes its connect hold from
/// when the look answered, not from the run's start.
#[cfg(target_os = "linux")]
#[test]
fn a_session_found_by_a_slow_carrier_look_holds_from_the_answer() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let seen = T0_MS + 2 * gate::CONNECT_HOLD.as_millis() as u64;
    let reads = std::cell::Cell::new(0);
    let clock = || {
        reads.set(reads.get() + 1);
        if reads.get() == 1 { T0_MS } else { seen }
    };
    let (gated, _) = role::flip_in_gate(
        &paths,
        clock,
        gate::Honor::All,
        || Ok(vec![format!("claimer/{}#1", T0_MS + 17)]),
        || false,
        no_flip,
    );
    assert!(matches!(gated, role::Gated::Busy(_)), "{gated:?}");
    assert!(
        gate::Gate::new(&paths).run(seen + 1_000, gate::Honor::AllButResume, |_| ()).is_err(),
        "the connect hold started before the look answered"
    );
}

/// A gate file from before the hold kinds (no `connect_until_ms`) reads as
/// connect holds only: the flag skips none of it, also once a resume hold
/// extends it.
#[test]
fn an_old_gate_file_is_a_full_hold() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let file = paths.at(gate::GATE_FILE);
    fs::create_dir_all(file.parent().unwrap()).unwrap();
    let until = T0_MS + 60_000;
    fs::write(&file, json!({"held_until_ms": until}).to_string()).unwrap();
    let gate = gate::Gate::new(&paths);
    assert!(gate.run(T0_MS, gate::Honor::AllButResume, |_| ()).is_err());
    gate.hold(T0_MS + 30_000, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    assert!(gate.run(until - 1, gate::Honor::AllButResume, |_| ()).is_err(), "the old hold shrank");
    assert_eq!(
        gate.run(until, gate::Honor::AllButResume, |inside| inside.skipped()),
        Ok(Some(gate::HoldKind::Resume))
    );
}

/// Review P1 of #39049: the watch publishes a look that found a pause in the
/// middle of the updater's read. The read sees the old count and the old
/// look, or the new count and the new look, never the old count with the
/// new look (which reads as a current watch and no new pause).
#[cfg(target_os = "linux")]
#[test]
fn a_pause_published_during_the_read_still_holds() {
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let watch = Arc::new(crate::agent::PauseWatch::new());
    watch.looked(B0, false);
    let handled = AtomicU64::new(watch.pause_seq());
    // The watch's look after a 3-minute pause lands between the read's two fields.
    let publisher = Arc::clone(&watch);
    crate::agent::BETWEEN_READS.with(|hook| {
        *hook.borrow_mut() = Some(Box::new(move || publisher.looked(at(180).0, true)));
    });
    assert!(
        role::hold_if_paused(&paths, &watch, &handled, at(181)),
        "a pause published during the read was missed"
    );
    assert_eq!(gate::Gate::new(&paths).held_left(at(181).1).unwrap(), Some(gate::PAUSE_WAKE_HOLD));
}

/// A spare paused 40 minutes in its pool (its watch's last look at `B0`),
/// then resumed by the Scaler at 2400 s, before the service's watch woke:
/// the record the operator's check reads, and the service's `Resumed` hold
/// (the resume hold `--skip-resume-hold` skips).
#[cfg(target_os = "linux")]
fn resumed_spare() -> (tempfile::TempDir, Paths, crate::agent::PauseWatch) {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let file = paths.at(PAUSE_FILE);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    let service = crate::agent::PauseWatch::new();
    service.persist_to(file);
    service.looked(B0, false);
    gate::Gate::new(&paths).hold(at(2400).1, gate::CONNECT_HOLD, gate::HoldKind::Resume).unwrap();
    (dir, paths, service)
}

/// The refresh's flip step at `now`, its stop look inside the gate after
/// `carrier` with `offset_now`.
#[cfg(target_os = "linux")]
fn refresh_flip(
    paths: &Paths,
    stops: &role::Stops<'_, '_>,
    carrier: impl FnOnce() -> Result<Vec<String>, role::Unread>,
    offset_now: i128,
    now: (i128, u64),
) -> role::Gated<()> {
    let (gated, skipped) = role::flip_in_gate(
        paths,
        || now.1,
        gate::Honor::AllButResume,
        carrier,
        || stops.in_gate(offset_now, now),
        |_| Ok::<(), ()>(()),
    );
    assert_eq!(skipped, Some(gate::HoldKind::Resume), "the flag went past the resume's hold");
    gated
}

/// Review F1 of #39032 at 51f0d38f: the Scaler's refresh
/// (`--skip-resume-hold`) runs right after the resume it made, so the pause
/// watch can still be waking from that resume when the check starts, and
/// count it during the check. That is the wake whose hold the flag skips:
/// neither stops the flip, before the gate or inside it. A plain check at the
/// same point is held by it.
#[cfg(target_os = "linux")]
#[test]
fn the_refresh_own_resume_does_not_stop_its_flip() {
    // Still waking through the whole check, or counted during it.
    for counted_during in [false, true] {
        let (_dir, paths, service) = resumed_spare();
        let check = role::OtherLook::start(&paths, 0);
        let looks = check.looks();
        let stops = role::Stops::new(&looks, gate::Honor::AllButResume, at(2400).0);
        assert!(!stops.before_gate(&paths, 0, at(2401)), "counted_during {counted_during}");
        if counted_during {
            service.looked(at(2402).0, true);
        }
        assert!(!stops.recount(&paths, at(2403)), "counted_during {counted_during}");
        let gated = refresh_flip(&paths, &stops, || Ok(Vec::new()), 0, at(2404));
        assert!(
            matches!(gated, role::Gated::Flipped),
            "counted_during {counted_during}: {gated:?}"
        );

        let plain = role::OtherLook::start(&paths, 0);
        let looks = plain.looks();
        let stops = role::Stops::new(&looks, gate::Honor::All, at(2405).0);
        assert_eq!(
            stops.before_gate(&paths, 0, at(2405)),
            !counted_during,
            "a plain check is held by a wake it found, and not by one counted before it started"
        );
    }
}

/// Review F1 of #39032 at 51f0d38f, the other half: a new pause or restore
/// during the refresh still stops its flip. One found before the gate starts
/// a resume hold the flag would skip, so the check keeps the stop and the
/// gate holds on it; one during the carrier query is seen inside the gate.
#[cfg(target_os = "linux")]
#[test]
fn a_new_stop_during_the_refresh_stops_its_flip() {
    let refresh = |paths: &Paths| {
        let check = role::OtherLook::start(paths, 0);
        assert!(check.looks().start.waking(at(2400).0));
        check
    };

    // A new 3-minute pause after the watch counted the resume, found before the gate.
    let (_dir, paths, service) = resumed_spare();
    let check = refresh(&paths);
    let looks = check.looks();
    let stops = role::Stops::new(&looks, gate::Honor::AllButResume, at(2400).0);
    service.looked(at(2402).0, true);
    service.looked(at(2582).0, true);
    assert!(stops.before_gate(&paths, 0, at(2583)));
    let gated = refresh_flip(&paths, &stops, || Ok(Vec::new()), 0, at(2584));
    assert!(matches!(gated, role::Gated::Held(_)), "a pause before the gate: {gated:?}");

    // The watch counted the resume, then is waking again: stopped once more.
    let (_dir, paths, service) = resumed_spare();
    let check = refresh(&paths);
    let looks = check.looks();
    let stops = role::Stops::new(&looks, gate::Honor::AllButResume, at(2400).0);
    service.looked(at(2402).0, true);
    assert!(!stops.recount(&paths, at(2403)));
    let gated = refresh_flip(&paths, &stops, || Ok(Vec::new()), 0, at(2402 + 60));
    assert!(matches!(gated, role::Gated::Held(_)), "waking from a new pause: {gated:?}");

    // Review F1 on ffbe82dc (#39366): the watch's first look since the check
    // started counts nothing, then a real pause is counted. It is one count
    // past the start and the watch is awake, but the pause came after a later
    // look than the start's, so it is a new stop, not the refresh's own wake.
    let (_dir, paths, service) = resumed_spare();
    let check = refresh(&paths);
    let looks = check.looks();
    let stops = role::Stops::new(&looks, gate::Honor::AllButResume, at(2400).0);
    service.looked(at(2402).0, false);
    service.looked(at(2582).0, true);
    assert!(stops.recount(&paths, at(2583)), "a pause after a look since the start");
    let gated = refresh_flip(&paths, &stops, || Ok(Vec::new()), 0, at(2584));
    assert!(matches!(gated, role::Gated::Held(_)), "a pause after a later look: {gated:?}");

    // A pause during the carrier query, inside the gate.
    let (_dir, paths, service) = resumed_spare();
    let check = refresh(&paths);
    let looks = check.looks();
    let stops = role::Stops::new(&looks, gate::Honor::AllButResume, at(2400).0);
    assert!(!stops.recount(&paths, at(2401)));
    let carrier = || {
        service.looked(at(2402).0, true);
        service.looked(at(2582).0, true);
        Ok(Vec::new())
    };
    let gated = refresh_flip(&paths, &stops, carrier, 0, at(2583));
    assert!(matches!(gated, role::Gated::Held(_)), "a pause during the query: {gated:?}");

    // A restore found before the gate, and one during the carrier query.
    for before in [true, false] {
        let (_dir, paths, _service) = resumed_spare();
        let check = refresh(&paths);
        let looks = check.looks();
        let stops = role::Stops::new(&looks, gate::Honor::AllButResume, at(2400).0);
        let jump = 3_600 * SECOND_NS;
        if before {
            assert!(stops.before_gate(&paths, jump, at(2401)));
        }
        let gated = refresh_flip(&paths, &stops, || Ok(Vec::new()), jump, at(2402));
        assert!(matches!(gated, role::Gated::Held(_)), "a restore, before {before}: {gated:?}");
    }
}

/// The pause record names the look each counted pause came after, written
/// and read back across processes; a record without the field (an older
/// build's) names none, so its counts are never a refresh's own wake.
#[test]
fn the_pause_record_names_the_look_a_pause_came_after() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pauses.json");
    let watch = crate::agent::PauseWatch::new();
    watch.persist_to(path.clone());
    watch.looked(1_000, false);
    watch.looked(9_000, true);
    let read = crate::agent::PauseWatch::load(&path).seen();
    assert_eq!((read.pauses, read.last_look_ns, read.pause_from_ns), (1, 9_000, 1_000));
    watch.found();
    let read = crate::agent::PauseWatch::load(&path).seen();
    assert_eq!(
        read.pause_from_ns,
        i128::from(crate::agent::PAUSE_FROM_NONE),
        "a clock set names no look"
    );

    fs::write(&path, r#"{"last_look_ns": 9000, "pauses": 1}"#).unwrap();
    let old = crate::agent::PauseWatch::load(&path).seen();
    assert_eq!(old.pause_from_ns, i128::from(crate::agent::PAUSE_FROM_NONE));
}

/// The flip's carrier read inside the gate holds the gate's flock, so it is
/// bounded tighter ([`role::CARRIER_READ_IN_GATE`], 3 to 5 s) than the read
/// outside it (20 s). A read past the bound (`timeout`'s 124) is busy: no
/// flip, and no carrier look, so it never reads as no sessions, also past
/// the carrier hold's bound.
#[cfg(target_os = "linux")]
#[test]
fn a_carrier_read_that_times_out_inside_the_gate_is_busy() {
    use std::os::unix::process::ExitStatusExt as _;
    use std::process::ExitStatus;

    let limit = role::CARRIER_READ_IN_GATE;
    assert!((3..=5).contains(&limit.as_secs()), "{limit:?}");
    let timed_out =
        std::process::Command::new("timeout").args(["1", "sleep", "5"]).status().unwrap();
    assert_eq!(role::Unread::of(timed_out, limit), role::Unread::TimedOut(limit));
    assert!(matches!(
        role::Unread::of(ExitStatus::from_raw(1 << 8), limit),
        role::Unread::Failed(_)
    ));

    // The hard deadline: a child that ignores `timeout`'s SIGTERM, and a
    // grandchild that keeps stdout open, are killed with their group at
    // limit + READ_KILL_AFTER, not waited for (review F1 on #39366).
    for script in ["trap '' TERM; sleep 30", "sleep 30 & wait"] {
        let mut cmd = std::process::Command::new("timeout");
        cmd.args(["1", "sh", "-c", script]);
        let started = std::time::Instant::now();
        let read = role::output_within(cmd, std::time::Duration::from_secs(1));
        let took = started.elapsed();
        assert_eq!(
            read,
            Err(role::Unread::TimedOut(std::time::Duration::from_secs(1))),
            "{script}"
        );
        assert!(
            took < std::time::Duration::from_secs(1)
                + role::READ_KILL_AFTER
                + std::time::Duration::from_secs(2),
            "{script}: {took:?}"
        );
    }
    let mut cmd = std::process::Command::new("timeout");
    cmd.args(["2", "echo", "ok"]);
    assert_eq!(role::output_within(cmd, std::time::Duration::from_secs(2)), Ok(b"ok\n".to_vec()));

    for honor in [gate::Honor::All, gate::Honor::AllButResume] {
        let dir = tempfile::tempdir().unwrap();
        let paths = Paths::new(dir.path());
        let (gated, _) = role::flip_in_gate(
            &paths,
            || T0_MS,
            honor,
            || Err(role::Unread::TimedOut(limit)),
            || false,
            no_flip,
        );
        assert!(matches!(gated, role::Gated::Busy(_)), "{honor:?}: {gated:?}");
        assert_eq!(
            gate::Gate::new(&paths).held_left(T0_MS).unwrap(),
            None,
            "a timeout is no new session"
        );
    }
}

#[test]
fn adopt_relinks_a_work_link_the_app_replaced_and_keeps_the_file() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    // Already the store link: nothing changes.
    assert_eq!(relink_work_link(&paths).unwrap(), Relinked::Unchanged);
    let link = paths.at(WORK_CMUX_TUI_LINK);
    // The Mac app's in-place update left a file of its own (cmuxterm-hq#7086).
    fs::remove_file(&link).unwrap();
    fs::write(&link, b"the app's build").unwrap();
    assert!(off_reason(&paths).is_some());
    assert_eq!(relink_work_link(&paths).unwrap(), Relinked::KeptFile);
    assert_eq!(fs::read_link(&link).unwrap(), Path::new(CURRENT_CMUX_TUI));
    assert_eq!(fs::read(paths.at(WORK_CMUX_TUI_KEPT)).unwrap(), b"the app's build");
    assert!(off_reason(&paths).is_none());
    // A link elsewhere is pointed back too.
    fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink("/tmp/elsewhere", &link).unwrap();
    assert_eq!(relink_work_link(&paths).unwrap(), Relinked::Linked);
    assert_eq!(fs::read_link(&link).unwrap(), Path::new(CURRENT_CMUX_TUI));
    // No link at all: made.
    fs::remove_file(&link).unwrap();
    assert_eq!(relink_work_link(&paths).unwrap(), Relinked::Linked);
    assert!(off_reason(&paths).is_none());
    // Restoring after a run that kept no file leaves an earlier `.pre-adopt` alone.
    restore_work_link(&paths, Relinked::Linked);
    assert_eq!(fs::read_link(&link).unwrap(), Path::new(CURRENT_CMUX_TUI));
    assert!(paths.at(WORK_CMUX_TUI_KEPT).exists());
    // After a run that kept one, it goes back.
    fs::remove_file(&link).unwrap();
    fs::write(&link, b"a newer app build").unwrap();
    assert_eq!(relink_work_link(&paths).unwrap(), Relinked::KeptFile);
    restore_work_link(&paths, Relinked::KeptFile);
    assert_eq!(fs::read(&link).unwrap(), b"a newer app build");
}

/// Goal cloud-fix-to-machine (channel published -> first seen on a production
/// machine): the worker looks at the channel again within 20 s of any check,
/// idle or busy, so a channel move reaches an idle machine within about 20 s
/// and a busy one within about 20 s of its turn ending, not a minute. Never
/// sooner than 10 s (a tight loop), and the jitter keeps machines out of step.
#[cfg(target_os = "linux")]
#[test]
fn the_updater_looks_again_within_20_s_idle_or_busy() {
    use std::collections::BTreeSet;
    use std::time::Duration;
    let outcomes = [
        role::Outcome::Busy(vec!["1 carrier session(s) attached".to_owned()]),
        role::Outcome::Current("c".to_owned()),
        role::Outcome::Failed("reading the channel: timeout".to_owned()),
        role::Outcome::Off("off".to_owned()),
    ];
    for outcome in &outcomes {
        for draw in [0, 1, 1_875, 3_750, 3_751, 123_456_789, u64::MAX] {
            let wait = role::next_look(outcome, draw);
            assert!(
                (Duration::from_secs(10)..=Duration::from_secs(20)).contains(&wait),
                "{outcome:?} with draw {draw}: next look in {wait:?}"
            );
        }
    }
    let spread: BTreeSet<_> = (0..64u64).map(|i| role::next_look(&outcomes[1], i * 977)).collect();
    assert!(spread.len() > 8, "the jitter spreads the looks: {spread:?}");
}

/// An idle machine (no turn, no attached carrier session) stops reading the
/// channel for longer than the provider's 300 s idle timeout, so the VM can
/// pause; a busy machine, or a look that read nothing, keeps the 15 s look.
#[cfg(target_os = "linux")]
#[test]
fn an_idle_machine_goes_quiet_past_the_provider_idle_timeout() {
    use std::time::Duration;
    let reads = [
        role::Outcome::Current("c".to_owned()),
        role::Outcome::Older,
        role::Outcome::RolledBackBefore,
        role::Outcome::Failed("reading the channel: timeout".to_owned()),
    ];
    for outcome in &reads {
        for draw in [0, 3_750, u64::MAX] {
            let idle = role::next_look_when(outcome, true, draw);
            assert!(idle > Duration::from_secs(300), "{outcome:?} idle: {idle:?}");
            assert_eq!(role::next_look_when(outcome, false, draw), role::next_look(outcome, draw));
        }
    }
    let busy = role::Outcome::Busy(vec!["1 carrier session(s) attached".to_owned()]);
    let off = role::Outcome::Off("off".to_owned());
    for outcome in [&busy, &off] {
        assert!(!role::read_channel_look(outcome));
        assert_eq!(role::next_look_when(outcome, true, 7), role::next_look(outcome, 7));
    }
}

#[test]
fn parse_response_reads_status_validators_and_body() {
    let raw = b"HTTP/2 200 \r\netag: \"abc\"\r\nLast-Modified: Fri, 13 Nov 2026 15:03:58 GMT\r\n\r\n{\"x\":1}";
    assert_eq!(
        channel::parse_response(raw).unwrap(),
        channel::Answer::Full {
            body: b"{\"x\":1}".to_vec(),
            etag: Some("\"abc\"".to_owned()),
            last_modified: Some("Fri, 13 Nov 2026 15:03:58 GMT".to_owned()),
        }
    );
    assert_eq!(
        channel::parse_response(b"HTTP/1.1 304 Not Modified\r\nETag: \"abc\"\r\n\r\n").unwrap(),
        channel::Answer::NotModified
    );
    // An earlier block (a 1xx, a retried 503) is skipped; the last one answers.
    let retried =
        b"HTTP/1.1 503 Busy\r\n\r\nHTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 304 Not Modified\r\n\r\n";
    assert_eq!(channel::parse_response(retried).unwrap(), channel::Answer::NotModified);
    // No validators: nothing to send back. A value with a control byte is not one.
    let bare = b"HTTP/1.1 200 OK\r\nETag: \"a\x01b\"\r\n\r\n{}";
    assert_eq!(
        channel::parse_response(bare).unwrap(),
        channel::Answer::Full { body: b"{}".to_vec(), etag: None, last_modified: None }
    );
    assert!(channel::parse_response(b"HTTP/1.1 302 Found\r\nLocation: x\r\n\r\n").is_err());
    assert!(channel::parse_response(b"{\"not\": \"a response\"}").is_err());
}

fn full(body: Vec<u8>, etag: &str) -> channel::Answer {
    channel::Answer::Full { body, etag: Some(etag.to_owned()), last_modified: None }
}

#[test]
fn a_304_is_trusted_only_with_a_kept_file_that_verifies_now() {
    let good = envelope(&payload_json(OLD_TUI, OLD_HOOK), "test");
    // No file kept: a 304 is refused, and nothing is sent conditionally.
    let mut cache = channel::Cache::new();
    assert_eq!(cache.validators(), (None, None));
    assert!(cache.take(channel::Answer::NotModified, &keys(), 5_000).is_err());
    // A verified 200 is kept with its validator; a 304 then answers its payload.
    assert_eq!(cache.take(full(good.clone(), "\"v1\""), &keys(), 5_000).unwrap().commit, COMMIT);
    assert_eq!(cache.validators(), (Some("\"v1\"".to_owned()), None));
    assert_eq!(cache.take(channel::Answer::NotModified, &keys(), 5_000).unwrap().commit, COMMIT);
    // The kept file's expiry is checked against now on every 304, and an
    // expired one is dropped, so the next read is unconditional.
    assert!(cache.take(channel::Answer::NotModified, &keys(), 10_000).is_err());
    assert_eq!(cache.validators(), (None, None));
    // A 200 that does not verify is not kept and drops the kept file.
    cache.take(full(good.clone(), "\"v1\""), &keys(), 5_000).unwrap();
    assert!(
        cache
            .take(
                full(envelope(&payload_json(OLD_TUI, OLD_HOOK), "other"), "\"v2\""),
                &keys(),
                5_000
            )
            .is_err()
    );
    assert_eq!(cache.validators(), (None, None));
    assert!(cache.take(channel::Answer::NotModified, &keys(), 5_000).is_err());
    // A 200 with no validator verifies but is not kept: nothing to send back.
    let bare = channel::Answer::Full { body: good, etag: None, last_modified: None };
    cache.take(bare, &keys(), 5_000).unwrap();
    assert_eq!(cache.validators(), (None, None));
}

#[cfg(target_os = "linux")]
/// A local origin for the channel file over plain HTTP: answers a matching
/// If-None-Match with 304 and no body, counting whole files and 304s.
struct Origin {
    url: String,
    file: std::sync::Arc<std::sync::Mutex<(String, Vec<u8>)>>,
    full: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    not_modified: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    body_bytes: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}

#[cfg(target_os = "linux")]
impl Origin {
    fn serve(etag: &str, body: Vec<u8>, always_304: bool) -> Origin {
        use std::io::{Read as _, Write as _};
        use std::sync::atomic::Ordering::SeqCst;
        use std::sync::{Arc, Mutex};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!(
            "http://{}/cmux-tui/channels/cloud-machine.json",
            listener.local_addr().unwrap()
        );
        let origin = Origin {
            url,
            file: Arc::new(Mutex::new((etag.to_owned(), body))),
            full: Arc::default(),
            not_modified: Arc::default(),
            body_bytes: Arc::default(),
        };
        let (file, full, not_modified, body_bytes) = (
            origin.file.clone(),
            origin.full.clone(),
            origin.not_modified.clone(),
            origin.body_bytes.clone(),
        );
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut stream) = stream else { continue };
                let mut request = Vec::new();
                let mut buf = [0u8; 1024];
                while !request.windows(4).any(|w| w == b"\r\n\r\n") {
                    match stream.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => request.extend_from_slice(&buf[..n]),
                    }
                }
                let request = String::from_utf8_lossy(&request).into_owned();
                let sent = request.lines().find_map(|line| {
                    let (key, value) = line.split_once(':')?;
                    key.eq_ignore_ascii_case("if-none-match").then(|| value.trim().to_owned())
                });
                let (etag, body) = file.lock().unwrap().clone();
                let response = if always_304 || sent.as_deref() == Some(etag.as_str()) {
                    not_modified.fetch_add(1, SeqCst);
                    format!(
                        "HTTP/1.1 304 Not Modified\r\nETag: {etag}\r\nConnection: close\r\n\r\n"
                    )
                    .into_bytes()
                } else {
                    full.fetch_add(1, SeqCst);
                    body_bytes.fetch_add(body.len(), SeqCst);
                    let mut response = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\
                         ETag: {etag}\r\nLast-Modified: Fri, 13 Nov 2026 15:03:58 GMT\r\n\
                         Connection: close\r\n\r\n",
                        body.len()
                    )
                    .into_bytes();
                    response.extend_from_slice(&body);
                    response
                };
                let _ = stream.write_all(&response);
            }
        });
        origin
    }

    fn counts(&self) -> (usize, usize) {
        use std::sync::atomic::Ordering::SeqCst;
        (self.full.load(SeqCst), self.not_modified.load(SeqCst))
    }
}

#[cfg(target_os = "linux")]
/// The 15 s poll's origin load: N checks of an unchanged channel read the
/// whole file once, then are answered 304 with no body, and every check
/// still returns the verified payload. A changed channel is read whole again.
#[test]
fn an_unchanged_channel_is_read_whole_once_then_answered_304() {
    use std::sync::atomic::Ordering::SeqCst;
    const POLLS: usize = 20;
    let origin = Origin::serve("\"v1\"", envelope(&payload_json(OLD_TUI, OLD_HOOK), "test"), false);
    let cache = std::sync::Mutex::new(channel::Cache::new());
    for _ in 0..POLLS {
        let payload =
            role::read_channel_from(&cache, &origin.url, "=http", &keys(), 5_000).unwrap();
        assert_eq!(payload.binaries_for(TARGET).unwrap().0.sha256, OLD_TUI);
    }
    let one = origin.body_bytes.load(SeqCst);
    eprintln!(
        "{POLLS} polls of an unchanged channel: (whole files, 304s) = {:?}, body bytes {one}",
        origin.counts()
    );
    assert_eq!(
        origin.counts(),
        (1, POLLS - 1),
        "an unchanged channel was read whole more than once"
    );

    // The channel moves: the next check reads the new file whole and returns it.
    *origin.file.lock().unwrap() =
        ("\"v2\"".to_owned(), envelope(&payload_json(CLAUDE, OLD_HOOK), "test"));
    let payload = role::read_channel_from(&cache, &origin.url, "=http", &keys(), 5_000).unwrap();
    assert_eq!(payload.binaries_for(TARGET).unwrap().0.sha256, CLAUDE);
    assert_eq!(origin.counts(), (2, POLLS - 1));
    let payload = role::read_channel_from(&cache, &origin.url, "=http", &keys(), 5_000).unwrap();
    assert_eq!(payload.binaries_for(TARGET).unwrap().0.sha256, CLAUDE);
    assert_eq!(origin.counts(), (2, POLLS));
}

#[cfg(target_os = "linux")]
/// An origin that answers 304 to a check that kept no file is refused, never
/// taken as "nothing changed".
#[test]
fn a_304_to_an_unconditional_read_is_refused() {
    let origin = Origin::serve("\"v1\"", envelope(&payload_json(OLD_TUI, OLD_HOOK), "test"), true);
    let cache = std::sync::Mutex::new(channel::Cache::new());
    let err = role::read_channel_from(&cache, &origin.url, "=http", &keys(), 5_000).unwrap_err();
    assert!(err.contains("no verified file is kept"), "{err}");
}

/// `realtime - boottime` at the own-flip tests' flip.
#[cfg(target_os = "linux")]
const FLIP_OFFSET_NS: i128 = 1_794_000_000 * SECOND_NS - 86_400 * SECOND_NS;

/// An update's flip at `at_ms` (its last step inside the gate, with no
/// carrier session), the service's restart `restart_after_ms` later and the
/// restarted updater's start hold: true when the start took no hold.
#[cfg(target_os = "linux")]
fn own_flip_then_restart(paths: &Paths, at_ms: u64, restart_after_ms: u64) -> bool {
    let (gated, _) = role::flip_in_gate(
        paths,
        || at_ms,
        gate::Honor::All,
        || Ok(Vec::new()),
        || false,
        |inside| {
            inside.flip_restart_queued(at_ms, FLIP_OFFSET_NS);
            Ok::<(), ()>(())
        },
    );
    assert!(matches!(gated, role::Gated::Flipped), "{gated:?}");
    let gate = gate::Gate::new(paths);
    gate.service_started();
    role::start_hold(paths, at_ms + restart_after_ms, FLIP_OFFSET_NS + SECOND_NS / 10)
}

/// Builds merging less than 5 min apart: the machine that took the first
/// restarts into it and, with no carrier session or bind since, keeps looking
/// at the channel during what was the connect hold. A build the channel
/// shows at any time in those 5 minutes flips at the worker's next look, one
/// poll interval later, not after the hold.
#[cfg(target_os = "linux")]
#[test]
fn an_own_flip_restart_with_no_session_picks_up_a_build_within_one_poll_interval() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let restart = T0_MS + 4_000;
    assert!(own_flip_then_restart(&paths, T0_MS, 4_000), "the own flip's restart took a hold");
    let gate = gate::Gate::new(&paths);
    let poll = role::next_look(&role::Outcome::Current(COMMIT.to_owned()), u64::MAX);
    assert!(poll <= std::time::Duration::from_secs(20), "{poll:?}");
    let poll_ms = poll.as_millis() as u64;
    let hold_ms = gate::CONNECT_HOLD.as_millis() as u64;
    for published in [restart, restart + 30_000, restart + 120_000, restart + hold_ms - poll_ms] {
        // The worker's loop waits out `held_for` before it looks: nothing here.
        let look = published + poll_ms;
        assert_eq!(
            gate.held_left(published).unwrap(),
            None,
            "a hold at {} s",
            (published - restart) / 1000
        );
        let mut flipped = false;
        let (gated, _) = role::flip_in_gate(
            &paths,
            || look,
            gate::Honor::All,
            || Ok(Vec::new()),
            || false,
            |_| {
                flipped = true;
                Ok::<(), ()>(())
            },
        );
        assert!(
            matches!(gated, role::Gated::Flipped) && flipped,
            "a build published {} s after the restart did not flip at the next look: {gated:?}",
            (published - restart) / 1000
        );
    }
}

/// The own flip's restart skips the start hold only until a person's link
/// shows up: a bind (also one queued while the restart was pending) or a new
/// carrier session takes the full connect hold, and no flip goes inside it.
#[cfg(target_os = "linux")]
#[test]
fn an_own_flip_restart_with_a_connect_inside_the_hold_does_not_swap() {
    let hold_ms = gate::CONNECT_HOLD.as_millis() as u64;

    // A bind 60 s after the restart (`hold_then_bind`).
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    assert!(own_flip_then_restart(&paths, T0_MS, 4_000), "the own flip's restart took a hold");
    let gate = gate::Gate::new(&paths);
    assert!(gate.run(T0_MS + 10_000, gate::Honor::All, |_| ()).is_ok(), "no connect yet: it flips");
    let bind = T0_MS + 64_000;
    assert!(gate::hold_connects(&paths, bind, gate::HoldKind::Connect).unwrap(), "the bind goes");
    for look in [bind + 15_000, T0_MS + 4_000 + hold_ms, bind + hold_ms - 1] {
        let (gated, _) = role::flip_in_gate(
            &paths,
            || look,
            gate::Honor::All,
            || Ok(Vec::new()),
            || false,
            no_flip,
        );
        assert!(matches!(gated, role::Gated::Held(_)), "{gated:?}");
    }
    assert_eq!(
        gate.held_left(bind).unwrap(),
        Some(gate::CONNECT_HOLD),
        "the bind's hold is a full one"
    );

    // A bind that came while the flip's restart was pending (it waits for the
    // restarted service, but its hold is on before the restart).
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let gate = gate::Gate::new(&paths);
    let (gated, _) = role::flip_in_gate(
        &paths,
        || T0_MS,
        gate::Honor::All,
        || Ok(Vec::new()),
        || false,
        |inside| {
            inside.flip_restart_queued(T0_MS, FLIP_OFFSET_NS);
            Ok::<(), ()>(())
        },
    );
    assert!(matches!(gated, role::Gated::Flipped), "{gated:?}");
    assert!(!gate::hold_connects(&paths, T0_MS + 1_000, gate::HoldKind::Connect).unwrap());
    gate.service_started();
    role::start_hold(&paths, T0_MS + 4_000, FLIP_OFFSET_NS);
    assert!(gate.run(T0_MS + 20_000, gate::Honor::All, |_| ()).is_err(), "it flipped");

    // A carrier session that attaches after the restart: the flip's look
    // inside the gate finds it, takes the full hold and never flips; nor
    // does a look after it detached.
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let now = role::wall_ms();
    let gate = gate::Gate::new(&paths);
    assert!(own_flip_then_restart(&paths, now, 4_000), "the own flip's restart took a hold");
    let id = format!("own-flip/{}#1", T0_MS + 11);
    let (gated, _) = role::flip_in_gate(
        &paths,
        || now + 30_000,
        gate::Honor::All,
        || Ok(vec![id.clone()]),
        || false,
        no_flip,
    );
    assert!(matches!(gated, role::Gated::Busy(_)), "{gated:?}");
    assert_eq!(gate.held_left(now + 30_000).unwrap(), Some(gate::CONNECT_HOLD), "a full hold");
    let (gated, _) = role::flip_in_gate(
        &paths,
        || now + 45_000,
        gate::Honor::All,
        || Ok(Vec::new()),
        || false,
        no_flip,
    );
    assert!(matches!(gated, role::Gated::Held(_)), "{gated:?}");
}

/// A start that is not the own flip's restart takes the 5 min hold: a cold
/// boot, a start whose mark is older than the restart's bound, from the
/// future, from before a reboot or a snapshot restore, or already taken by
/// an earlier start, and the restart a rollback queued. The own flip's
/// restart, from the same marks, takes none.
#[cfg(target_os = "linux")]
#[test]
fn a_cold_start_keeps_the_five_minute_hold() {
    let flip_dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(flip_dir.path());
    assert!(own_flip_then_restart(&paths, T0_MS, 4_000), "the own flip's restart took a hold");
    assert_eq!(gate::Gate::new(&paths).held_left(T0_MS + 4_000).unwrap(), None);
    // The next start takes it no more: the mark is gone.
    assert!(!role::start_hold(&paths, T0_MS + 9_000, FLIP_OFFSET_NS));
    assert_eq!(gate::Gate::new(&paths).held_left(T0_MS + 9_000).unwrap(), Some(gate::CONNECT_HOLD));

    let cold = |mark: Option<(u64, i128)>, start_ms: u64, offset_ns: i128, what: &str| {
        let dir = tempfile::tempdir().unwrap();
        let paths = Paths::new(dir.path());
        let gate = gate::Gate::new(&paths);
        if let Some((at_ms, at_offset)) = mark {
            assert!(
                gate.run(at_ms, gate::Honor::All, |i| i.flip_restart_queued(at_ms, at_offset))
                    .is_ok()
            );
            gate.service_started();
        }
        assert!(!role::start_hold(&paths, start_ms, offset_ns), "{what}: no start hold");
        assert_eq!(gate.held_left(start_ms).unwrap(), Some(gate::CONNECT_HOLD), "{what}");
        let (gated, _) = role::flip_in_gate(
            &paths,
            || start_ms + 299_000,
            gate::Honor::All,
            || Ok(Vec::new()),
            || false,
            no_flip,
        );
        assert!(matches!(gated, role::Gated::Held(_)), "{what}: {gated:?}");
    };
    let pending_ms = gate::RESTART_PENDING_FOR.as_millis() as u64;
    cold(None, T0_MS, FLIP_OFFSET_NS, "a cold boot");
    cold(
        Some((T0_MS, FLIP_OFFSET_NS)),
        T0_MS + pending_ms + 1,
        FLIP_OFFSET_NS,
        "a mark past the restart's bound",
    );
    cold(Some((T0_MS + 60_000, FLIP_OFFSET_NS)), T0_MS, FLIP_OFFSET_NS, "a mark from the future");
    cold(
        Some((T0_MS, FLIP_OFFSET_NS)),
        T0_MS + 30_000,
        FLIP_OFFSET_NS + 3_600 * SECOND_NS,
        "a reboot since the mark",
    );
    cold(
        Some((T0_MS, FLIP_OFFSET_NS)),
        T0_MS + 30_000,
        FLIP_OFFSET_NS + 5 * SECOND_NS,
        "a snapshot restore since the mark",
    );

    // A rollback's restart leaves no mark.
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let gate = gate::Gate::new(&paths);
    assert!(gate.run(T0_MS, gate::Honor::Nothing, |i| i.restart_queued(T0_MS)).is_ok());
    gate.service_started();
    assert!(!role::start_hold(&paths, T0_MS + 4_000, FLIP_OFFSET_NS), "a rollback's restart");
    assert_eq!(gate.held_left(T0_MS + 4_000).unwrap(), Some(gate::CONNECT_HOLD));
}

/// The step's effects, by hand: the channel it reads, the files it downloads, and
/// what it armed and restarted.
#[cfg(target_os = "linux")]
struct FirstIo {
    read: Box<dyn FnMut() -> Result<Payload, String>>,
    files: Vec<(String, Vec<u8>)>,
    reads: usize,
    armed: Vec<u64>,
    disarmed: usize,
    restarted: Vec<std::path::PathBuf>,
    /// How long arming the guard takes (systemd-run waits on a busy manager).
    arm_for: std::time::Duration,
}

#[cfg(target_os = "linux")]
impl FirstIo {
    fn serving(payload: Payload, files: Vec<(String, Vec<u8>)>) -> FirstIo {
        FirstIo {
            read: Box::new(move || Ok(payload.clone())),
            files,
            reads: 0,
            armed: Vec::new(),
            disarmed: 0,
            restarted: Vec::new(),
            arm_for: std::time::Duration::ZERO,
        }
    }
}

/// The channel build's two files, as [`FirstIo`] serves them.
#[cfg(target_os = "linux")]
fn first_files(tui: &str, hook: &str) -> Vec<(String, Vec<u8>)> {
    vec![(tui.to_owned(), b"new".to_vec()), (hook.to_owned(), b"hok".to_vec())]
}

#[cfg(target_os = "linux")]
impl first_ready::Io for FirstIo {
    fn read_channel(&mut self) -> Result<Payload, String> {
        self.reads += 1;
        (self.read)()
    }
    fn download(&mut self, bin: &Binary, to: &Path) -> Result<(), String> {
        let (_, bytes) =
            self.files.iter().find(|(sha, _)| *sha == bin.sha256).ok_or("no such file")?;
        fs::write(to, bytes).map_err(|e| e.to_string())
    }
    fn arm_guard(&mut self, pending: &Pending) -> Result<(), String> {
        std::thread::sleep(self.arm_for);
        self.armed.push(pending.to);
        Ok(())
    }
    fn disarm_guard(&mut self) {
        self.disarmed += 1;
    }
    fn restart_others(&mut self, old: &Path) {
        self.restarted.push(old.to_owned());
    }
}

/// A machine an image made, the image's build a roll behind the channel
/// (2026-11-13: 7d3458da, 96db467d and 04824385 first reported, each swapped
/// about 5 min later): the step before its first ready flips `current` to the
/// channel's build, so the unit's command (`<current>/bin/cmux host run`), which
/// the process execs before any role starts, is the channel's build. That is the
/// build that binds and sends the first report (ready), and the session host its
/// work link starts.
#[cfg(target_os = "linux")]
#[test]
fn a_machine_made_on_an_old_image_reports_ready_already_on_the_channel_build() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    // The image's store has neither binary of the channel's build: both download.
    let (new_tui, new_hook) = (sha(b"new"), sha(b"hok"));
    let payload: Payload = serde_json::from_value(payload_json(&new_tui, &new_hook)).unwrap();
    let mut io = FirstIo::serving(payload, first_files(&new_tui, &new_hook));
    let deadline = std::time::Instant::now() + first_ready::BOUND;
    let first = first_ready::before_ready(&paths, TARGET, deadline, &mut io);
    assert_eq!(first, first_ready::First::Flipped(COMMIT.to_owned()));
    let current = store::current_generation(&paths).unwrap();
    assert_eq!(current, 2);
    // The unit's command, the session host's link and acpmux: the channel's build.
    for name in ["cmux", "cmux-tui", "acpmux"] {
        assert_eq!(store::linked_package(&paths, current, name).unwrap(), new_tui, "{name}");
    }
    assert_eq!(store::linked_package(&paths, current, "cmux-tui-hook").unwrap(), new_hook);
    // The exec'd process proves it or rolls it back, as after any flip.
    let pending = load_pending(&paths).expect("the update is pending its health check");
    assert_eq!((pending.from, pending.to, pending.cmux_tui.as_str()), (1, 2, new_tui.as_str()));
    assert_eq!(io.armed, vec![2]);
    assert_eq!(io.restarted, vec![role::store_binary(OLD_TUI)]);
    assert!(load_state(&paths).last.unwrap().starts_with("before the first ready: updating"));
    let report = look::report(&paths).unwrap();
    let timing = &report["first_ready"];
    assert_eq!(timing["image_behind"], true);
    assert_eq!(timing["from_version"], OLD_TUI);
    assert_eq!(timing["to_version"], new_tui);
    assert_eq!(timing["channel_commit"], COMMIT);
    assert_eq!(timing["outcome"], "updated");
    assert!(timing["update_ms"].as_u64().unwrap() > 0);
    // The next process reloads the same durable observation before its first report.
    let again = first_ready::before_ready(&paths, TARGET, deadline, &mut io);
    assert!(matches!(again, first_ready::First::NotFirst(_)));
    assert_eq!(&look::report(&paths).unwrap()["first_ready"], timing);
}

/// A new machine restored from the image's memory snapshot (its `cmux host run`
/// goes on from the bake, a session host with it) took the restore's
/// five-minute resume hold, so it bound, reported ready and was linked on the
/// image's build, two days behind (development read-back, 2026-11-25: no
/// update within 180 s of the create). Before its first bind the step flips
/// past that hold at once, inside the gate: the service's restart is queued,
/// and a bind that comes now leaves `bind.json` for the restarted service.
#[cfg(target_os = "linux")]
#[test]
fn a_restored_machine_before_its_first_bind_takes_the_channel_build_past_the_resume_hold() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    // The snapshot's session host runs: the cold-start step would not go.
    let pid = paths.at(crate::config::DAEMON_PID_FILE);
    fs::create_dir_all(pid.parent().unwrap()).unwrap();
    fs::write(&pid, "1\n").unwrap();
    assert!(first_ready::not_first(&paths).is_some());
    // The restore's hold.
    let now = role::wall_ms();
    assert!(gate::hold_connects(&paths, now, gate::HoldKind::Resume).unwrap());
    let (new_tui, new_hook) = (sha(b"new"), sha(b"hok"));
    let payload: Payload = serde_json::from_value(payload_json(&new_tui, &new_hook)).unwrap();
    let mut io = FirstIo::serving(payload, first_files(&new_tui, &new_hook));
    let deadline = std::time::Instant::now() + first_ready::RESTORE_BOUND;
    // The commit section the last look enters is held through the queued restart.
    let order = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
    let first = first_ready::after_restore(
        &paths,
        TARGET,
        deadline,
        &mut io,
        || Ok(Recorded("commit left", order.clone())),
        || order.borrow_mut().push("restart"),
    );
    assert_eq!(first, first_ready::First::Flipped(COMMIT.to_owned()));
    assert_eq!(
        *order.borrow(),
        ["restart", "commit left"],
        "the service restarts onto the channel's build"
    );
    assert_eq!(store::current_generation(&paths).unwrap(), 2);
    assert_eq!(store::linked_package(&paths, 2, "cmux-tui").unwrap(), new_tui);
    assert!(load_pending(&paths).is_some(), "the restarted service proves it or rolls it back");
    assert_eq!(io.armed, vec![2]);
    assert_eq!(io.restarted, vec![role::store_binary(OLD_TUI)]);
    // The first bind waits for the restarted service.
    let gate = gate::Gate::new(&paths);
    assert!(!gate.begin_bind(role::wall_ms()).unwrap(), "a bind went out on the image's build");
    // That service takes no start hold (its own flip), so nothing waits five minutes.
    let started = role::wall_ms();
    assert!(gate.service_started_at(started).unwrap(), "the flip's restart was not pending");
    assert!(role::start_hold(&paths, started, crate::linux::realtime_minus_boottime_ns()));
    // Its observation is saved, as the cold-start step's is.
    let timing = &look::report(&paths).unwrap()["first_ready"];
    assert_eq!(timing["image_behind"], true);
    assert_eq!(timing["from_version"], OLD_TUI);
    assert_eq!(timing["to_version"], new_tui);
    assert_eq!(timing["channel_commit"], COMMIT);
    assert_eq!(timing["outcome"], "updated");
    assert!(timing["update_ms"].as_u64().unwrap() > 0);
}

/// Pushes its name to the shared record when dropped: when a commit section ends.
#[cfg(target_os = "linux")]
struct Recorded(&'static str, std::rc::Rc<std::cell::RefCell<Vec<&'static str>>>);

#[cfg(target_os = "linux")]
impl Drop for Recorded {
    fn drop(&mut self) {
        self.1.borrow_mut().push(self.0);
    }
}

/// A worker stopped during the restore's step (its download) flips and
/// restarts nothing, as the normal flip's last look under the commit section.
#[cfg(target_os = "linux")]
#[test]
fn a_restored_machine_whose_updater_stopped_does_not_flip() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    assert!(gate::hold_connects(&paths, role::wall_ms(), gate::HoldKind::Resume).unwrap());
    let (new_tui, new_hook) = (sha(b"new"), sha(b"hok"));
    let payload: Payload = serde_json::from_value(payload_json(&new_tui, &new_hook)).unwrap();
    let mut io = FirstIo::serving(payload, first_files(&new_tui, &new_hook));
    let deadline = std::time::Instant::now() + first_ready::RESTORE_BOUND;
    let first = first_ready::after_restore(
        &paths,
        TARGET,
        deadline,
        &mut io,
        || Err::<(), _>("the updater stopped".to_owned()),
        || panic!("a stopped worker restarted the service"),
    );
    assert_eq!(first, first_ready::First::OnImage("the updater stopped".to_owned()));
    assert_eq!(store::current_generation(&paths).unwrap(), 1, "a stopped worker flipped");
    assert!(load_pending(&paths).is_none());
    assert_eq!(io.disarmed, 1, "the guard it armed is disarmed");
    assert!(io.restarted.is_empty());
    let first_ready = load_state(&paths).first_ready.unwrap();
    assert_eq!(first_ready.outcome, "on_image");
    assert_eq!(first_ready.reason.as_deref(), Some("stopped"), "the step it stopped at");
}

/// The restore's step holds the gate's flock, which a bind waits on, no longer
/// than [`first_ready::RESTORE_BOUND`]: no flip once only the restarts' reserve
/// is left, whether the download or arming the guard took the time.
#[cfg(target_os = "linux")]
#[test]
fn a_restored_machine_does_not_flip_past_the_bound() {
    use std::time::{Duration, Instant};
    let (new_tui, new_hook) = (sha(b"new"), sha(b"hok"));
    let payload: Payload = serde_json::from_value(payload_json(&new_tui, &new_hook)).unwrap();
    for (arm_for, reserve_left, why) in [
        (Duration::ZERO, Duration::ZERO, "staged past the bound"),
        (Duration::from_millis(400), Duration::from_millis(200), "armed the guard past the bound"),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let paths = image(dir.path());
        let mut io = FirstIo::serving(payload.clone(), first_files(&new_tui, &new_hook));
        io.arm_for = arm_for;
        let deadline = Instant::now() + first_ready::RESTART_RESERVE + reserve_left;
        let first = first_ready::after_restore(
            &paths,
            TARGET,
            deadline,
            &mut io,
            || Ok(()),
            || panic!("restarted past the bound"),
        );
        assert_eq!(first, first_ready::First::OnImage(why.to_owned()));
        assert_eq!(store::current_generation(&paths).unwrap(), 1, "{why}: flipped");
        assert!(load_pending(&paths).is_none(), "{why}");
        assert_eq!(io.disarmed, usize::from(!io.armed.is_empty()), "{why}");
    }
}

/// Every systemctl and systemd-run in the restore's step ends by its deadline
/// (`role::commands_within`): each gets what is left, at most 60 s, never `0`
/// (no timeout at all), and none runs past it.
#[cfg(target_os = "linux")]
#[test]
fn commands_in_the_restore_step_end_by_its_deadline() {
    use std::time::{Duration, Instant};
    let now = Instant::now();
    assert_eq!(role::command_timeout_at(None, now).as_deref(), Some("60.000"));
    let at = |left: Duration| role::command_timeout_at(Some(now + left), now);
    assert_eq!(at(Duration::from_secs(90)).as_deref(), Some("60.000"));
    assert_eq!(at(Duration::from_millis(1500)).as_deref(), Some("1.500"));
    assert_eq!(at(Duration::from_nanos(400)).as_deref(), Some("0.001"));
    assert_eq!(role::command_timeout_at(Some(now), now), None);
    assert_eq!(role::command_timeout_at(Some(now), now + Duration::from_secs(1)), None);
    // Inside `commands_within` past its deadline nothing runs; outside, 60 s.
    assert_eq!(role::commands_within(now, role::command_timeout), None);
    assert_eq!(role::command_timeout().as_deref(), Some("60.000"));
}

/// The step at a restore never runs on a machine a person may be linked to:
/// one bound to Cloud, or one whose bind's connect hold is on.
#[cfg(target_os = "linux")]
#[test]
fn a_restored_machine_after_a_bind_keeps_its_holds() {
    let (new_tui, new_hook) = (sha(b"new"), sha(b"hok"));
    let payload: Payload = serde_json::from_value(payload_json(&new_tui, &new_hook)).unwrap();
    let deadline = std::time::Instant::now() + first_ready::RESTORE_BOUND;

    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let bound = paths.at(crate::cloud::wire::BOUND_FILE);
    fs::create_dir_all(bound.parent().unwrap()).unwrap();
    fs::write(&bound, "{}\n").unwrap();
    let mut io = FirstIo::serving(payload.clone(), first_files(&new_tui, &new_hook));
    let first = first_ready::after_restore(
        &paths,
        TARGET,
        deadline,
        &mut io,
        || Ok(()),
        || panic!("restart"),
    );
    assert!(matches!(first, first_ready::First::NotFirst(_)), "{first:?}");
    assert_eq!(io.reads, 0);

    // A bind just ended (its connect hold is on, `bound.json` not yet seen).
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    assert!(gate::hold_connects(&paths, role::wall_ms(), gate::HoldKind::Connect).unwrap());
    let mut io = FirstIo::serving(payload, first_files(&new_tui, &new_hook));
    let first = first_ready::after_restore(
        &paths,
        TARGET,
        deadline,
        &mut io,
        || Ok(()),
        || panic!("restart"),
    );
    assert!(matches!(first, first_ready::First::OnImage(_)), "{first:?}");
    assert_eq!(store::current_generation(&paths).unwrap(), 1, "it flipped under a bind's hold");
    assert!(load_pending(&paths).is_none());
}

#[cfg(target_os = "linux")]
#[test]
fn first_ready_current_image_reports_no_update() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let payload: Payload = serde_json::from_value(payload_json(OLD_TUI, OLD_HOOK)).unwrap();
    let mut io = FirstIo::serving(payload, Vec::new());
    let deadline = std::time::Instant::now() + first_ready::BOUND;
    assert_eq!(
        first_ready::before_ready(&paths, TARGET, deadline, &mut io),
        first_ready::First::Current(COMMIT.to_owned())
    );
    let report = look::report(&paths).unwrap();
    let timing = &report["first_ready"];
    assert_eq!(timing["image_behind"], false);
    assert_eq!(timing["from_version"], OLD_TUI);
    assert_eq!(timing["to_version"], OLD_TUI);
    assert_eq!(timing["update_ms"], 0);
    assert_eq!(timing["outcome"], "current");
    assert!(load_pending(&paths).is_none());
    assert!(io.restarted.is_empty());
}

#[cfg(target_os = "linux")]
#[test]
fn first_ready_failed_channel_is_unknown_not_current() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let payload: Payload = serde_json::from_value(payload_json(OLD_TUI, OLD_HOOK)).unwrap();
    let mut io = FirstIo::serving(payload, Vec::new());
    io.read = Box::new(|| Err("unavailable".to_owned()));
    let first = first_ready::before_ready(&paths, TARGET, std::time::Instant::now(), &mut io);
    assert!(matches!(first, first_ready::First::OnImage(_)));
    let report = look::report(&paths).unwrap();
    let timing = report.get("first_ready").unwrap();
    assert_eq!(timing["image_behind"], serde_json::Value::Null);
    assert_eq!(timing["update_ms"], serde_json::Value::Null);
    assert_eq!(timing["to_version"], serde_json::Value::Null);
    assert_eq!(timing["outcome"], "on_image");
    assert_eq!(timing["reason"], "channel-read");
}

/// Once the step flipped, nothing flips after the ready on this path: the exec'd
/// process (an update pending) takes no second step and reads no channel, and the
/// updater's first check after the commit finds its build current. A machine
/// already bound to Cloud (it may have reported ready, a claim may hold it), or one
/// whose session host runs, never takes the step: its updater keeps its holds.
#[cfg(target_os = "linux")]
#[test]
fn no_flip_after_ready_on_the_first_ready_path() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let (new_tui, new_hook) = (sha(b"new"), sha(b"hok"));
    let payload: Payload = serde_json::from_value(payload_json(&new_tui, &new_hook)).unwrap();
    let mut io = FirstIo::serving(payload.clone(), first_files(&new_tui, &new_hook));
    let deadline = std::time::Instant::now() + first_ready::BOUND;
    let flipped = first_ready::before_ready(&paths, TARGET, deadline, &mut io);
    assert_eq!(flipped, first_ready::First::Flipped(COMMIT.to_owned()));
    // The exec'd `cmux host run`: the update is pending, no second step.
    let again = first_ready::before_ready(&paths, TARGET, deadline, &mut io);
    assert!(matches!(again, first_ready::First::NotFirst(_)), "{again:?}");
    assert_eq!(io.reads, 1, "the restarted process read the channel again");
    // Its health check commits; the updater's checks after the ready find it current.
    let pending = load_pending(&paths).unwrap();
    clear_pending(&paths);
    let state = State {
        applied_commit: Some(pending.commit),
        applied_committed_at: pending.committed_at,
        ..load_state(&paths)
    };
    assert_eq!(decide(&paths, &state, &payload, TARGET).unwrap(), Decision::Current);

    // A bound machine, and one with a session host from an earlier start: no step.
    for file in [crate::cloud::wire::BOUND_FILE, crate::config::DAEMON_PID_FILE] {
        let dir = tempfile::tempdir().unwrap();
        let paths = image(dir.path());
        let marker = paths.at(file);
        fs::create_dir_all(marker.parent().unwrap()).unwrap();
        fs::write(&marker, "{}").unwrap();
        let mut io = FirstIo::serving(payload.clone(), first_files(&new_tui, &new_hook));
        let first = first_ready::before_ready(&paths, TARGET, deadline, &mut io);
        assert!(matches!(first, first_ready::First::NotFirst(_)), "{file}: {first:?}");
        assert_eq!((io.reads, store::current_generation(&paths).unwrap()), (0, 1), "{file}");
    }
}

/// A channel that never answers (a real read through curl, to an origin that
/// takes the connection and sends nothing): the step gives up at its bound and the
/// machine reports ready on the image's build, with nothing pending, so the normal
/// held updater takes the channel's build later.
#[cfg(target_os = "linux")]
#[test]
fn a_channel_read_failure_still_reports_ready_within_the_bound() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url =
        format!("http://{}/cmux-tui/channels/cloud-machine.json", listener.local_addr().unwrap());
    let connections = Arc::new(AtomicUsize::new(0));
    let seen = connections.clone();
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for stream in listener.incoming().flatten() {
            seen.fetch_add(1, SeqCst);
            held.push(stream);
        }
    });
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let cache = Arc::new(std::sync::Mutex::new(channel::Cache::new()));
    let mut io = FirstIo::serving(
        serde_json::from_value(payload_json(OLD_TUI, OLD_HOOK)).unwrap(),
        Vec::new(),
    );
    io.read = Box::new(move || role::read_channel_from(&cache, &url, "=http", &keys(), 5_000));
    let bound = std::time::Duration::from_secs(3);
    let started = std::time::Instant::now();
    let deadline = started + bound;
    let first =
        role::within(deadline, || first_ready::before_ready(&paths, TARGET, deadline, &mut io));
    let took = started.elapsed();
    eprintln!(
        "an unanswered channel: {first:?} after {} ms (bound {} ms)",
        took.as_millis(),
        bound.as_millis()
    );
    assert!(matches!(first, first_ready::First::OnImage(_)), "{first:?}");
    assert!(connections.load(SeqCst) >= 1, "the step never asked the channel");
    assert!(took < bound + std::time::Duration::from_millis(1_500), "past the bound: {took:?}");
    assert_eq!(store::current_generation(&paths).unwrap(), 1);
    assert!(load_pending(&paths).is_none());
}

/// The added time to ready, from the production channel: the step's own cost on a
/// machine whose image is behind (the channel read, both downloads, their sha256
/// checks and the profile build and flip, into a temporary store), N times, and the
/// read alone (what a machine already current adds). Run with
/// `CMUX_FIRST_READY_RUNS=N cargo test -p cmux-host first_ready_cost -- --ignored --nocapture`.
#[cfg(target_os = "linux")]
#[test]
#[ignore = "reads the production channel and downloads about 200 MB per run"]
fn first_ready_cost_from_the_production_channel() {
    struct Real;
    impl first_ready::Io for Real {
        fn read_channel(&mut self) -> Result<Payload, String> {
            let cache = std::sync::Mutex::new(channel::Cache::new());
            role::read_channel_from(
                &cache,
                channel::CHANNEL_URL,
                "=https",
                &channel::trusted_keys(),
                role::now(),
            )
        }
        fn download(&mut self, bin: &Binary, to: &Path) -> Result<(), String> {
            role::fetch(&bin.url, bin.size, Some(to)).map(drop)
        }
        fn arm_guard(&mut self, _: &Pending) -> Result<(), String> {
            Ok(())
        }
        fn disarm_guard(&mut self) {}
        fn restart_others(&mut self, _: &Path) {}
    }
    let runs: usize =
        std::env::var("CMUX_FIRST_READY_RUNS").ok().and_then(|n| n.parse().ok()).unwrap_or(10);
    let target = channel::local_target().unwrap();
    let pct = |v: &mut Vec<u128>, p: usize| {
        v.sort_unstable();
        v[(v.len() * p).div_ceil(100).saturating_sub(1)]
    };
    let (mut behind, mut current) = (Vec::new(), Vec::new());
    for run in 0..runs {
        let dir = tempfile::tempdir().unwrap();
        let paths = image(dir.path());
        let started = std::time::Instant::now();
        let deadline = started + first_ready::BOUND;
        let first = role::within(deadline, || {
            first_ready::before_ready(&paths, target, deadline, &mut Real)
        });
        let ms = started.elapsed().as_millis();
        assert!(matches!(first, first_ready::First::Flipped(_)), "run {run}: {first:?}");
        behind.push(ms);
        // The same machine again, now current (its update committed): the read alone.
        clear_pending(&paths);
        let started = std::time::Instant::now();
        let first = role::within(deadline, || {
            first_ready::before_ready(&paths, target, deadline, &mut Real)
        });
        current.push(started.elapsed().as_millis());
        assert!(matches!(first, first_ready::First::Current(_)), "run {run} again: {first:?}");
        eprintln!("run {run}: behind {ms} ms, current {} ms", current.last().unwrap());
    }
    eprintln!(
        "first-ready step, {runs} runs: image behind p50 {} ms p90 {} ms; image current p50 {} ms p90 {} ms",
        pct(&mut behind, 50),
        pct(&mut behind, 90),
        pct(&mut current, 50),
        pct(&mut current, 90),
    );
}

/// Leo's item 1 ("no first-boot self-update"): "A spare whose services are restarting is not
/// claimable." An update's flip, inside the gate, sends its `stopping` report before it
/// restarts the services, and a report that fails or never answers still restarts them, within
/// the report's bound (2026-11-15 04:23Z: a warm spare flipped at 04:23:23Z, was claimed 41 s
/// later, and its chat never connected).
#[cfg(target_os = "linux")]
#[test]
fn a_flip_reports_stopping_before_it_restarts_the_services() {
    use std::cell::RefCell;
    use std::time::{Duration, Instant};

    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let steps = RefCell::new(Vec::new());
    let (gated, _) = role::flip_in_gate(
        &paths,
        || T0_MS,
        gate::Honor::All,
        || Ok(Vec::new()),
        || false,
        |inside| {
            steps.borrow_mut().push("flip");
            inside.flip_restart_queued(T0_MS, FLIP_OFFSET_NS);
            role::report_then_restart(
                || {
                    steps.borrow_mut().push("stopping");
                    Ok(())
                },
                || steps.borrow_mut().push("restart"),
            );
            Ok::<(), ()>(())
        },
    );
    assert!(matches!(gated, role::Gated::Flipped), "{gated:?}");
    assert_eq!(*steps.borrow(), ["flip", "stopping", "restart"], "the stopping report goes first");

    // A refused report is logged, and the services restart anyway.
    let restarted = RefCell::new(false);
    role::report_then_restart(|| Err("HTTP 503".to_owned()), || *restarted.borrow_mut() = true);
    assert!(*restarted.borrow(), "a failed stopping report stopped the restart");

    // A report that never answers holds the restart for its bound, no longer.
    let (_hang, hung) = std::sync::mpsc::channel::<()>();
    let started = Instant::now();
    let restarted = RefCell::new(false);
    role::report_then_restart(
        || {
            crate::cloud::role::within(Duration::from_millis(200), move || {
                let _ = hung.recv();
                Ok(())
            })
        },
        || *restarted.borrow_mut() = true,
    );
    assert!(*restarted.borrow(), "a hung stopping report stopped the restart");
    assert!(started.elapsed() < Duration::from_secs(2), "the restart waited past the bound");
    assert_eq!(crate::cloud::role::STOPPING_REPORT_BOUND, Duration::from_secs(2));
}

/// The real [`role::restart_after_flip`] (the restart every flip, `adopt` and rollback run),
/// driven inside the gate as the check's flip runs it: its stopping report goes out first, then
/// the restarts of what runs the old binary. Its two effects are the test's record
/// (`role::after_flip`), so a body that skips the report fails here.
#[cfg(target_os = "linux")]
#[test]
fn restart_after_flip_sends_the_stopping_report_before_the_restart() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let old = role::store_binary(OLD_TUI);
    role::after_flip::CALLS.with(|c| c.borrow_mut().clear());
    let (gated, _) = role::flip_in_gate(
        &paths,
        || T0_MS,
        gate::Honor::All,
        || Ok(Vec::new()),
        || false,
        |inside| {
            inside.flip_restart_queued(T0_MS, FLIP_OFFSET_NS);
            role::restart_after_flip(&paths, &old);
            Ok::<(), ()>(())
        },
    );
    assert!(matches!(gated, role::Gated::Flipped), "{gated:?}");
    let calls = role::after_flip::CALLS.with(|c| c.borrow().clone());
    assert_eq!(
        calls,
        [format!("stopping {}", paths.at("/").display()), format!("restart {}", old.display())],
        "restart_after_flip must report stopping, then restart"
    );
}

/// The app's own pinned build (`cmux host update install`): installed over another
/// build, left alone when the profile already links it, never older than the last build
/// applied here, never one rolled back here.
#[test]
fn a_pinned_build_installs_only_when_new_newer_and_never_rolled_back() {
    let pinned =
        Pinned { sha256: "a".repeat(64), size: 10, commit: "c".repeat(40), committed_at: 2_000 };
    let state = State { applied_committed_at: 1_000, ..State::default() };
    assert_eq!(pinned_decision(&"b".repeat(64), &state, &pinned), None, "another build: update");
    assert_eq!(pinned_decision(&pinned.sha256, &state, &pinned), Some(Decision::Current));
    let newer = State { applied_committed_at: 3_000, ..State::default() };
    assert_eq!(pinned_decision(&"b".repeat(64), &newer, &pinned), Some(Decision::Older));
    let rolled = State { rolled_back: vec![pinned.sha256.clone()], ..State::default() };
    assert_eq!(pinned_decision(&"b".repeat(64), &rolled, &pinned), Some(Decision::RolledBack));
}

/// The plan for a pinned build changes only cmux-tui: the profile keeps its hook.
#[test]
fn a_pinned_build_replaces_only_cmux_tui() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    let pinned =
        Pinned { sha256: "a".repeat(64), size: 10, commit: "c".repeat(40), committed_at: 2_000 };
    let Ok(Decision::Update(plan)) = decide_pinned(&paths, &State::default(), &pinned) else {
        panic!("an update")
    };
    assert_eq!(plan.replacements(), vec![(OLD_TUI.to_owned(), pinned.sha256.clone())]);
    assert_eq!(plan.cmux_tui_hook.sha256, OLD_HOOK);
    assert_eq!((plan.from, plan.to), (1, 2));
    let current = Pinned { sha256: OLD_TUI.to_owned(), ..pinned.clone() };
    assert_eq!(decide_pinned(&paths, &State::default(), &current), Ok(Decision::Current));
    let no_commit = Pinned { commit: "x".into(), ..pinned };
    assert!(decide_pinned(&paths, &State::default(), &no_commit).is_err());
}

/// A Windows or macOS host has no published build: the updater turns off there instead of fetching a
/// Linux binary it cannot run (RFD 0157 D2: the updater had no Windows arm at all).
#[test]
fn target_for_names_only_published_linux_builds() {
    assert_eq!(channel::target_for("linux", "x86_64"), Some("x86_64-unknown-linux-musl"));
    assert_eq!(channel::target_for("linux", "aarch64"), Some("aarch64-unknown-linux-musl"));
    assert_eq!(channel::target_for("windows", "x86_64"), None);
    assert_eq!(channel::target_for("windows", "aarch64"), None);
    assert_eq!(channel::target_for("macos", "aarch64"), None);
    assert_eq!(channel::target_for("linux", "riscv64"), None);
    assert_eq!(
        channel::local_target(),
        channel::target_for(std::env::consts::OS, std::env::consts::ARCH)
    );
}

// Leo (2026-11-29): "we all need to be building out newer paths as they come to just fix
// ourselves continuously." The census counts turns lost to updates (target 0) from this.
#[test]
fn turns_lost_counts_the_sessions_mid_turn_at_the_restart_the_new_acpmux_did_not_keep() {
    let ls = json!({"sessions": [
        {"name": "kept-running", "status": "running"},
        {"name": "kept-ended", "status": "ready"},
        {"name": "kept-asking", "status": "waiting"},
        {"name": "closed", "status": "closed"},
        {"name": "not-adopted", "status": "idle"},
        {"name": "died", "status": "disconnected"},
        {"name": "peer-row", "status": "idle", "peer": "other"},
    ]})
    .to_string();
    let names = |v: &[&str]| v.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
    assert_eq!(turns_lost_in(&ls, &[]), Some(0));
    assert_eq!(
        turns_lost_in(&ls, &names(&["kept-running", "kept-ended", "kept-asking", "closed"])),
        Some(0)
    );
    assert_eq!(turns_lost_in(&ls, &names(&["not-adopted", "died"])), Some(2));
    // Gone from the list, or only a peer's row by that name: lost. A name twice counts once.
    assert_eq!(turns_lost_in(&ls, &names(&["gone", "peer-row", "gone"])), Some(2));
    assert_eq!(turns_lost_in("not json", &names(&["x"])), None);
    assert_eq!(turns_lost_in("{}", &names(&["x"])), None);
}

#[test]
fn a_pending_file_from_before_turns_at_restart_still_reads() {
    let old = json!({"from": 1, "to": 2, "commit": "c", "committed_at": 0, "cmux_tui": "a",
        "cmux_tui_hook": "b", "old_cmux_tui": "o", "started_at": 5});
    let p: Pending = serde_json::from_value(old).unwrap();
    assert_eq!(p.turns_at_restart, None);
    let noted = Pending { turns_at_restart: Some(vec![]), ..p };
    let back: Pending = serde_json::from_str(&serde_json::to_string(&noted).unwrap()).unwrap();
    assert_eq!(back, noted);
}
