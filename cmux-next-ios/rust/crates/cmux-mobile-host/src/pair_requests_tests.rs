use super::*;
use std::sync::Arc;

const KEY_A: &str = "04aa";
const KEY_B: &str = "04bb";

fn pairing() -> (Pairing, Arc<Mutex<Vec<Event>>>) {
    let events = Arc::new(Mutex::new(Vec::new()));
    let sink = Arc::clone(&events);
    let pairing = Pairing::new(
        "mac".into(),
        tokio::sync::watch::channel(None).1,
        Arc::new(move |event| sink.lock().unwrap().push(event)),
    );
    (pairing, events)
}

fn request(id: &str) -> WaitingRequest {
    WaitingRequest {
        device_id: id.into(),
        name: "Probe iPhone".into(),
        kind: PeerKind::Phone,
        identity_key: KEY_A.into(),
        approval_key: KEY_B.into(),
        since: Instant::now(),
    }
}

const PAIRED_PHONE: Asker<'static> = Asker { device_id: "leos-phone", kind: Some(PeerKind::Phone) };

fn answer(id: &str, fingerprint: &str, allow: bool) -> Value {
    json!({"action": "answer", "deviceId": id, "fingerprint": fingerprint, "allow": allow})
}

#[test]
fn allow_as_text_from_the_phone_is_taken() {
    let (pairing, events) = pairing();
    let _held = pairing.waiting.hold(request("probe"));
    let fingerprint = request("probe").fingerprint();
    for (text, allow) in [("true", true), ("false", false)] {
        let args =
            json!({"action": "answer", "deviceId": "probe", "fingerprint": fingerprint, "allow": text});
        assert_eq!(handle(Some(&pairing), &PAIRED_PHONE, &args).unwrap(), json!({"ok": true}));
        assert!(
            matches!(events.lock().unwrap().last(), Some(Event::PairAnswer { allow: a, .. }) if *a == allow)
        );
    }
    let args = json!({"action": "answer", "deviceId": "probe", "fingerprint": fingerprint, "allow": "yes"});
    assert_eq!(handle(Some(&pairing), &PAIRED_PHONE, &args).unwrap_err().0, "bad_request");
}

#[test]
fn a_paired_device_of_the_account_approves_a_waiting_request() {
    let (pairing, events) = pairing();
    let _held = pairing.waiting.hold(request("probe"));
    let listed = handle(Some(&pairing), &PAIRED_PHONE, &json!({"action": "list"})).unwrap();
    let fingerprint = listed["requests"][0]["fingerprint"].as_str().unwrap().to_owned();
    assert_eq!(fingerprint, fingerprint_of_b());
    assert_eq!(listed["requests"][0]["deviceId"], "probe");
    // The 8 characters the Mac's prompt shows name it.
    assert_eq!(
        handle(Some(&pairing), &PAIRED_PHONE, &answer("probe", &fingerprint[..8], true)).unwrap(),
        json!({"ok": true})
    );
    assert_eq!(
        *events.lock().unwrap(),
        vec![Event::PairAnswer {
            phone_device_id: "probe".into(),
            identity_key: KEY_A.into(),
            approval_key: KEY_B.into(),
            allow: true,
            by_device_id: "leos-phone".into(),
        }]
    );
}

fn fingerprint_of_b() -> String {
    // SHA-256 of the bytes 04 bb, first 8 bytes.
    crate::seal::sha256_hex(&[0x04, 0xbb])[..16].to_owned()
}

#[test]
fn a_device_this_mac_never_paired_is_refused() {
    // What a Stack token of any account alone gets: a link with no `auth` passed. (A device of
    // another account never gets a link at all: `host::admitted`, tests/host.rs.)
    let (pairing, events) = pairing();
    let _held = pairing.waiting.hold(request("probe"));
    let stranger = Asker { device_id: "other-phone", kind: None };
    for args in [json!({"action": "list"}), answer("probe", &fingerprint_of_b(), true)] {
        assert_eq!(handle(Some(&pairing), &stranger, &args).unwrap_err().0, "unpaired");
    }
    assert!(events.lock().unwrap().is_empty());
}

#[test]
fn no_waiting_request_is_a_clear_error() {
    let (pairing, events) = pairing();
    let (code, reason) =
        handle(Some(&pairing), &PAIRED_PHONE, &answer("probe", "abcdef01", true)).unwrap_err();
    assert_eq!(code, "no_waiting_request");
    assert_eq!(reason, "no pairing request from probe is waiting on this Mac");
    // Once the asking `auth` ended, its request no longer waits.
    drop(pairing.waiting.hold(request("probe")));
    assert_eq!(
        handle(Some(&pairing), &PAIRED_PHONE, &answer("probe", &fingerprint_of_b(), true)).unwrap_err().0,
        "no_waiting_request"
    );
    assert_eq!(
        handle(Some(&pairing), &PAIRED_PHONE, &json!({"action": "list"})).unwrap(),
        json!({"requests": []})
    );
    assert!(events.lock().unwrap().is_empty());
}

#[test]
fn other_keys_under_the_same_id_and_self_answers_are_refused() {
    let (pairing, events) = pairing();
    let _held = pairing.waiting.hold(request("probe"));
    assert_eq!(
        handle(Some(&pairing), &PAIRED_PHONE, &answer("probe", "00000000", true)).unwrap_err().0,
        "fingerprint_mismatch"
    );
    assert_eq!(
        handle(Some(&pairing), &PAIRED_PHONE, &answer("probe", "abc", true)).unwrap_err().0,
        "fingerprint_mismatch"
    );
    let itself = Asker { device_id: "probe", kind: Some(PeerKind::Phone) };
    assert_eq!(
        handle(Some(&pairing), &itself, &answer("probe", &fingerprint_of_b(), true)).unwrap_err().0,
        "forbidden"
    );
    // Its own request is not listed to it either.
    assert_eq!(handle(Some(&pairing), &itself, &json!({"action": "list"})).unwrap(), json!({"requests": []}));
    assert_eq!(
        handle(
            Some(&pairing),
            &PAIRED_PHONE,
            &json!({"action": "answer", "deviceId": "probe",
                                                              "fingerprint": "abcdef01"})
        )
        .unwrap_err()
        .0,
        "bad_request"
    );
    assert!(events.lock().unwrap().is_empty());
}

#[test]
fn a_deny_is_forwarded_and_an_unsupervised_host_answers_nothing() {
    let (pairing, events) = pairing();
    let _held = pairing.waiting.hold(request("probe"));
    handle(Some(&pairing), &PAIRED_PHONE, &answer("probe", &fingerprint_of_b(), false)).unwrap();
    assert!(matches!(events.lock().unwrap()[0], Event::PairAnswer { allow: false, .. }));
    assert_eq!(handle(None, &PAIRED_PHONE, &json!({"action": "list"})).unwrap_err().0, "unavailable");
}

#[test]
fn this_macs_owner_answers_locally_with_every_refusal_kept() {
    let (pairing, events) = pairing();
    let _held = pairing.waiting.hold(request("probe"));
    let listed = answer_locally(Some(&pairing), &json!({"action": "list"}));
    let fingerprint = listed["requests"][0]["fingerprint"].as_str().unwrap().to_owned();
    assert_eq!(fingerprint, fingerprint_of_b());
    // The fingerprint is still required, and still must name the waiting key.
    assert_eq!(
        answer_locally(Some(&pairing), &json!({"action": "answer", "deviceId": "probe", "allow": true}))["error"],
        "bad_request"
    );
    assert_eq!(
        answer_locally(Some(&pairing), &answer("probe", "00000000", true))["error"],
        "fingerprint_mismatch"
    );
    assert!(events.lock().unwrap().is_empty());
    assert_eq!(
        answer_locally(Some(&pairing), &answer("probe", &fingerprint[..8], true)),
        json!({"ok": true})
    );
    assert_eq!(
        *events.lock().unwrap(),
        vec![Event::PairAnswer {
            phone_device_id: "probe".into(),
            identity_key: KEY_A.into(),
            approval_key: KEY_B.into(),
            allow: true,
            by_device_id: "mac".into(),
        }]
    );
    assert_eq!(pairing.activity.recent().len(), 1);
}

#[test]
fn the_local_path_refuses_what_the_service_refuses() {
    let (pairing, events) = pairing();
    // A request under this Mac's own id cannot be answered by this Mac.
    let _held = pairing.waiting.hold(request("mac"));
    assert_eq!(
        answer_locally(Some(&pairing), &answer("mac", &fingerprint_of_b(), true)),
        json!({"error": "forbidden", "message": "a device cannot answer its own pairing request"})
    );
    assert_eq!(answer_locally(Some(&pairing), &json!({"action": "list"})), json!({"requests": []}));
    assert_eq!(
        answer_locally(Some(&pairing), &answer("probe", "abcdef01", true))["error"],
        "no_waiting_request"
    );
    assert_eq!(answer_locally(None, &json!({"action": "list"}))["error"], "unavailable");
    assert!(events.lock().unwrap().is_empty());
    assert!(pairing.activity.recent().is_empty());
}

#[test]
fn a_machine_request_is_named_by_its_identity_key() {
    let mut machine = request("studio");
    machine.kind = PeerKind::Mac;
    assert_eq!(machine.fingerprint(), crate::seal::sha256_hex(&[0x04, 0xaa])[..16]);
}

#[test]
fn machines_need_control_to_open_it() {
    assert_eq!(crate::peer::allows(&[], "pair-requests"), Err("not_granted"));
    assert_eq!(crate::peer::allows(&[crate::peer::Grant::View], "pair-requests"), Err("not_granted"));
    assert_eq!(crate::peer::allows(&[crate::peer::Grant::Control], "pair-requests"), Ok(()));
}
