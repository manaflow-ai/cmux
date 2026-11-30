//! A team share against the room: provisioning, attestation and kicks.

use super::*;

#[test]
fn a_team_share_is_provisioned_with_a_secretless_invite_url_and_acknowledged_team() {
    let room = FakeRoom::start(&[]);
    let (_fake, _mux, surface, mut owner) = bridged("room-team-share", &room);
    let team = "team_0123456789abcdef0123";
    let reply = owner.request(json!({
        "cmd": "agent-session-share-create",
        "surface": surface,
        "owner_token": OWNER_TOKEN,
        "team_id": team,
        "role": "talk"
    }));
    assert_eq!(reply["ok"], true, "{reply}");
    let share = &reply["data"];
    let id = share["share_id"].as_str().unwrap();
    assert_eq!(share["team_id"], team);
    assert!(share.get("secret").is_none(), "team access must not expose a link secret");
    assert_eq!(share["url"], format!("{}/i/{id}", room.url));
    let (path, bearer, body) = room.request("PUT");
    assert_eq!(path, format!("/v1/chat-shares/{id}"));
    assert_eq!(bearer, OWNER_TOKEN);
    assert_eq!(body["team_id"], team);
}

#[test]
fn a_room_that_ignores_team_access_is_deleted() {
    let room = FakeRoom::start(&[]);
    room.shared.omit_team_ack.store(true, Ordering::SeqCst);
    let (_fake, _mux, surface, mut owner) = bridged("room-no-team-ack", &room);
    let reply = owner.request(json!({"cmd":"agent-session-share-create", "surface":surface,
        "owner_token":OWNER_TOKEN, "team_id":"team_0123456789abcdef0123"}));
    assert_code(&reply, "share.room_refused");
    let (put_path, _, _) = room.request("PUT");
    let (delete_path, bearer, _) = room.request("DELETE");
    assert_eq!(delete_path, put_path);
    assert_eq!(bearer, "host-token-1");
}

#[test]
fn a_team_redeem_carries_the_room_attestation_to_the_daemon() {
    let room = FakeRoom::start(&[]);
    let (_fake, _mux, surface, mut owner) = bridged("room-team-redeem", &room);
    let team = "team_0123456789abcdef0123";
    let reply = owner.request(json!({
        "cmd": "agent-session-share-create",
        "surface": surface,
        "owner_token": OWNER_TOKEN,
        "team_id": team,
        "role": "talk"
    }));
    assert_eq!(reply["ok"], true, "{reply}");
    let share = &reply["data"];
    // Only the authenticated room may attest membership, even on the owner's control socket.
    let forged = owner.request(json!({"cmd":"agent-session-share-redeem", "share_id":share["share_id"],
        "attempt_id":"local", "account":"member@example.com", "name":"Member", "team_id":team, "secret":""}));
    assert_code(&forged, "share.bad_request");
    let (conn, _) = room.host();
    assert_eq!(room.frame(conn)["t"], "guests");
    room.send(json!({"v": 1, "t": "redeem", "request_id": "r1", "attempt_id": "a1",
        "account": "member@example.com", "team_id": team, "name": "Member"}));
    let redeemed = room.frame(conn);
    assert_eq!(redeemed["t"], "redeemed");
    assert_eq!(redeemed["role"], "talk");
    assert!(redeemed.get("error").is_none(), "{redeemed}");
    let row = state(&mut owner);
    assert_eq!(row["uses_left"], 1);
    assert_eq!(row["guests"][0]["via"], "team");
}

#[test]
fn a_kicked_team_guest_cannot_join_again_by_the_team() {
    let room = FakeRoom::start(&[]);
    let (_fake, _mux, surface, mut owner) = bridged("room-team-kick", &room);
    let team = "team_0123456789abcdef0123";
    let reply = owner.request(json!({
        "cmd": "agent-session-share-create",
        "surface": surface,
        "owner_token": OWNER_TOKEN,
        "team_id": team,
        "role": "talk"
    }));
    assert_eq!(reply["ok"], true, "{reply}");
    let share_id = reply["data"]["share_id"].clone();
    let (conn, _) = room.host();
    assert_eq!(room.frame(conn)["t"], "guests");
    room.send(json!({"v": 1, "t": "redeem", "request_id": "r1", "attempt_id": "a1",
        "account": "member@example.com", "team_id": team, "name": "Member"}));
    let redeemed = room.frame(conn);
    assert!(redeemed.get("error").is_none(), "{redeemed}");
    let guest = state(&mut owner)["guests"][0]["guest_id"].clone();
    let kick = json!({"cmd":"agent-session-share-kick", "share_id":share_id, "guest_id":guest});
    assert_eq!(owner.request(kick)["ok"], true);
    assert_eq!(room.next(conn, "kick")["guest_id"], guest);
    // Team membership still holds, but the owner's kick sticks: the next join is refused.
    room.send(json!({"v": 1, "t": "redeem", "request_id": "r2", "attempt_id": "a2",
        "account": "member@example.com", "team_id": team, "name": "Member"}));
    // The kick also sends a `guests` frame; read on to the answer to this redeem.
    let again = room.next(conn, "redeemed");
    assert_eq!(again["request_id"], "r2", "{again}");
    assert_eq!(again["error"], "share.kicked", "{again} {}", state(&mut owner));
}
