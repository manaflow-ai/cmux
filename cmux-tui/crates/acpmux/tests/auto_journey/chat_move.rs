//! `_acpmux/chat_move` (`cmux chat move --on local|cloud|auto`, the agent's `move_chat`), asked
//! of the laptop by the person: the chat moves, and its setting follows.
//!
//! - Cloud: the laptop gives the chat to the machine now, and it is kept there.
//! - Cloud again: nothing to do, and the answer says so.
//! - Local, while the machine has the chat: it comes home, and Auto goes off once it is here.
//!   Asked again on its way, it is set to local already.
//! - Cloud, for a chat kept in the Cloud that still runs on the laptop: it is moved, not
//!   answered as there already.
//! - Asked of the Cloud machine that runs the chat (the agent's own `cmux chat move` there):
//!   Cloud and Auto are a keep toggle, and Local gives it home to the laptop that stands by.
//! - Asked by another chat's agent, or by an agent's shell that names no chat: the chat moves,
//!   as for the person (Leo, 2026-12-05: drop the agent chat-move refusal and the ask).

use cmux_auto_session::consts::RENEW_MS;
use serde_json::{Value, json};

use super::logs::{log_of, log_when, send, until};
use super::steps::{answered, auto_chat};
use acpmux::hub::NewRequest;

use super::world::{Daemon, World, device, vm};

/// Asks `daemon` to move the chat; the request's whole answer.
async fn chat_move(daemon: &Daemon, id: &str, on: &str) -> Value {
    let asked = daemon.request("_acpmux/chat_move", json!({"sessionId": id, "on": on}));
    asked.await.unwrap_or_else(|error| panic!("chat move --on {on}: {error}"))
}

/// `status`, `from` and `to` of a chat move's answer.
fn outcome(answer: &Value) -> (&str, &str, &str) {
    let word = |key: &str| answer[key].as_str().unwrap_or_default();
    (word("status"), word("from"), word("to"))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_move_takes_the_chat_to_the_cloud_now_and_home_when_asked() {
    let _hermetic = &crate::HERMETIC;
    let world = World::new().await;
    let laptop = world.start_laptop();
    let machine = &world.machine;
    let id = auto_chat(&world, &laptop, None).await;
    let session = laptop.hub.resolve(&id).expect("the chat");
    send(&laptop.hub, &session, "p-hello", "hello").await;
    log_when(&laptop.hub, &id, "the laptop's turn", |log| answered(log, "hello")).await;

    // Cloud: the laptop gives the chat now, with no renewal in between, and nobody went away.
    let moved = chat_move(&laptop, &id, "cloud").await;
    assert_eq!(outcome(&moved), ("moving", "auto", "cloud"), "{moved}");
    let row = &moved["autoSession"];
    assert_eq!(row["moving"], "cloud", "answered with the chat on its way: {row}");
    assert_eq!(row["keepInCloud"], true, "{row}");
    world
        .until_view(&id, "the laptop gave the chat to the machine", |view| {
            view.holder == vm() && view.epoch == 2
        })
        .await;
    world.machine_at_rest(&id).await;
    world
        .until_view(&id, "the laptop is listed as standby", |view| view.standby.contains(&device()))
        .await;
    until("the laptop's row says where the chat is", || {
        let row = laptop.row(&id);
        row["here"] == false && row.get("moving").is_none()
    })
    .await;
    assert!(answered(&log_of(&machine.hub, &id), "hello"), "the chat's history came along");

    // Asked again, the chat is where it was asked to be.
    let again = chat_move(&laptop, &id, "cloud").await;
    assert_eq!(outcome(&again), ("already", "cloud", "cloud"), "{again}");
    assert_eq!(world.view(&id).epoch, 2, "nothing moved");

    // Local, while the machine has the chat: it is asked home, and Auto stays on until the
    // chat is here.
    let home = chat_move(&laptop, &id, "local").await;
    assert_eq!(outcome(&home), ("moving", "cloud", "local"), "{home}");
    let row = &home["autoSession"];
    assert_eq!(row["moving"], "local", "{row}");
    assert_eq!(row["here"], false, "{row}");
    let on_its_way = chat_move(&laptop, &id, "local").await;
    assert_eq!(outcome(&on_its_way), ("already", "local", "local"), "{on_its_way}");
    world.pass(RENEW_MS);
    world.until_view(&id, "the chat left the machine", |view| view.holder != vm()).await;
    world.pass(RENEW_MS);
    until("Auto is off for the chat on the laptop", || {
        let row = laptop.row(&id);
        row["auto"] == false && row["mode"] == "local" && row["here"] == true
    })
    .await;
    assert_eq!(laptop.row(&id).get("moving"), None);
    let once_home = chat_move(&laptop, &id, "local").await;
    assert_eq!(outcome(&once_home), ("already", "local", "local"), "{once_home}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_kept_in_the_cloud_that_still_runs_here_is_moved_when_asked() {
    let _hermetic = &crate::HERMETIC;
    let world = World::new().await;
    let laptop = world.start_laptop();
    // Kept in the Cloud from its start, and on the laptop until the laptop goes away.
    let id = auto_chat(&world, &laptop, Some(true)).await;
    until("the laptop's row says the chat is here", || {
        let row = laptop.row(&id);
        row["mode"] == "cloud" && row["here"] == true && row.get("moving").is_none()
    })
    .await;

    let moved = chat_move(&laptop, &id, "cloud").await;
    assert_eq!(outcome(&moved), ("moving", "cloud", "cloud"), "{moved}");
    world
        .until_view(&id, "the laptop gave the chat to the machine", |view| {
            view.holder == vm() && view.epoch == 2
        })
        .await;
    world.machine_at_rest(&id).await;
    until("the laptop's row says where the chat is", || {
        let row = laptop.row(&id);
        row["here"] == false && row.get("moving").is_none()
    })
    .await;
    let there = chat_move(&laptop, &id, "cloud").await;
    assert_eq!(outcome(&there), ("already", "cloud", "cloud"), "{there}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_cloud_machine_moves_a_chat_it_runs_between_cloud_and_auto_and_home() {
    let _hermetic = &crate::HERMETIC;
    let world = World::new().await;
    let laptop = world.start_laptop();
    let machine = &world.machine;
    let id = auto_chat(&world, &laptop, None).await;
    let session = laptop.hub.resolve(&id).expect("the chat");
    send(&laptop.hub, &session, "p-hello", "hello").await;
    log_when(&laptop.hub, &id, "the laptop's turn", |log| answered(log, "hello")).await;
    chat_move(&laptop, &id, "cloud").await;
    world.until_view(&id, "the chat is on the machine", |view| view.holder == vm()).await;
    world.machine_at_rest(&id).await;
    world
        .until_view(&id, "the laptop is listed as standby", |view| view.standby.contains(&device()))
        .await;

    // Cloud -> Auto, asked where the chat runs: it stops being kept in the Cloud.
    let auto = chat_move(machine, &id, "auto").await;
    assert_eq!(outcome(&auto), ("moved", "cloud", "auto"), "{auto}");
    assert!(!world.view(&id).keep_in_cloud, "the store stopped keeping it");
    // Auto -> Cloud: kept there again, and nothing moved.
    let cloud = chat_move(machine, &id, "cloud").await;
    assert_eq!(outcome(&cloud), ("moved", "auto", "cloud"), "{cloud}");
    let view = world.view(&id);
    assert!(view.keep_in_cloud && view.holder == vm() && view.epoch == 2, "{view:?}");

    // Cloud -> Local: the machine gives the chat home to the laptop that stands by, which runs
    // it as an Auto chat; the conversation comes along.
    let home = chat_move(machine, &id, "local").await;
    assert_eq!(outcome(&home), ("moving", "cloud", "local"), "{home}");
    assert_eq!(home["autoSession"]["moving"], "local", "{home}");
    assert!(home["note"].as_str().is_some_and(|note| note.contains("auto")), "{home}");
    world.pass(RENEW_MS);
    world.until_view(&id, "the chat left the machine", |view| view.holder == device()).await;
    world.pass(RENEW_MS);
    until("the laptop runs the chat", || {
        let row = laptop.row(&id);
        row["here"] == true && row["mode"] == "auto" && row.get("moving").is_none()
    })
    .await;
    assert!(answered(&log_of(&laptop.hub, &id), "hello"), "the chat's history came along");
    // And from the laptop, the last step to this Mac only.
    let local = chat_move(&laptop, &id, "local").await;
    assert_eq!(outcome(&local).2, "local", "{local}");
    until("Auto is off for the chat on the laptop", || laptop.row(&id)["auto"] == false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_cloud_machine_does_not_move_a_chat_it_does_not_run() {
    let _hermetic = &crate::HERMETIC;
    let world = World::new().await;
    let laptop = world.start_laptop();
    let id = auto_chat(&world, &laptop, None).await;
    // The laptop holds the chat; the machine has nothing of it to move.
    let asked = world.machine.request("_acpmux/chat_move", json!({"sessionId": id, "on": "local"}));
    assert!(asked.await.is_err(), "a chat the machine does not have");
    assert_eq!(world.view(&id).holder, device());
}

/// Asks `daemon` to move the chat from an agent's shell: proven as the agent of chat `caller`, or
/// with no caller, one that only declares it runs in an agent's environment.
async fn agent_chat_move(daemon: &Daemon, caller: Option<&str>, id: &str, on: &str) -> Value {
    let mut acpmux = json!({"callerProtocol": 1, "callerKind": "agent"});
    if let Some(caller) = caller {
        let token = acpmux::hub::person::caller_token(caller);
        acpmux["callerSession"] = json!({"sessionId": caller, "token": token});
    }
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {},
        "clientInfo": {"name": "acpmux-cli", "version": "test"}, "_meta": {"acpmux": acpmux}});
    let params = json!({"sessionId": id, "on": on, "reason": "agent test"});
    let asked = daemon.request_from(Some(hello), "_acpmux/chat_move", params);
    asked.await.unwrap_or_else(|error| panic!("agent chat move --on {on}: {error}"))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_agent_moves_another_chat_as_the_person_would() {
    let _hermetic = &crate::HERMETIC;
    let world = World::new().await;
    let laptop = world.start_laptop();
    let id = auto_chat(&world, &laptop, None).await;
    // Another chat on the laptop: its agent moves the first one.
    let request = NewRequest { cwd: Some(world.work.clone()), ..NewRequest::default() };
    let other = laptop.hub.new_session(request).await.expect("another chat").id.clone();
    assert_ne!(other, id);

    let moved = agent_chat_move(&laptop, Some(&other), &id, "cloud").await;
    assert_eq!(outcome(&moved), ("moving", "auto", "cloud"), "not refused, not asked: {moved}");
    world
        .until_view(&id, "the laptop gave the chat to the machine", |view| view.holder == vm())
        .await;
    world.machine_at_rest(&id).await;
    until("the laptop's row says where the chat is", || {
        let row = laptop.row(&id);
        row["here"] == false && row.get("moving").is_none()
    })
    .await;

    // An agent's shell that names no chat brings it home, also without asking anyone.
    let home = agent_chat_move(&laptop, None, &id, "local").await;
    assert_eq!(outcome(&home), ("moving", "cloud", "local"), "not asked: {home}");
    world.pass(RENEW_MS);
    world.until_view(&id, "the chat left the machine", |view| view.holder != vm()).await;
    world.pass(RENEW_MS);
    until("Auto is off for the chat on the laptop", || {
        let row = laptop.row(&id);
        row["auto"] == false && row["mode"] == "local" && row["here"] == true
    })
    .await;
}
