#![cfg(acpmux_tests_hub)]
//! The owner's phone drives a chat started on this machine in the mode it has, one that does not
//! ask included (`Hub::owner_phone_full_access`, D13 in `web_control.rs`). Its running turn must
//! stop going on the moment the phone is removed or its Full access turned off: Claude Code's
//! PreToolUse gate refuses the turn's next tool, and `hold_policies_again` (which the revoke and
//! the setting run) ends the turn, though no policy holds the chat.

use super::*;
use serde_json::json;

/// A chat started on this machine (not `remote_origin`), in a mode that does not ask.
fn bypass_chat(id: &str) -> SessionMeta {
    serde_json::from_value(json!({"schema": META_SCHEMA, "id": id,
        "name": id, "harness": "fake", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 1,
        "modes": {"currentModeId": "bypassPermissions",
            "availableModes": [{"id": "default", "name": "Default"},
                {"id": "bypassPermissions", "name": "Bypass"}]}}))
    .unwrap()
}

/// `mac-chat`, whose running turn the owner's phone drives, and `helper-chat`, with no turn.
fn fixture() -> (Arc<Hub>, Arc<Session>, String) {
    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    store.save(&bypass_chat("mac-chat")).unwrap();
    store.save(&bypass_chat("helper-chat")).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub.resolve("mac-chat").unwrap();
    let (device, _) = hub.pairing.issue_phone("phone-iphone").unwrap();
    start_turn(&hub, &session, "turn-phone", Control::Web, Some(device.id.clone()));
    (hub, session, device.id)
}

/// A running turn of `control` from `device`, as `run_prompt_joined` starts one.
fn start_turn(
    hub: &Arc<Hub>,
    session: &Session,
    turn_id: &str,
    control: Control,
    device: Option<String>,
) {
    let seq = hub.append(session, "mux", "turn_started", json!({"turnId": turn_id})).seq;
    *session.turn.lock().unwrap() = Some(TurnInfo {
        trigger: false,
        started_at: 1,
        client: "phone".into(),
        prompt_preview: String::new(),
        masked_preview: String::new(),
        turn_id: turn_id.into(),
        prompt_id: format!("prompt-{turn_id}"),
        turn_seq: seq,
        control,
        doing: Default::default(),
        notice: false,
        persons: false,
        accepted: true,
        device: device.filter(|_| control == Control::Web),
    });
}

fn tool_call(session: &Session) -> Value {
    json!({"sessionId": session.id, "options": [],
        "toolCall": {"toolCallId": "t1", "title": "rm -rf build", "kind": "execute"}})
}

fn cancelled_turn(session: &Session) -> Option<String> {
    session.floor.floor_cancelled_turn.lock().unwrap().clone()
}

#[tokio::test]
async fn a_removed_phones_turn_gets_no_more_tools() {
    let (hub, session, phone) = fixture();
    let on = hub.answer_tool_gate(&session, tool_call(&session)).await;
    assert_ne!(on["decision"], "deny", "the phone with Full access drives the chat: {on}");
    assert_eq!(cancelled_turn(&session), None);
    hub.pairing.revoke(&phone).unwrap();
    let off = hub.answer_tool_gate(&session, tool_call(&session)).await;
    assert_eq!(off["decision"], "deny", "{off}");
    let reason = off["reason"].as_str().unwrap_or_default();
    assert!(reason.starts_with("remote.mode_not_asking"), "{off}");
    assert!(reason.contains("Settings > Devices"), "names where the switch is: {off}");
    assert_eq!(cancelled_turn(&session).as_deref(), Some("turn-phone"), "the turn ends too");
}

/// The phone's turn ended, and a helper it started runs on: its tool calls keep the chat's mode
/// (Leo, 2026-11-21, after his phone's prompt to a bypass chat refused every helper's tool call
/// `remote.mode_not_asking`: "i did not mean to pause you. it must be a bug?").
fn end_turn(session: &Session) {
    let turn = session.turn.lock().unwrap().take().expect("a running turn");
    session.floor.mark_last_turn(turn.control == Control::Web, turn.device);
}

#[tokio::test]
async fn the_phones_helpers_keep_the_mode_after_its_turn() {
    let (hub, session, _) = fixture();
    // As the turn's start marks the floor (`run_prompt_joined`).
    session.floor.mark_last_turn(true, session.turn().and_then(|t| t.device));
    end_turn(&session);
    assert!(Hub::web_turn(&session), "the floor still holds between turns");
    let helper = hub.answer_tool_gate(&session, tool_call(&session)).await;
    assert_ne!(helper["decision"], "deny", "the owner's phone's helper runs: {helper}");
    assert_eq!(hub.remote_floor_breach(&session), None);
}

#[tokio::test]
async fn full_access_off_holds_the_phones_helpers_and_names_the_switch() {
    let (hub, session, phone) = fixture();
    end_turn(&session);
    hub.pairing.set_full_access(&phone, false).unwrap();
    let helper = hub.answer_tool_gate(&session, tool_call(&session)).await;
    assert_eq!(helper["decision"], "deny", "{helper}");
    let reason = helper["reason"].as_str().unwrap_or_default();
    assert!(reason.starts_with("remote.mode_not_asking"), "{helper}");
    assert!(reason.contains("Full access is off for this phone"), "{helper}");
    assert!(reason.contains("Settings > Devices"), "{helper}");
}

#[tokio::test]
async fn a_removed_phones_helpers_are_held() {
    let (hub, session, phone) = fixture();
    end_turn(&session);
    hub.pairing.revoke(&phone).unwrap();
    let helper = hub.answer_tool_gate(&session, tool_call(&session)).await;
    assert_eq!(helper["decision"], "deny", "{helper}");
    assert_eq!(hub.remote_floor_breach(&session), Some("remote.mode_not_asking"));
}

#[tokio::test]
async fn another_clients_turn_leaves_no_phone_on_the_floor() {
    let (hub, session, _) = fixture();
    // A Web turn no one device drove (a peer's Web client, two clients' steers).
    session.turn.lock().unwrap().as_mut().unwrap().device = None;
    end_turn(&session);
    assert_eq!(session.floor.last_turn_device(), None);
    assert_eq!(hub.remote_floor_breach(&session), Some("remote.mode_not_asking"));
    // A local turn takes the floor back and with it any phone's mark.
    session.floor.mark_last_turn(false, Some("phone".into()));
    assert_eq!(session.floor.last_turn_device(), None);
    assert!(!Hub::web_turn(&session));
}

/// A steer from the owner's phone into a Local turn makes it the phone's, and the floor
/// keeps that phone after the turn (`check_steer`).
#[tokio::test]
async fn a_phone_steer_keeps_its_device_after_the_turn() {
    let (hub, session, phone) = fixture();
    {
        let mut turn = session.turn.lock().unwrap();
        let t = turn.as_mut().unwrap();
        t.control = Control::Local;
        t.device = None;
    }
    session.floor.mark_last_turn(false, None);
    hub.check_steer(&session, Control::Web, Some(&phone)).expect("the phone steers");
    assert_eq!(session.floor.last_turn_device().as_deref(), Some(phone.as_str()));
    end_turn(&session);
    assert_eq!(hub.remote_floor_breach(&session), None, "the phone's helper runs");
}

#[tokio::test]
async fn full_access_off_ends_the_phones_running_turn_in_a_chat_no_policy_holds() {
    let (hub, session, phone) = fixture();
    assert_eq!(hub.hold_policies_again().await, 0, "no chat is out of its policy");
    assert_eq!(cancelled_turn(&session), None, "the phone still has Full access");
    hub.pairing.set_full_access(&phone, false).unwrap();
    hub.hold_policies_again().await;
    assert_eq!(cancelled_turn(&session).as_deref(), Some("turn-phone"));
    let off = hub.answer_tool_gate(&session, tool_call(&session)).await;
    assert_eq!(off["decision"], "deny", "{off}");
}

/// T45 (Aziz: "remove every single thing that blocks the phone from doing something on the
/// mac"): an agent that started before the remote sandbox holds no turn of the owner's phone with
/// Full access on, as it holds none of the Mac app's; turned off, it holds the phone again, and it
/// holds a Web client with no device either way.
#[tokio::test]
async fn an_unsandboxed_agent_is_not_held_from_the_owners_phone() {
    let (hub, session, phone) = fixture();
    session.floor.unsandboxed.store(true, std::sync::atomic::Ordering::SeqCst);
    assert_eq!(hub.remote_floor_breach(&session), None, "the phone's turn goes on");
    let meta = session.meta();
    let verdict = hub.web_control_verdict(&session, &meta, Control::Web, Some(&phone));
    assert!(verdict.is_ok(), "the phone controls the chat: {verdict:?}");
    let tool = hub.answer_tool_gate(&session, tool_call(&session)).await;
    assert_ne!(tool["decision"], "deny", "{tool}");
    let web = hub.web_control_verdict(&session, &meta, Control::Web, None);
    assert!(web.is_err(), "a Web client with no device is still held");
    hub.pairing.set_full_access(&phone, false).unwrap();
    assert_eq!(hub.remote_floor_breach(&session), Some("remote.unsandboxed_agent"));
    assert!(hub.web_control_verdict(&session, &meta, Control::Web, Some(&phone)).is_err());
}

/// T45: a turn the owner's phone drives is answered as a turn from the Mac app is: the chat's
/// rule that approves a shell command answers its tool call, where a Web turn's goes to the
/// person. Off, the phone's turn is a Web turn again.
#[tokio::test]
async fn the_rules_answer_the_owners_phones_turn_as_they_answer_the_apps() {
    let (hub, session, phone) = fixture();
    // The chat's own ask policy, which the gate holds (`gate_policy`); its mode is left as is.
    session.meta.lock().unwrap().permission_policy = Some("ask".into());
    hub.set_rules(&session, Some(json!({"autoApprove": ["execute"]})));
    assert!(!hub.held_web_turn(&session) && hub.turn_as_local(&session));
    let tool = hub.answer_tool_gate(&session, tool_call(&session)).await;
    assert_eq!(tool["decision"], "allow", "the rule answers the phone's turn: {tool}");
    hub.pairing.set_full_access(&phone, false).unwrap();
    assert!(hub.held_web_turn(&session) && !hub.turn_as_local(&session));
    session.turn.lock().unwrap().as_mut().unwrap().device = None;
    assert!(hub.held_web_turn(&session), "a Web turn no phone drove");
}

/// T45 (review of #75512): a family prompt, a retry or an answer from the phone's turn to a
/// helper runs as a Web turn that carries the phone (`Hub::family_control`), so the helper's turn
/// is answered as the phone's own: as the Mac app's while Full access is on, held again once it
/// is off. Before, it ran as a Local turn with no device, which turning Full access off missed.
#[tokio::test]
async fn the_phones_helper_turn_carries_the_phone_and_full_access_off_holds_it() {
    let (hub, session, phone) = fixture();
    let helper = hub.resolve("helper-chat").unwrap();
    let carried = (Control::Web, Some(phone.clone()));
    assert_eq!(hub.family_control(&session, &helper), carried, "the phone's prompt to a helper");
    assert_eq!(hub.family_control(&helper, &session), carried, "the helper's answer to it");
    let (control, device) = carried;
    start_turn(&hub, &helper, "turn-helper", control, device);
    assert!(hub.turn_as_local(&helper) && !hub.held_web_turn(&helper));
    assert_eq!(hub.family_control(&session, &helper).1.as_deref(), Some(phone.as_str()));
    let on = hub.answer_tool_gate(&helper, tool_call(&helper)).await;
    assert_ne!(on["decision"], "deny", "the helper runs in the chat's mode: {on}");
    hub.pairing.set_full_access(&phone, false).unwrap();
    assert!(hub.held_web_turn(&helper) && !hub.turn_as_local(&helper));
    hub.hold_policies_again().await;
    assert_eq!(cancelled_turn(&helper).as_deref(), Some("turn-helper"), "the helper's turn ends");
    let off = hub.answer_tool_gate(&helper, tool_call(&helper)).await;
    assert_eq!(off["decision"], "deny", "{off}");
}

/// Every other helper keeps its rules: of a Web turn no paired phone drove (the dashboard, the
/// Cloud mobile owner), or two phones drove, a helper runs held with no device; of two Local
/// turns, Local.
#[tokio::test]
async fn a_helper_of_any_other_turn_carries_no_device() {
    let (hub, session, _) = fixture();
    let helper = hub.resolve("helper-chat").unwrap();
    let other = hub.pairing.issue_phone("phone-ipad").unwrap().0.id;
    start_turn(&hub, &helper, "turn-helper", Control::Web, Some(other));
    assert_eq!(hub.family_control(&session, &helper), (Control::Web, None), "two phones");
    *helper.turn.lock().unwrap() = None;
    for device in [None, Some(crate::pairing::CLOUD_MOBILE_OWNER.to_owned())] {
        session.turn.lock().unwrap().as_mut().unwrap().device = device.clone();
        assert_eq!(hub.family_control(&session, &helper), (Control::Web, None), "{device:?}");
    }
    start_turn(&hub, &session, "turn-local", Control::Local, None);
    assert_eq!(hub.family_control(&session, &helper), (Control::Local, None));
}

/// T45: only the phone paired here, on its own credential, with Full access on, is the Mac app
/// (`Hub::owner_phone_as_app`); every other device stays held to the Web's rules, its Full access
/// on or not. A phone another daemon vouches for and the Cloud mobile owner keep their own
/// Full-access path (`owner_phone_full_access`), not the app's.
#[tokio::test]
async fn no_other_device_is_the_owners_phone_as_the_app() {
    use crate::pairing::Role;
    let (hub, _, phone) = fixture();
    assert!(hub.owner_phone_as_app(Some(&phone)) && !hub.held_to_web(Control::Web, Some(&phone)));
    let (machine, _) = hub.pairing.issue("mac-mini", Role::Client).unwrap();
    hub.pairing.set_full_access(&machine.id, true).unwrap();
    let (viewer, _) = hub.pairing.issue("viewer", Role::ReadOnly).unwrap();
    let vouched = hub.pairing.vouch("peer-1", "their-phone", true, 1);
    let cloud = crate::pairing::CLOUD_MOBILE_OWNER.to_owned();
    let (removed, _) = hub.pairing.issue_phone("phone-removed").unwrap();
    hub.pairing.revoke(&removed.id).unwrap();
    let (off, _) = hub.pairing.issue_phone("phone-off").unwrap();
    hub.pairing.set_full_access(&off.id, false).unwrap();
    assert!(hub.owner_phone_full_access(Some(&vouched)), "the vouched phone has Full access");
    let others = [
        ("a client machine with Full access", Some(machine.id)),
        ("a read-only machine", Some(viewer.id)),
        ("a vouched phone with Full access", Some(vouched)),
        ("the Cloud mobile owner", Some(cloud)),
        ("a removed phone", Some(removed.id)),
        ("a phone with Full access off", Some(off.id)),
        ("no device (the dashboard token)", None),
    ];
    for (who, device) in others {
        assert!(!hub.owner_phone_as_app(device.as_deref()), "{who}");
        assert!(hub.held_to_web(Control::Web, device.as_deref()), "{who}");
    }
}

/// Steers from two of the owner's phones into the same Local turn, at once: the turn becomes
/// a Web turn and, as two clients touched it, no one device's (`TurnInfo::device`), in
/// every interleaving. Run many rounds: before the turn's control and its sender changed under
/// one lock, a phone that promoted the turn could write its device after the other's steer
/// cleared it (review of cmux#43251 at 8b9e2f5d, P1-F1).
#[test]
fn concurrent_steers_from_two_phones_leave_no_one_devices_turn() {
    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    // A chat no D13 rule covers, in no declared mode.
    let meta: SessionMeta = serde_json::from_value(json!({"schema": META_SCHEMA, "id": "mixed",
        "name": "mixed", "harness": "fake", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 1}))
    .unwrap();
    store.save(&meta).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub.resolve("mixed").unwrap();
    let (phone, _) = hub.pairing.issue_phone("phone-iphone").unwrap();
    let phone = phone.id;
    let other = hub.pairing.issue_phone("phone-ipad").unwrap().0.id;
    let mut mixed = 0;
    for round in 0..20000 {
        *session.turn.lock().unwrap() = Some(TurnInfo {
            trigger: false,
            started_at: 1,
            client: "local".into(),
            prompt_preview: String::new(),
            masked_preview: String::new(),
            turn_id: format!("turn-{round}"),
            prompt_id: format!("prompt-{round}"),
            turn_seq: 1,
            control: Control::Local,
            doing: Default::default(),
            notice: false,
            persons: false,
            accepted: true,
            device: None,
        });
        let start = std::sync::Barrier::new(2);
        std::thread::scope(|s| {
            let a = s.spawn(|| {
                start.wait();
                hub.check_steer(&session, Control::Web, Some(&phone))
            });
            let b = s.spawn(|| {
                start.wait();
                hub.check_steer(&session, Control::Web, Some(&other))
            });
            a.join().unwrap().expect("the phone steers");
            b.join().unwrap().expect("the other phone steers");
        });
        if session.turn().and_then(|t| t.device).is_some() {
            mixed += 1;
        }
    }
    assert_eq!(mixed, 0, "rounds whose mixed turn kept one phone's device");
}
