//! RFD 0181 B7 end to end, the fork half of its measure ("moves/forks re-deriving setup → 0"):
//! a chat with its namespace manifest on (`ACPMUX_SESSION_MANIFEST=1`) on a real daemon, forked
//! into the same folder with `session/fork`. The moves' live checks (`session_move_manifest_e2e`,
//! `hub_move_manifest_e2e`) cover a move; this covers a fork:
//!
//! - the child inherits its parent's manifest (`session_manifest::for_fork`): `_acpmux/info`
//!   shows the parent's env names for it, which it shows only for a manifest that holds for the
//!   chat's folder;
//! - the child shows the parent's tool settings (`manifestTools`), the same folder's;
//! - the fork's start and the child's first turn re-derive none of the setup: the daemon's
//!   `manifestDerives` (tool listing, Codex ask, folder record) are the same after them as
//!   before the fork, where the parent's first start derived it.
//!
//! A fork into another folder is the other half (step 16): the parent's manifest holds for the
//! parent's folder only, so the child records anew for its own (`for_fork` drops it): its
//! `manifestTools` names the child's folder, never the parent's, the daemon records one folder
//! more, and the parent's own record is unchanged.
//!
//! The ports a session's dev server showed are the last of its setup a fork carries (step 17):
//! a same-folder fork beside its parent's still running server inherits the recorded port and
//! its start finds it held (`manifest-ports`, counted in `manifestPorts.takenAtStart`), so a
//! fork that would collide with the server shows at its start; a fork into another folder
//! carries none. `manifestPorts` shows counts only, never a port number.
//!
//! The working set is carried the same way (step 19): the files in its folder a turn's prefetch
//! attached (`hub/prefetch.rs`) are kept in the manifest, so a same-folder fork shows the same
//! count in `manifestPrefetch` without a prompt naming them again, and a fork into another folder
//! carries none. A count only, never a path; a file outside the folder is never kept.
//!
//! A same-folder fork's first turn attaches that carried set again (step 20), read from the
//! folder, without its prompt naming a file: the daemon's `manifestArrival.attached` grows by
//! the set, once per chat (a later turn attaches nothing more), and the files the turn did not
//! read again count as `rereadsSaved`.
//!
//! Leo, 2026-11-25: "Ok well we can't be letting important rfds like that take breaks unless I
//! put in fleet wide pauses, esp when this is stuff that materially improves the app"
use super::session_move::prompt;
use super::*;

const SWITCH: (&str, &str) = ("ACPMUX_SESSION_MANIFEST", "1");
/// A name the harness profile gives the agent, so the manifest records an env name.
const NAME: &str = "FORK_E2E_NAME";

async fn info(rpc: &mut Rpc, id: &str) -> Value {
    rpc.call("_acpmux/info", json!({"sessionId": id})).await
}

/// Chat `id`'s manifest env names once they name `NAME` (a start keeps them after its launch),
/// waited for up to 20 s.
async fn manifest_with_env(rpc: &mut Rpc, id: &str) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        let names = info(rpc, id).await["manifestEnv"]["names"].clone();
        if names.as_array().is_some_and(|n| n.iter().any(|n| n == NAME)) {
            return names;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "chat {id}'s manifest never recorded {NAME}: {names}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test]
async fn a_same_folder_fork_inherits_the_manifest_and_re_derives_nothing() {
    let own = json!({NAME: "a-plain-value"});
    let daemon = Daemon::with_env("fme", None, own, &[SWITCH], "approve-all").await;
    let folder = daemon.home.join("project");
    std::fs::create_dir(&folder).unwrap();
    let folder = folder.canonicalize().unwrap();

    let mut rpc = Rpc::connect(&daemon.socket).await;
    let made = rpc.call("session/new", json!({"cwd": folder, "mcpServers": []})).await;
    let parent = made["sessionId"].as_str().unwrap().to_owned();
    rpc.call("session/prompt", prompt(&parent, "p-hi", "hi")).await;
    let recorded = manifest_with_env(&mut rpc, &parent).await;
    let tools = info(&mut rpc, &parent).await["manifestTools"].clone();
    assert!(tools.is_object(), "the parent's manifest shows its tool settings: {tools}");
    assert_eq!(tools["folder"], json!(folder), "{tools}");
    // The parent's first start derived its setup: the before number.
    let before = info(&mut rpc, &parent).await["manifestDerives"].clone();
    assert!(before["toolListing"].as_u64() >= Some(1), "the first start derived: {before}");
    assert_eq!(before["folderRecorded"], 1, "the first start recorded the folder: {before}");

    // A fork into the same folder, as the app's Fork Conversation asks it.
    let forked = rpc
        .call("session/fork", json!({"sessionId": parent, "cwd": folder, "mcpServers": []}))
        .await;
    let child = forked["sessionId"].as_str().expect("the fork's id").to_owned();
    assert_ne!(child, parent);

    // The child's first turn, so its agent has started and its start has kept what it would.
    rpc.call("session/prompt", prompt(&child, "c-hi", "hi")).await;
    let child_info = info(&mut rpc, &child).await;
    assert_eq!(child_info["cwd"], folder.to_string_lossy().as_ref(), "{child_info}");
    // It inherited the parent's manifest, held for this folder: the same env names...
    assert_eq!(manifest_with_env(&mut rpc, &child).await, recorded, "the fork kept the manifest");
    // ...and the same tool settings.
    assert_eq!(child_info["manifestTools"], tools, "the fork shows the parent's tool settings");

    // B7's measure for a fork: nothing was derived again over the fork's start and its first
    // turn: no tool listing, no Codex ask, no new folder record.
    let after = info(&mut rpc, &child).await["manifestDerives"].clone();
    assert_eq!(after, before, "the fork re-derived setup (before the fork: {before})");
}

#[tokio::test]
async fn a_fork_into_another_folder_records_anew_and_leaves_the_parent_record() {
    let own = json!({NAME: "a-plain-value"});
    let daemon = Daemon::with_env("fmo", None, own, &[SWITCH], "approve-all").await;
    let make = |name: &str| {
        let dir = daemon.home.join(name);
        std::fs::create_dir(&dir).unwrap();
        dir.canonicalize().unwrap()
    };
    let folder = make("project");
    let other = make("other-checkout");

    let mut rpc = Rpc::connect(&daemon.socket).await;
    let made = rpc.call("session/new", json!({"cwd": folder, "mcpServers": []})).await;
    let parent = made["sessionId"].as_str().unwrap().to_owned();
    rpc.call("session/prompt", prompt(&parent, "p-hi", "hi")).await;
    manifest_with_env(&mut rpc, &parent).await;
    let parent_tools = info(&mut rpc, &parent).await["manifestTools"].clone();
    assert_eq!(parent_tools["folder"], json!(folder), "{parent_tools}");
    let before = info(&mut rpc, &parent).await["manifestDerives"].clone();
    assert_eq!(before["folderRecorded"], 1, "the first start recorded the folder: {before}");

    // A fork into another folder: the parent's record holds for its own folder only.
    let forked = rpc
        .call("session/fork", json!({"sessionId": parent, "cwd": other, "mcpServers": []}))
        .await;
    let child = forked["sessionId"].as_str().expect("the fork's id").to_owned();
    assert_ne!(child, parent);
    rpc.call("session/prompt", prompt(&child, "c-hi", "hi")).await;
    // Its own start records its own env names...
    manifest_with_env(&mut rpc, &child).await;
    let child_info = info(&mut rpc, &child).await;
    assert_eq!(child_info["cwd"], other.to_string_lossy().as_ref(), "{child_info}");
    // ...and tool settings for its own folder, never the parent's.
    let child_tools = child_info["manifestTools"].clone();
    assert_eq!(
        child_tools["folder"],
        json!(other),
        "the child records its own folder: {child_tools}"
    );
    assert_ne!(child_tools["folder"], json!(folder), "the child read the parent's record");

    // The daemon recorded one folder more: the child's, anew.
    let after = info(&mut rpc, &child).await["manifestDerives"].clone();
    assert_eq!(
        after["folderRecorded"].as_u64(),
        before["folderRecorded"].as_u64().map(|n| n + 1),
        "the fork into another folder records it once (before: {before}, after: {after})"
    );
    // The parent's record is unchanged by its child's.
    let parent_after = info(&mut rpc, &parent).await["manifestTools"].clone();
    assert_eq!(parent_after, parent_tools, "the child's record changed the parent's");
}

/// Chat `id`'s `manifestPorts` once it records `n` ports (a preview watch finds the server
/// listening within a few seconds), waited for up to 30 s.
async fn ports_recorded(rpc: &mut Rpc, id: &str, n: u64) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    loop {
        let ports = info(rpc, id).await["manifestPorts"].clone();
        if ports["recorded"].as_u64() == Some(n) {
            return ports;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "chat {id} never recorded {n} ports: {ports}"
        );
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

#[tokio::test]
async fn a_fork_beside_its_parents_dev_server_carries_the_port_and_finds_it_held() {
    let own = json!({NAME: "a-plain-value"});
    let daemon = Daemon::with_env("fmp", None, own, &[SWITCH], "approve-all").await;
    let make = |name: &str| {
        let dir = daemon.home.join(name);
        std::fs::create_dir(&dir).unwrap();
        dir.canonicalize().unwrap()
    };
    let folder = make("project");
    let other = make("other-checkout");
    // The parent's dev server: a loopback listener this test holds for the whole check.
    let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = server.local_addr().unwrap().port();
    let output = daemon.home.join("dev-server.output");

    let mut rpc = Rpc::connect(&daemon.socket).await;
    let made = rpc.call("session/new", json!({"cwd": folder, "mcpServers": []})).await;
    let parent = made["sessionId"].as_str().unwrap().to_owned();
    rpc.call("session/prompt", prompt(&parent, "p-hi", "hi")).await;
    manifest_with_env(&mut rpc, &parent).await;
    let said = format!("dev-server: {} {port}", output.display());
    rpc.call("session/prompt", prompt(&parent, "p-dev", &said)).await;
    // The preview recorded the server's port in the parent's manifest; the read is a count.
    let shown = ports_recorded(&mut rpc, &parent, 1).await;
    assert!(!shown.to_string().contains(&port.to_string()), "no port number shown: {shown}");
    let before = shown["takenAtStart"].as_u64().expect("a count");

    // A fork into the same folder, beside the parent's server, which still runs.
    let forked = rpc
        .call("session/fork", json!({"sessionId": parent, "cwd": folder, "mcpServers": []}))
        .await;
    let child = forked["sessionId"].as_str().expect("the fork's id").to_owned();
    rpc.call("session/prompt", prompt(&child, "c-hi", "hi")).await;
    // It carried the port, and its start found it held by something not its own.
    let carried = ports_recorded(&mut rpc, &child, 1).await;
    assert_eq!(
        carried["takenAtStart"].as_u64(),
        Some(before + 1),
        "the fork's start found the parent's server's port held (before: {before}): {carried}"
    );

    // A fork into another folder carries no port: its manifest is its own, recorded anew.
    let forked = rpc
        .call("session/fork", json!({"sessionId": parent, "cwd": other, "mcpServers": []}))
        .await;
    let away = forked["sessionId"].as_str().expect("the fork's id").to_owned();
    rpc.call("session/prompt", prompt(&away, "a-hi", "hi")).await;
    manifest_with_env(&mut rpc, &away).await;
    let none = info(&mut rpc, &away).await["manifestPorts"].clone();
    assert_eq!(none["recorded"], 0, "a fork into another folder carried a port: {none}");
    assert_eq!(
        none["takenAtStart"].as_u64(),
        Some(before + 1),
        "a start with no port recorded checked one: {none}"
    );
    drop(server);
}

/// Chat `id`'s `manifestPrefetch` once it records `n` files, waited for up to 20 s.
async fn prefetch_recorded(rpc: &mut Rpc, id: &str, n: u64) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        let set = info(rpc, id).await["manifestPrefetch"].clone();
        if set["recorded"].as_u64() == Some(n) {
            return set;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "chat {id} never recorded {n} working-set files: {set}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test]
async fn a_same_folder_fork_carries_the_working_set_and_another_folder_does_not() {
    let own = json!({NAME: "a-plain-value"});
    let daemon = Daemon::with_env("fmw", None, own, &[SWITCH], "approve-all").await;
    let make = |name: &str| {
        let dir = daemon.home.join(name);
        std::fs::create_dir(&dir).unwrap();
        dir.canonicalize().unwrap()
    };
    let folder = make("project");
    let other = make("other-checkout");
    std::fs::write(folder.join("notes.md"), "alpha\nbeta\n").unwrap();
    std::fs::write(folder.join("plan.md"), "one\ntwo\n").unwrap();
    // A file the prompt names outside the chat's folder: never kept in the working set.
    let outside = daemon.home.join("outside.md");
    std::fs::write(&outside, "elsewhere\n").unwrap();

    let mut rpc = Rpc::connect(&daemon.socket).await;
    let made = rpc.call("session/new", json!({"cwd": folder, "mcpServers": []})).await;
    let parent = made["sessionId"].as_str().unwrap().to_owned();
    // The first start records the manifest; a later prompt's cued files are then kept in it.
    rpc.call("session/prompt", prompt(&parent, "p-hi", "hi")).await;
    manifest_with_env(&mut rpc, &parent).await;
    let said = format!("read notes.md, plan.md and {}", outside.display());
    rpc.call("session/prompt", prompt(&parent, "p-read", &said)).await;
    let shown = prefetch_recorded(&mut rpc, &parent, 2).await;
    let text = shown.to_string();
    assert!(!text.contains("notes.md") && !text.contains("plan.md"), "no path shown: {text}");

    // A fork into the same folder carries the working set without a prompt naming the files.
    let forked = rpc
        .call("session/fork", json!({"sessionId": parent, "cwd": folder, "mcpServers": []}))
        .await;
    let child = forked["sessionId"].as_str().expect("the fork's id").to_owned();
    rpc.call("session/prompt", prompt(&child, "c-hi", "hi")).await;
    assert_eq!(prefetch_recorded(&mut rpc, &child, 2).await, shown, "the fork kept the set");

    // A fork into another folder carries none: its manifest is its own.
    let forked = rpc
        .call("session/fork", json!({"sessionId": parent, "cwd": other, "mcpServers": []}))
        .await;
    let away = forked["sessionId"].as_str().expect("the fork's id").to_owned();
    rpc.call("session/prompt", prompt(&away, "a-hi", "hi")).await;
    manifest_with_env(&mut rpc, &away).await;
    let none = info(&mut rpc, &away).await["manifestPrefetch"].clone();
    assert_eq!(none["recorded"], 0, "a fork into another folder carried the working set: {none}");
}

/// The daemon's `manifestArrival` once `field` reaches `n`, waited for up to 20 s.
async fn arrival_at(rpc: &mut Rpc, id: &str, field: &str, n: u64) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        let arrival = info(rpc, id).await["manifestArrival"].clone();
        if arrival[field].as_u64() == Some(n) {
            return arrival;
        }
        assert!(std::time::Instant::now() < deadline, "{field} never reached {n}: {arrival}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test]
async fn a_same_folder_forks_first_turn_attaches_the_carried_set_once() {
    let own = json!({NAME: "a-plain-value"});
    let daemon = Daemon::with_env("fma", None, own, &[SWITCH], "approve-all").await;
    let folder = daemon.home.join("project");
    std::fs::create_dir(&folder).unwrap();
    let folder = folder.canonicalize().unwrap();
    std::fs::write(folder.join("notes.md"), "alpha\nbeta\n").unwrap();
    std::fs::write(folder.join("plan.md"), "one\ntwo\n").unwrap();

    let mut rpc = Rpc::connect(&daemon.socket).await;
    let made = rpc.call("session/new", json!({"cwd": folder, "mcpServers": []})).await;
    let parent = made["sessionId"].as_str().unwrap().to_owned();
    rpc.call("session/prompt", prompt(&parent, "p-hi", "hi")).await;
    manifest_with_env(&mut rpc, &parent).await;
    rpc.call("session/prompt", prompt(&parent, "p-read", "read notes.md and plan.md")).await;
    prefetch_recorded(&mut rpc, &parent, 2).await;
    // The parent's own turns attached the files it named, never a carried set.
    let before = info(&mut rpc, &parent).await["manifestArrival"].clone();
    assert_eq!(before["attached"], 0, "{before}");
    rpc.call("session/prompt", prompt(&parent, "p-again", "hi again")).await;

    let forked = rpc
        .call("session/fork", json!({"sessionId": parent, "cwd": folder, "mcpServers": []}))
        .await;
    let child = forked["sessionId"].as_str().expect("the fork's id").to_owned();
    rpc.call("session/prompt", prompt(&child, "c-hi", "hi")).await;
    let shown = arrival_at(&mut rpc, &child, "attached", 2).await;
    let text = shown.to_string();
    assert!(!text.contains("notes.md") && !text.contains("plan.md"), "no path shown: {text}");
    // The fake agent reads neither file again: both re-reads saved.
    arrival_at(&mut rpc, &child, "rereadsSaved", 2).await;
    // Once per chat: the child's next turn attaches nothing more.
    rpc.call("session/prompt", prompt(&child, "c-again", "hi again")).await;
    let after = info(&mut rpc, &child).await["manifestArrival"].clone();
    assert_eq!(after["attached"], 2, "a later turn attached the set again: {after}");
}
