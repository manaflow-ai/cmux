use super::*;

const SECRET: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
const T0: u64 = 1_800_000_000_000;

fn minted(role: Role) -> (Store, TicketRecord) {
    let mut s = Store::default();
    let t = s.mint(SECRET, role, "test-instance".into(), 900, None, T0).unwrap();
    (s, t)
}

fn ok(_: Role) -> Result<(), RpcError> {
    Ok(())
}

fn redeem(s: &mut Store, secret: &str, name: &str, now: u64) -> Result<Redeemed, RpcError> {
    s.redeem((secret, "test-instance"), name, &"ab".repeat(32), &format!("dv_{name}"), now, ok)
}

fn reason(e: &RpcError) -> &str {
    e.data.as_ref().and_then(|d| d["reason"].as_str()).unwrap_or_default()
}

#[test]
fn the_store_keeps_only_hashes_of_tickets_and_credentials() {
    let (mut s, _) = minted(Role::Client);
    let r = redeem(&mut s, SECRET, "laptop", T0 + 1).unwrap();
    let text = serde_json::to_string(&s).unwrap();
    assert!(!text.contains(SECRET), "{text}");
    assert!(!text.contains(&r.token), "{text}");
    assert!(text.contains(&crate::sha256::sha256_hex(SECRET.as_bytes())));
}

#[test]
fn a_ticket_redeems_once() {
    let (mut s, t) = minted(Role::Client);
    let r = redeem(&mut s, SECRET, "laptop", T0 + 1).unwrap();
    assert_eq!(r.device.role, Role::Client);
    assert_eq!(r.device.ticket.as_deref(), Some(t.id.as_str()));
    assert_eq!(s.tickets[0].state(T0 + 2), TicketState::Used);
    assert_eq!(s.tickets[0].used_by.as_deref(), Some(r.device.id.as_str()));
    let again = redeem(&mut s, SECRET, "other", T0 + 2).unwrap_err();
    assert_eq!(reason(&again), "ticket_refused");
    assert_eq!(s.devices.len(), 1);
}

#[test]
fn an_expired_revoked_or_unknown_ticket_is_refused_with_one_message() {
    let (mut s, t) = minted(Role::Client);
    let expired = redeem(&mut s, SECRET, "a", T0 + 900_000).unwrap_err();
    let unknown = redeem(&mut s, &"0".repeat(64), "a", T0 + 1).unwrap_err();
    s.revoke(&t.id, T0 + 2).unwrap();
    let revoked = redeem(&mut s, SECRET, "a", T0 + 3).unwrap_err();
    assert_eq!(expired.message, unknown.message);
    assert_eq!(expired.message, revoked.message);
    assert_eq!(reason(&revoked), "ticket_refused");
    assert!(s.devices.is_empty());
}

#[test]
fn the_device_gets_the_role_the_minter_stored() {
    for role in [Role::Daemon, Role::Client, Role::ReadOnly] {
        let (mut s, _) = minted(role);
        assert_eq!(redeem(&mut s, SECRET, "box", T0 + 1).unwrap().device.role, role);
    }
}

#[test]
fn a_refused_redeem_leaves_the_ticket_open() {
    let (mut s, _) = minted(Role::Daemon);
    let e = s
        .redeem((SECRET, "test-instance"), "box", &"ab".repeat(32), "dv_1", T0 + 1, |_| {
            Err(RpcError::invalid_params("no").with_data(serde_json::json!({"reason": "x"})))
        })
        .unwrap_err();
    assert_eq!(reason(&e), "x");
    assert_eq!(s.tickets[0].state(T0 + 1), TicketState::Open);
    assert!(s.devices.is_empty());
    // A bad name and a taken name refuse before anything is consumed, too.
    assert_eq!(reason(&redeem(&mut s, SECRET, "a b/c", T0 + 1).unwrap_err()), "bad_name");
    s.issue("box", Role::Client, &"cd".repeat(32), "dv_x", None, T0).unwrap();
    assert_eq!(reason(&redeem(&mut s, SECRET, "box", T0 + 1).unwrap_err()), "name_taken");
    assert_eq!(s.tickets[0].state(T0 + 1), TicketState::Open);
}

#[test]
fn a_ticket_cannot_cross_acpmux_instances() {
    let (mut s, _) = minted(Role::Client);
    let error = s
        .redeem((SECRET, "other-instance"), "laptop", &"ab".repeat(32), "dv_laptop", T0 + 1, ok)
        .unwrap_err();
    assert_eq!(reason(&error), "ticket_refused");
    assert_eq!(s.tickets[0].state(T0 + 1), TicketState::Open);
}

#[test]
fn a_credential_proves_its_device_until_revoked() {
    let (mut s, _) = minted(Role::ReadOnly);
    let r = redeem(&mut s, SECRET, "tablet", T0 + 1).unwrap();
    assert_eq!(s.device_for(&r.token).map(|d| d.role), Some(Role::ReadOnly));
    assert!(s.device_for("").is_none());
    assert!(s.device_for(&"ff".repeat(32)).is_none());
    // By name, idempotent.
    let first = s.revoke("tablet", T0 + 2).unwrap();
    assert!(matches!(first, store::Revoked::Device(_, false)));
    assert!(s.device_for(&r.token).is_none());
    let again = s.revoke(&r.device.id, T0 + 3).unwrap();
    assert!(matches!(again, store::Revoked::Device(_, true)));
    assert_eq!(reason(&s.revoke("nothing", T0).unwrap_err()), "not_found");
}

#[test]
fn a_live_name_is_issued_once_and_free_again_after_revoking() {
    let mut s = Store::default();
    let first = s.issue("box", Role::Client, &"ab".repeat(32), "dv_1", None, T0).unwrap();
    let again = s.issue("box", Role::Client, &"cd".repeat(32), "dv_2", None, T0).unwrap_err();
    assert_eq!(reason(&again), "name_taken");
    s.revoke(&first.id, T0 + 1).unwrap();
    s.issue("box", Role::Client, &"cd".repeat(32), "dv_2", None, T0 + 2).unwrap();
}

#[test]
fn revoking_a_used_ticket_names_the_machine_it_paired() {
    let (mut s, t) = minted(Role::Client);
    let r = redeem(&mut s, SECRET, "laptop", T0 + 1).unwrap();
    let v = s.revoke(&t.id, T0 + 2).unwrap().to_value(0);
    assert_eq!(v["revoked"]["kind"], "ticket");
    assert_eq!(v["revoked"]["used_by"], r.device.id.as_str());
    // The machine stays paired until it is revoked itself.
    assert!(s.device_for(&r.token).is_some());
}

#[test]
fn a_ticket_lives_one_second_to_a_day() {
    let mut s = Store::default();
    assert!(s.mint(SECRET, Role::Client, "test-instance".into(), 0, None, T0).is_err());
    assert!(
        s.mint(SECRET, Role::Client, "test-instance".into(), MAX_TTL_SECS + 1, None, T0).is_err()
    );
    let t = s.mint(SECRET, Role::Client, "test-instance".into(), MAX_TTL_SECS, None, T0).unwrap();
    assert_eq!(t.expires_ms, T0 + MAX_TTL_SECS * 1000);
}

#[test]
fn spent_tickets_older_than_a_day_are_dropped_and_open_ones_kept() {
    let (mut s, _) = minted(Role::Client);
    redeem(&mut s, SECRET, "a", T0 + 1).unwrap();
    let later = T0 + 2 * MAX_TTL_SECS * 1000;
    s.mint(&"11".repeat(32), Role::Client, "test-instance".into(), 60, None, later).unwrap();
    assert_eq!(s.tickets.len(), 1, "the spent ticket stays only a day");
    assert_eq!(s.devices.len(), 1, "the device it made stays");
}

#[test]
fn a_ticket_round_trips_and_damage_is_refused() {
    let t = Ticket {
        url: "wss://box.example/acp".into(),
        minter: "box".into(),
        role: Role::ReadOnly,
        expires_ms: T0,
        secret: SECRET.into(),
    };
    let text = t.encode();
    assert!(text.starts_with(TICKET_PREFIX));
    assert!(text.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b)), "{text}");
    assert_eq!(Ticket::decode(&text).unwrap(), t);
    assert_eq!(Ticket::decode(&format!("  '{text}'\n")).unwrap(), t);
    assert!(Ticket::decode(&text[1..]).is_err());
    assert!(Ticket::decode(&format!("{text}!")).is_err());
    assert!(Ticket::decode(&format!("{TICKET_PREFIX}e30")).is_err());
    let short = Ticket { secret: "abc".into(), ..t };
    assert!(Ticket::decode(&short.encode()).is_err());
}

#[test]
fn only_tls_or_loopback_carries_a_ticket() {
    for url in ["wss://box.example", "ws://127.0.0.1:47811", "ws://localhost:1", "ws://[::1]:2"] {
        assert!(transport_ok(url), "{url}");
    }
    for url in ["ws://10.0.0.5:47811", "ws://box.example", "http://127.0.0.1:1", "ssh://box"] {
        assert!(!transport_ok(url), "{url}");
    }
    assert!(source_ok("127.0.0.1:5".parse().unwrap()));
    assert!(source_ok("[::ffff:127.0.0.1]:5".parse().unwrap()));
    assert!(!source_ok("100.64.0.9:5".parse().unwrap()));
}

#[test]
fn the_read_only_gate_allows_reads_and_nothing_else() {
    use crate::rpc::method::*;
    for m in [
        INITIALIZE,
        SESSION_LIST,
        MUX_SESSIONS,
        MUX_WATCH,
        MUX_ATTACH,
        MUX_EVENTS,
        MUX_HISTORY,
        MUX_SESSION_SEARCH,
        MUX_RESOLVE,
        SESSION_SIGNATURE,
        MUX_HERE,
        MUX_SYNC_PULL,
    ] {
        assert!(read_only_allows(m, &serde_json::Value::Null), "{m}");
    }
    for m in [
        SESSION_NEW,
        SESSION_PROMPT,
        SESSION_CANCEL,
        SESSION_FORK,
        SESSION_SET_MODE,
        MUX_PERMISSION_RESPOND,
        MUX_SET_POLICY,
        MUX_KILL,
        MUX_RENAME,
        MUX_TAG,
        MUX_VIEW,
        MUX_HERE_BEAT,
        MUX_SYNC_PUSH,
        MUX_MARK_UNREAD,
        MUX_MARK_READ,
        MUX_PIN,
        MUX_DRAFT_SET,
        MUX_MAIL_SEND,
        MUX_PROCESS_KILL,
        MUX_STATUS,
        MUX_PAIR_LIST,
        MUX_PAIR_TICKET_NEW,
        "_acpmux/peer_add",
        "_acpmux/a_method_added_later",
    ] {
        assert!(!read_only_allows(m, &serde_json::Value::Null), "{m}");
    }
    for (params, allowed) in [
        (serde_json::json!({"turnId": "turn", "index": 0}), true),
        (serde_json::json!({"sinceSeq": 1, "look": false}), true),
        (serde_json::json!({"look": true}), false),
        (serde_json::json!({"built": "rust"}), false),
    ] {
        assert_eq!(read_only_allows(MUX_TURN_FRAMES, &params), allowed);
    }
    let scrubbed =
        read_only_scrub(MUX_ATTACH, serde_json::json!({"session": "x", "visible": true}));
    assert_eq!(scrubbed["visible"], false);
}

#[test]
fn the_daemon_saves_the_store_owner_only_and_reloads_it() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-pair");
    let path = dir.path().join("pairing.json");
    let p = Pairing::default();
    p.persist_at(path.clone());
    let (ticket, _) = p
        .mint(
            Role::Client,
            60,
            Some("laptop".into()),
            "ws://127.0.0.1:1".into(),
            "b".into(),
            "test-instance".into(),
        )
        .unwrap();
    let r = p.redeem(&ticket.secret, "laptop", "test-instance", |_| Ok(())).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
    let again = Pairing::default();
    again.persist_at(path);
    assert_eq!(again.device_for(&r.token).map(|d| d.role), Some(Role::Client));
    assert!(!again.ticket_open(&ticket.secret, "test-instance"));
}

#[tokio::test]
async fn revoking_a_device_wakes_its_connections() {
    let p = Arc::new(Pairing::default());
    let (device, _) = p.issue("laptop", Role::Client).unwrap();
    let guard = p.opened(&device.id);
    let ended = tokio::spawn(p.ended(&device.id, false));
    tokio::task::yield_now().await;
    assert!(!ended.is_finished());
    let v = p.revoke("laptop").unwrap();
    assert_eq!(v["closed_connections"], 1);
    tokio::time::timeout(std::time::Duration::from_secs(5), ended).await.unwrap().unwrap();
    // A connection that subscribes after the revocation ends at once.
    tokio::time::timeout(std::time::Duration::from_secs(5), p.ended(&device.id, false))
        .await
        .unwrap();
    drop(guard);
    assert_eq!(p.list()["devices"][0]["connections"], 0);
}

/// A phone's connection is served by its Full-access setting when it opens
/// (`server/pairing.rs` `origin_of`): a change either way ends it, so it connects again served by
/// the new one. A client machine's setting changes how nothing is served, so its connection stays.
#[tokio::test]
async fn changing_a_phones_full_access_ends_its_connections() {
    let wait = std::time::Duration::from_secs(5);
    let p = Arc::new(Pairing::default());
    let (phone, _) = p.issue_phone("iphone").unwrap();
    let (laptop, _) = p.issue("laptop", Role::Client).unwrap();
    let as_app = tokio::spawn(p.ended(&phone.id, true));
    let machine = tokio::spawn(p.ended(&laptop.id, false));
    tokio::task::yield_now().await;
    assert!(!as_app.is_finished(), "on by default: served as the app's pane");
    p.set_full_access(&phone.id, false).unwrap();
    tokio::time::timeout(wait, as_app).await.unwrap().unwrap();
    let as_web = tokio::spawn(p.ended(&phone.id, false));
    tokio::task::yield_now().await;
    assert!(!as_web.is_finished(), "off: served as the Web");
    p.set_full_access(&phone.id, true).unwrap();
    tokio::time::timeout(wait, as_web).await.unwrap().unwrap();
    p.set_full_access(&laptop.id, true).unwrap();
    tokio::task::yield_now().await;
    assert!(!machine.is_finished(), "a client machine's connection stays");
    p.revoke(&laptop.id).unwrap();
    tokio::time::timeout(wait, machine).await.unwrap().unwrap();
}

#[test]
fn full_access_is_off_by_default_for_a_client_and_only_a_live_client_has_it() {
    let (mut s, _) = minted(Role::Client);
    let laptop = redeem(&mut s, SECRET, "laptop", T0 + 1).unwrap().device;
    assert!(laptop.full_access.is_none() && !laptop.grants_full_access());
    // A record saved before the setting existed reads as off.
    let old: Device = serde_json::from_value(serde_json::json!({
        "id": "dv_old", "name": "old", "role": "client", "tokenHash": "00", "createdMs": T0,
    }))
    .unwrap();
    assert!(!old.grants_full_access());
    assert!(s.set_full_access("laptop", true).unwrap().grants_full_access());
    assert!(s.devices[0].grants_full_access());
    // Off is the person's choice, saved as such.
    assert!(s.set_full_access(&laptop.id, false).is_ok());
    assert!(serde_json::to_string(&s).unwrap().contains(r#""fullAccess":false"#));
    // A revoked machine has no setting, and none can be turned on for it.
    s.set_full_access(&laptop.id, true).unwrap();
    s.revoke(&laptop.id, T0 + 2).unwrap();
    assert!(!s.devices[0].grants_full_access());
    assert_eq!(reason(&s.set_full_access(&laptop.id, true).unwrap_err()), "not_found");
}

#[test]
fn a_phone_is_on_by_default_and_the_persons_off_sticks() {
    let mut s = Store::default();
    let (phone, _) = s.issue_phone("phone-a", &"01".repeat(32), "dv_1", T0).unwrap();
    assert!(phone.full_access.is_none() && phone.grants_full_access());
    assert_eq!(phone.to_value()["full_access"], true);
    // A phone record saved before the default changed (no field) reads as on; one saved
    // with the setting on stays on; an explicit off stays off.
    let saved = |extra: serde_json::Value| -> Device {
        let mut v = serde_json::json!({
            "id": "dv_old", "name": "old", "role": "phone", "tokenHash": "00", "createdMs": T0,
        });
        v.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        serde_json::from_value(v).unwrap()
    };
    assert!(saved(serde_json::json!({})).grants_full_access());
    assert!(saved(serde_json::json!({"fullAccess": true})).grants_full_access());
    assert!(!saved(serde_json::json!({"fullAccess": false})).grants_full_access());
    // Off is kept across a save and load, and a revoked phone grants nothing.
    s.set_full_access("phone-a", false).unwrap();
    let back: Store = serde_json::from_str(&serde_json::to_string(&s).unwrap()).unwrap();
    assert!(!back.devices[0].grants_full_access());
    s.set_full_access("phone-a", true).unwrap();
    s.revoke("dv_1", T0 + 1).unwrap();
    assert!(!s.devices[0].grants_full_access());
}

#[test]
fn a_read_only_or_daemon_machine_never_has_full_access() {
    let mut s = Store::default();
    for (name, role) in [("watcher", Role::ReadOnly), ("drives", Role::Daemon)] {
        s.issue(name, role, &"cd".repeat(32), &format!("dv_{name}"), None, T0).unwrap();
        assert_eq!(reason(&s.set_full_access(name, true).unwrap_err()), "full_access_role");
        assert!(s.set_full_access(name, false).is_ok(), "off is always accepted");
    }
    // A hand-edited record with the setting on still grants nothing.
    s.devices[0].full_access = Some(true);
    s.devices[1].full_access = Some(true);
    assert!(s.devices.iter().all(|d| !d.grants_full_access()));
}

#[test]
fn a_new_phone_credential_ends_the_old_one_and_keeps_its_setting() {
    let mut s = Store::default();
    let (first, replaced) = s.issue_phone("phone-a", &"01".repeat(32), "dv_1", T0).unwrap();
    assert!(replaced.is_none() && first.grants_full_access(), "a phone is on by default");
    assert!(!s.set_full_access("phone-a", false).unwrap().grants_full_access());
    let (second, replaced) = s.issue_phone("phone-a", &"02".repeat(32), "dv_2", T0 + 1).unwrap();
    assert_eq!(replaced.as_deref(), Some("dv_1"));
    assert!(!second.grants_full_access(), "the person's off survives a new credential");
    assert_eq!(s.devices, vec![second], "one record per phone, the old one gone");
    assert!(s.device_for(&"01".repeat(32)).is_none());
    assert_eq!(s.device_for(&"02".repeat(32)).map(|d| d.id.as_str()), Some("dv_2"));
    // Another role's live record keeps its name, and a refused issue changes nothing.
    s.issue("laptop", Role::Client, &"03".repeat(32), "dv_3", None, T0).unwrap();
    let before = s.clone();
    assert_eq!(
        reason(&s.issue_phone("laptop", &"04".repeat(32), "dv_4", T0).unwrap_err()),
        "name_taken"
    );
    assert!(s.issue_phone("bad name", &"05".repeat(32), "dv_5", T0).is_err());
    assert_eq!(s, before);
}

/// The phone's pairing name is the Mac app's (`MobileHostPairedDevices.acpmuxRecordName`, whose
/// test holds the same two cases), so a daemon lane finds the record the app issued.
#[test]
fn a_phones_record_name_is_the_one_the_mac_app_issues_it_under() {
    assert_eq!(phone_record_name("AB/C d-1"), "phone-abcd-1");
    assert_eq!(phone_record_name(&"a".repeat(200)).len(), 80);
    assert_eq!(phone_record_name("\u{e9}X-\u{2028}1"), "phone-x-1");
}

/// A lane served by phone `id` with Full access on.
fn on_lane(id: &str) -> PhoneLane {
    PhoneLane::Phone { id: id.to_owned(), full_access: true }
}

/// What a phone's daemon lane is served by: its live record and setting, a removal, or no record.
#[tokio::test]
async fn a_phones_lane_reads_its_record_and_ends_on_each_change() {
    let pairing = Arc::new(Pairing::default());
    let name = phone_record_name("P-1");
    assert_eq!(pairing.phone_lane(&name), PhoneLane::Unpaired);
    // Whether a lane served as `served` has ended now: its wait is ready at its first poll, or it
    // waits for the next change (no clock: the record is read when the wait starts).
    let ended = |served: PhoneLane| {
        use futures::FutureExt as _;
        Box::pin(pairing.lane_ended(&name, served)).now_or_never().is_some()
    };
    assert!(!ended(PhoneLane::Unpaired));
    let (device, _) = pairing.issue_phone(&name).unwrap();
    let on = PhoneLane::Phone { id: device.id.clone(), full_access: true };
    assert_eq!(pairing.phone_lane(&name), on);
    assert!(ended(PhoneLane::Unpaired), "a lane served before the record ends");
    assert!(!ended(on.clone()));
    pairing.set_full_access(&device.id, false).unwrap();
    let off = PhoneLane::Phone { id: device.id.clone(), full_access: false };
    assert_eq!(pairing.phone_lane(&name), off);
    assert!(ended(on));
    // A new credential (the app's next launch) keeps the setting: a lane served by the old one is
    // served the same, and stays, whether its Full access is on or off.
    let (again, _) = pairing.issue_phone(&name).unwrap();
    assert_ne!(again.id, device.id);
    assert!(!ended(off.clone()), "a new credential ended an off lane");
    pairing.set_full_access(&again.id, true).unwrap();
    let (third, _) = pairing.issue_phone(&name).unwrap();
    assert!(!ended(on_lane(&device.id)), "a new credential ended an on lane");
    assert!(ended(off), "an off lane outlived its Full access turned on");
    pairing.set_full_access(&third.id, false).unwrap();
    assert!(ended(on_lane(&again.id)), "an on lane outlived its Full access off");
    pairing.revoke(&third.id).unwrap();
    assert_eq!(pairing.phone_lane(&name), PhoneLane::Removed);
    assert!(ended(PhoneLane::Phone { id: third.id, full_access: false }));
    // Another role's record is not a phone's.
    pairing.issue(&phone_record_name("laptop"), Role::Client).unwrap();
    assert_eq!(pairing.phone_lane(&phone_record_name("laptop")), PhoneLane::Unpaired);
}

#[test]
fn tailnet_admission_requires_bound_tickets_even_for_migrated_stores() {
    let pairing = Pairing::default();
    let (ticket, _) = pairing
        .mint(
            Role::Client,
            60,
            None,
            "wss://node.test.ts.net".into(),
            "host".into(),
            "run-one".into(),
        )
        .unwrap();
    assert!(pairing.ticket_open_bound(&ticket.secret, "run-one"));
    assert!(!pairing.ticket_open_bound(&ticket.secret, "run-two"));
    assert!(!pairing.ticket_open_bound(&ticket.secret, ""));
    pairing.lock().store.tickets[0].identity.clear();
    assert!(pairing.ticket_open(&ticket.secret, "run-one"));
    assert!(!pairing.ticket_open_bound(&ticket.secret, "run-one"));
}

/// Door A timing run (a fleet host/doora-timing, 2026-11-16): two fresh Ubuntu VMs added with
/// `cmux device add HOST --yes --name doora-vm-N` both heartbeat as `ubuntu`, their host name,
/// so `cmux chat --on doora-vm-1` named no mesh host and the two clash. A pasted line or Door A
/// join, and a sign-in join, is on the mesh by the name it joined with; a revoked or copied
/// record and an unusable name keep the host name.
#[test]
fn a_joined_machine_is_on_the_mesh_by_the_name_it_joined_with() {
    use crate::machine_record::{JOINED_BY_SIGN_IN, MachineCredential};
    let joined = |name: &str| MachineCredential {
        name: name.into(),
        machine_id: "machine_1".into(),
        ..MachineCredential::default()
    };
    let host = || "ubuntu".to_owned();
    assert_eq!(mesh_host_of(Some(&joined("doora-vm-1")), host()), "doora-vm-1");
    assert_eq!(mesh_host_of(Some(&joined("Doora-VM-2")), host()), "doora-vm-2");
    assert_eq!(mesh_host_of(None, host()), "ubuntu");
    let sign_in =
        MachineCredential { joined_by: Some(JOINED_BY_SIGN_IN.into()), ..joined("ubuntu-dev-tag") };
    assert_eq!(
        mesh_host_of(Some(&sign_in), host()),
        "ubuntu-dev-tag",
        "a tagged build's sign-in join is a host of its own"
    );
    let untagged =
        MachineCredential { joined_by: Some(JOINED_BY_SIGN_IN.into()), ..joined("ubuntu") };
    assert_eq!(
        mesh_host_of(Some(&untagged), host()),
        "ubuntu",
        "an untagged sign-in join is its host name"
    );
    let revoked = MachineCredential { revoked: true, ..joined("doora-vm-1") };
    assert_eq!(mesh_host_of(Some(&revoked), host()), "ubuntu");
    let copied = MachineCredential { cloned: true, ..joined("doora-vm-1") };
    assert_eq!(mesh_host_of(Some(&copied), host()), "ubuntu");
    for unusable in ["", "host", "has space", "-dash", "a/b"] {
        assert_eq!(mesh_host_of(Some(&joined(unusable)), host()), "ubuntu", "{unusable:?}");
    }
}

/// The Mac app issues a paired phone a new credential whenever its link to acpmux starts: each
/// replaced id still reads as that phone's live record (`current_phone`), its Full access with
/// it, for the last `REPLACED_KEPT` replacements of that record name, never another phone's.
#[test]
fn a_phones_replaced_credentials_read_as_its_record_now() {
    let p = Pairing::default();
    let (first, _) = p.issue_phone("phone-link-a").unwrap();
    let (other, _) = p.issue_phone("phone-link-b").unwrap();
    assert_eq!(p.current_phone(&first.id).as_deref(), Some(first.id.as_str()), "live itself");
    assert_eq!(p.current_phone("dv-unknown"), None);
    let (second, _) = p.issue_phone("phone-link-a").unwrap();
    let (third, _) = p.issue_phone("phone-link-a").unwrap();
    for old in [&first.id, &second.id, &third.id] {
        assert_eq!(p.current_phone(old).as_deref(), Some(third.id.as_str()), "double replace");
        assert!(p.paired_phone(old) && p.full_access(old) && p.own_phone(old));
    }
    // Off on the current record is off for every replaced id, and on again is on.
    p.set_full_access(&third.id, false).unwrap();
    assert!(!p.full_access(&first.id) && p.paired_phone(&first.id));
    p.set_full_access(&third.id, true).unwrap();
    // The other phone's replaced id reads only as that phone's record (its own record name).
    let (other_now, _) = p.issue_phone("phone-link-b").unwrap();
    assert_eq!(p.current_phone(&other.id).as_deref(), Some(other_now.id.as_str()));
    // Past the cap the oldest replaced ids are no one's: replaced so far are first, second,
    // third and then `REPLACED_KEPT - 1` more, so exactly first and second fall off.
    let mut ids = vec![third.id.clone()];
    for _ in 0..REPLACED_KEPT {
        ids.push(p.issue_phone("phone-link-a").unwrap().0.id);
    }
    let newest = ids.last().unwrap().clone();
    assert_eq!(p.current_phone(&first.id), None, "past the cap");
    assert_eq!(p.current_phone(&second.id), None, "one past the cap");
    assert_eq!(p.current_phone(&third.id).as_deref(), Some(newest.as_str()), "the oldest kept");
    for old in &ids {
        assert_eq!(p.current_phone(old).as_deref(), Some(newest.as_str()));
    }
    // A replaced credential is no live credential of its own (what a connection on it is served
    // by), and is known as replaced while the phone is paired.
    assert_eq!(p.phone_credential(&third.id), None);
    assert_eq!(p.phone_credential(&newest), Some(true));
    assert!(p.replaced_phone(&third.id) && !p.replaced_phone(&newest));
    // Removed, then paired again under the same name: no replaced id comes back, and the other
    // phone's still reads as its own.
    p.revoke(&newest).unwrap();
    for old in &ids {
        assert_eq!(p.current_phone(old), None, "removed");
        assert!(!p.paired_phone(old) && !p.full_access(old));
    }
    let (again, _) = p.issue_phone("phone-link-a").unwrap();
    assert_eq!(p.current_phone(&again.id).as_deref(), Some(again.id.as_str()));
    for old in &ids {
        assert_eq!(p.current_phone(old), None, "paired again is a new phone");
    }
    assert_eq!(p.current_phone(&other.id).as_deref(), Some(other_now.id.as_str()));
}

/// Revoking a record already revoked (an earlier pairing under the same record name) leaves the
/// phone paired under that name now as it is: its replaced credentials still read as its record.
#[test]
fn revoking_an_earlier_pairings_record_again_keeps_the_phone_paired_now() {
    let p = Pairing::default();
    let (earlier, _) = p.issue_phone("phone-link-a").unwrap();
    p.revoke(&earlier.id).unwrap();
    let (paired, _) = p.issue_phone("phone-link-a").unwrap();
    let (now, _) = p.issue_phone("phone-link-a").unwrap();
    assert_eq!(p.current_phone(&paired.id).as_deref(), Some(now.id.as_str()));
    let again = p.revoke(&earlier.id).unwrap();
    assert_eq!(again["revoked"]["already"], serde_json::json!(true), "{again}");
    assert_eq!(p.current_phone(&paired.id).as_deref(), Some(now.id.as_str()), "kept");
    assert!(p.full_access(&paired.id) && p.replaced_phone(&paired.id));
    // Removing the phone paired now drops them.
    p.revoke(&now.id).unwrap();
    assert_eq!(p.current_phone(&paired.id), None);
    assert!(!p.replaced_phone(&paired.id));
}

/// A phone's record name, read while the Mac app issues it new credentials, is always its name
/// ([`Pairing::phone_name`]): read under the locks that find its live record, a reissue between
/// finding the record and reading its name never makes it a removed phone's.
#[test]
fn a_phones_name_holds_while_the_mac_app_reissues_it() {
    for _ in 0..20 {
        let p = std::sync::Arc::new(Pairing::default());
        let (first, _) = p.issue_phone("phone-link-a").unwrap();
        let reissues = {
            let p = p.clone();
            // Fewer than `REPLACED_KEPT`: the first id reads as the phone throughout.
            std::thread::spawn(move || {
                for _ in 0..REPLACED_KEPT - 1 {
                    drop(p.issue_phone("phone-link-a").unwrap());
                }
            })
        };
        let readers: Vec<_> = (0..4)
            .map(|_| {
                let (p, id) = (p.clone(), first.id.clone());
                std::thread::spawn(move || {
                    let mut lost = 0;
                    for _ in 0..2_000 {
                        lost += usize::from(p.phone_name(&id).as_deref() != Some("phone-link-a"));
                    }
                    lost
                })
            })
            .collect();
        let lost: usize = readers.into_iter().map(|r| r.join().unwrap()).sum();
        reissues.join().unwrap();
        assert_eq!(lost, 0, "reads of the phone's name that found none");
    }
}

/// #77642 F6: acpmux follows the last 4096 credentials the Mac app issued one phone (over 34 hours
/// of a reissue every 30 s), not 256: the 4096th newest replaced id still reads as the phone's
/// record, its Full access with it, and only the 4097th is no one's.
#[test]
fn a_phone_reissued_4096_times_keeps_its_work_and_only_the_4097th_is_no_ones() {
    let p = Pairing::default();
    let mut ids = vec![p.issue_phone("phone-link-a").unwrap().0.id];
    for _ in 0..4097 {
        ids.push(p.issue_phone("phone-link-a").unwrap().0.id);
    }
    let newest = ids.last().unwrap().clone();
    // Replaced, newest first: ids[4096] is the 1st, ids[1] the 4096th, ids[0] the 4097th.
    let kept = &ids[1];
    assert_eq!(p.current_phone(kept).as_deref(), Some(newest.as_str()), "the 4096th");
    assert!(p.full_access(kept), "the 4096th lost the phone's Full access");
    assert_eq!(p.current_phone(&ids[0]), None, "the 4097th");
    assert!(!p.full_access(&ids[0]));
}

/// What a claimed run counts (`AppClaims`): `(claim's stop, how many times it ran)`.
fn claimed_run() -> (AppClaimStop, Arc<std::sync::atomic::AtomicUsize>) {
    let ran = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let counted = ran.clone();
    let stop: AppClaimStop = Arc::new(move || {
        counted.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    });
    (stop, ran)
}

/// The phone another daemon serves as its app: its runs here end only on that daemon's word that
/// this phone's Full access ended (its key, sent after the claim), never on another phone's, an
/// earlier change's, or a run that ended already; one claimed before the end and come after it
/// ends at once, and one claimed after it (the setting on again) runs.
#[test]
fn a_phones_claimed_runs_end_only_with_that_phone_after_they_were_sent() {
    let claims = AppClaims::default();
    let (run, stopped) = claimed_run();
    claims.claim("key-x", 100, &run);
    let n = |c: &Arc<std::sync::atomic::AtomicUsize>| c.load(std::sync::atomic::Ordering::SeqCst);
    assert_eq!(claims.end("key-y", 200), 0, "another phone's notice ended it");
    assert_eq!(claims.end("key-x", 50), 0, "a change before it was sent ended it");
    assert_eq!(n(&stopped), 0);
    assert_eq!(claims.end("key-x", 150), 1);
    assert_eq!(n(&stopped), 1);
    let (late, late_stopped) = claimed_run();
    claims.claim("key-x", 120, &late);
    assert_eq!(n(&late_stopped), 1, "a claim sent before the end, come after it, ran on");
    let (again, again_stopped) = claimed_run();
    claims.claim("key-x", 300, &again);
    assert_eq!(n(&again_stopped), 0, "a claim sent after the setting came back was ended");
    drop(again);
    assert!(!claims.for_tests().iter().any(|(_, at)| *at == 300), "an ended run's claim stayed");
}

/// The key that names a phone to peers keeps across a restart (the origin is kept in
/// `pairing.json`), names no record, and differs for another daemon's origin.
#[test]
fn a_phones_key_holds_across_a_restart_and_names_no_one() {
    let dir = std::env::temp_dir().join(format!("pairing-origin-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("pairing.json");
    let first = Pairing::default();
    first.persist_at(path.clone());
    let key = first.app_phone_key("phone-iphone");
    assert!(!key.contains("phone-iphone") && key.len() == 64, "{key}");
    let again = Pairing::default();
    again.persist_at(path);
    assert_eq!(again.app_phone_key("phone-iphone"), key, "a restart named the phone anew");
    assert_ne!(Pairing::default().app_phone_key("phone-iphone"), key, "another origin, one key");
    let _ = std::fs::remove_dir_all(&dir);
}

/// What a phone's forwarded prompt waits for on this daemon (`Pairing::app_ended`): its Full
/// access off or its removal, never a new credential the Mac app issued it.
#[tokio::test]
async fn a_phones_app_run_ends_with_its_access_never_with_a_new_credential() {
    for step in ["reissue", "off", "remove"] {
        let pairing = Arc::new(Pairing::default());
        let (phone, _) = pairing.issue_phone("phone-iphone").unwrap();
        let ended = pairing.app_ended(&phone.id);
        tokio::pin!(ended);
        let (renewed, _) = pairing.issue_phone("phone-iphone").unwrap();
        match step {
            "off" => drop(pairing.set_full_access(&renewed.id, false).unwrap()),
            "remove" => drop(pairing.revoke(&renewed.id).unwrap()),
            _ => {}
        }
        let done = tokio::time::timeout(std::time::Duration::from_millis(200), &mut ended).await;
        assert_eq!(done.is_ok(), step != "reissue", "{step}");
    }
}
