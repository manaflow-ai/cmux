#![cfg(unix)]
//! An agent message a paired phone sends on its daemon lane (T45): the daemon's pump hands it to
//! its acpmux chat on a link that names the phone (`_acpmux/phone_lane`), so acpmux applies the
//! phone's own Full access to it, as to the phone's own prompt: on, as the Mac app's; off, under
//! the Web rules (a chat in a mode that does not ask is refused); removed, never. A message from
//! anyone else is handed over on the daemon's own link, as before.

use crate::harness::{Daemon, delivery};
use serde_json::{Value, json};

const PHONE: &str = "4F1C2B7A-90D3-4E65-8C21-A1B2C3D4E5F6";

/// A daemon whose fake acpmux runs chat `b`, in a mode that does not ask, and chat `c`, in
/// one that asks.
fn mac(name: &str) -> Daemon {
    let daemon = Daemon::start_owner_with_acpmux(name);
    let alpha = daemon.workspace("alpha");
    daemon.place_session("b", &alpha.1);
    daemon.place_session("c", &alpha.1);
    daemon.not_asking("b");
    daemon
}

fn state(message: &Value) -> String {
    state_of(message, "acp:b")
}

fn state_of(message: &Value, recipient: &str) -> String {
    delivery(message, recipient)["state"].as_str().unwrap_or_default().to_owned()
}

/// The phone's `agent.message.send` to `b` on its daemon lane, once the pump settled it.
fn from_phone(daemon: &Daemon, body: &str) -> Value {
    from_phone_to(daemon, "acp:b", body)
}

fn from_phone_to(daemon: &Daemon, recipient: &str, body: &str) -> Value {
    let mut lane = daemon.phone_lane(PHONE);
    let reply = lane.mutate("agent.message.send", json!({"recipients": [recipient], "body": body}));
    assert_eq!(reply["ok"], true, "the send was refused: {reply}");
    let id = reply["result"]["value"]["id"].as_str().unwrap().to_owned();
    daemon.wait_for(&id, "the hand-over", |m| state_of(m, recipient) != "queued")
}

/// The prompts the fake acpmux read whose text carries `body`.
fn prompts_with(daemon: &Daemon, body: &str) -> Vec<Value> {
    daemon
        .prompts()
        .into_iter()
        .filter(|prompt| prompt["prompt"][0]["text"].as_str().is_some_and(|t| t.contains(body)))
        .collect()
}

/// Full access on: the message reaches the chat, whatever its mode, as the Mac app's would,
/// on the phone's link.
#[test]
fn full_access_on_delivers_a_phones_message_as_the_mac_app() {
    let daemon = mac("phone-msg-on");
    daemon.phone(PHONE, "on");
    let message = from_phone(&daemon, "from the phone, on");
    assert_eq!(state(&message), "delivered", "{message}");
    let prompts = prompts_with(&daemon, "from the phone, on");
    assert_eq!(prompts.len(), 1, "{prompts:?}");
    assert_eq!(prompts[0]["_lane"], PHONE, "handed over as the daemon's own: {prompts:?}");
    // A phone's lane never carries the Mac's host sender token (the pump presents it on the
    // daemon's own link only).
    assert!(prompts[0]["_meta"]["acpmux"].get("senderToken").is_none(), "{prompts:?}");
}

/// Full access off: the message goes on the phone's link and acpmux's Web rule refuses it in
/// a chat whose mode does not ask; the delivery fails with acpmux's reason. Before T45's fix
/// the pump handed it over on the daemon's own link, where it ran.
#[test]
fn full_access_off_holds_a_phones_message_to_the_web_rules() {
    let daemon = mac("phone-msg-off");
    daemon.phone(PHONE, "off");
    let message = from_phone(&daemon, "from the phone, off");
    assert_eq!(state(&message), "failed", "{message}");
    let error = delivery(&message, "acp:b")["error"].as_str().unwrap_or_default().to_owned();
    assert!(error.contains("remote.mode_not_asking"), "{message}");
    let prompts = prompts_with(&daemon, "from the phone, off");
    assert_eq!(prompts.len(), 1, "{prompts:?}");
    assert_eq!(prompts[0]["_lane"], PHONE, "{prompts:?}");
    assert_eq!(prompts[0]["_refused"], true, "{prompts:?}");
    // A chat that asks takes it: the asking rule, not a refusal of the phone.
    let asking = from_phone_to(&daemon, "acp:c", "from the phone, off, asking");
    assert_eq!(state_of(&asking, "acp:c"), "delivered", "{asking}");
    let prompts = prompts_with(&daemon, "from the phone, off, asking");
    assert_eq!(prompts.len(), 1, "{prompts:?}");
    assert_eq!(prompts[0]["_lane"], PHONE, "{prompts:?}");
    assert!(prompts[0].get("_refused").is_none(), "{prompts:?}");
}

/// A removed phone's message never reaches the chat: acpmux refuses the phone's link, and the
/// daemon does not hand it over on its own link instead. The delivery says so in the phone's
/// words, never naming acpmux or its reason code.
#[test]
fn a_removed_phones_message_never_reaches_the_chat() {
    let daemon = mac("phone-msg-removed");
    daemon.phone(PHONE, "removed");
    let message = from_phone(&daemon, "from a removed phone");
    assert_eq!(state(&message), "failed", "{message}");
    let error = &delivery(&message, "acp:b")["error"];
    assert_eq!(error, &json!("this phone was removed from this Mac"), "{message}");
    assert_eq!(prompts_with(&daemon, "from a removed phone"), Vec::<Value>::new());
}

/// The person's own message (the CLI, no phone) goes on the daemon's own link, as before.
#[test]
fn a_message_from_the_mac_names_no_phone() {
    let daemon = mac("phone-msg-mac");
    let reply = daemon.send(None, json!({"recipients": ["acp:b"], "body": "from the Mac"}));
    assert_eq!(reply["ok"], true, "{reply}");
    let id = reply["result"]["value"]["id"].as_str().unwrap().to_owned();
    let message = daemon.wait_for(&id, "the hand-over", |m| state(m) != "queued");
    assert_eq!(state(&message), "delivered", "{message}");
    let prompts = prompts_with(&daemon, "from the Mac");
    assert_eq!(prompts.len(), 1, "{prompts:?}");
    assert!(prompts[0].get("_lane").is_none(), "{prompts:?}");
}

/// The phone's Full access switched while its message was being handed over (acpmux refuses the
/// prompt on the lane that met the change, `device.full_access_changed`, and ends it): the message
/// is handed over again on a new lane, under the setting as it is now, and delivered. On to off in
/// a chat that asks: the asking rule takes it. Off to on in a chat that does not: the Mac app's
/// rules take it. Before, the delivery failed with acpmux's refusal.
#[test]
fn a_phones_message_is_handed_over_again_after_its_full_access_changed() {
    for (from, to, recipient) in [("on", "off", "acp:c"), ("off", "on", "acp:b")] {
        let daemon = mac(&format!("phone-msg-changed-{from}"));
        daemon.phone(PHONE, from);
        daemon.change_access(PHONE, to);
        let body = format!("from the phone, {from} then {to}");
        let message = from_phone_to(&daemon, recipient, &body);
        assert_eq!(state_of(&message, recipient), "delivered", "{from}->{to}: {message}");
        let prompts = prompts_with(&daemon, &body);
        assert_eq!(prompts.len(), 1, "{from}->{to}: {prompts:?}");
        assert_eq!(prompts[0]["_lane"], PHONE, "{from}->{to}: {prompts:?}");
        assert!(prompts[0].get("_refused").is_none(), "{from}->{to}: {prompts:?}");
    }
}

/// acpmux ends the phone's lane before answering its first line (restarting): it said nothing of
/// the phone, so the message stays queued, goes again on a new lane and is delivered. Before, the
/// delivery failed as a refusal of the phone.
#[test]
fn a_phones_message_is_handed_over_again_after_its_lane_ended_unanswered() {
    let daemon = mac("phone-msg-dropped");
    daemon.phone(PHONE, "on");
    daemon.drop_lanes(PHONE, 1);
    let message = from_phone(&daemon, "from the phone, lane dropped");
    assert_eq!(state(&message), "delivered", "{message}");
    let prompts = prompts_with(&daemon, "from the phone, lane dropped");
    assert_eq!(prompts.len(), 1, "{prompts:?}");
    assert_eq!(prompts[0]["_lane"], PHONE, "{prompts:?}");
}
