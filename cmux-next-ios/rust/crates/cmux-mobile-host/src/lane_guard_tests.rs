//! hostd's own refusals on a phone's lane, and its read of this Mac's pairing store for a phone's
//! Chief lane it could not mark.

use super::*;
use crate::lane_mark::Unmarked;
use serde_json::json;

/// T45: the phone's record as acpmux reads it for a lane it serves (`Pairing::phone_lane`): its
/// live record's Full access; only revoked records, removed; none, pending. A live record without
/// the setting (an acpmux older still) or a list without devices says nothing to go by. Another
/// phone's record, or a record of another role, is not this phone's; the phone's id is matched as
/// its pairing name keeps it (lowercased, letters, digits and `-`).
#[test]
fn the_store_says_the_phones_record_as_acpmux_reads_it() {
    let record = |name: &str, revoked_at: Value, full_access: bool| json!({"name": name, "role": "phone", "revoked_at": revoked_at, "full_access": full_access});
    let other = record("phone-other", Value::Null, true);
    let revoked = record("phone-ab-12", json!("2026-12-08T00:00:00Z"), true);
    let unsaid = json!({"name": "phone-ab-12", "role": "phone", "revoked_at": null});
    let client = json!({"name": "phone-ab-12", "role": "client", "revoked_at": null, "full_access": true});
    for (devices, said) in [
        (vec![other.clone(), record("phone-ab-12", Value::Null, true)], Standing::On),
        (vec![revoked.clone(), record("phone-ab-12", Value::Null, false)], Standing::Off),
        (vec![other.clone(), revoked], Standing::Removed),
        (vec![other, client], Standing::Pending),
        (vec![], Standing::Pending),
        (vec![unsaid], Standing::Unknown),
    ] {
        let list = json!({"tickets": [], "devices": devices});
        assert_eq!(standing(&list, "AB-12"), said, "{list}");
    }
    assert_eq!(standing(&json!({"tickets": []}), "AB-12"), Standing::Unknown);
    assert_eq!(record_name("AB:12/x"), "phone-ab12x");
}

/// T45: on a phone's Chief lane hostd could not mark, with no store to read (the app named no
/// acpmux), each agent verb is refused as unconfirmed (`chief.access_unconfirmed`, not retryable)
/// whatever the owner, in its protocol's error shape, its English naming no reason code; every
/// other line goes on. A lane hostd does not mark at all (a machine peer's Chief lane) refuses
/// nothing.
#[tokio::test]
async fn an_unmarked_chief_lane_with_no_store_refuses_only_its_agent_verbs() {
    let start = json!({"id": "a1", "cmd": "agent-session-start", "surface": 3}).to_string();
    let message = json!({"protocol": "cmux.protocol/2", "type": "request", "id": "r1",
        "operation": "agent.message.send", "params": {}})
    .to_string();
    let list = json!({"id": "p1", "cmd": "conversation-list"}).to_string();
    let reason = "chief.access_unconfirmed";
    let copy = "cmux on this Mac couldn't confirm this phone's access; open cmux on the Mac";
    for unmarked in [Unmarked::SeparateAgentService, Unmarked::OwnerOutdated] {
        let mut guard = LaneGuard::new(Marked::Unmarked(unmarked), "ab-12", &Lane::Chief(None));
        let answer: Value = serde_json::from_slice(&guard.refusal(start.as_bytes()).await.unwrap()).unwrap();
        assert_eq!(answer["id"], json!("a1"), "{answer}");
        assert_eq!(answer["ok"], json!(false), "{answer}");
        assert_eq!(answer["data"], json!({"reason": reason}), "{answer}");
        assert_eq!(answer["error"], json!(copy), "{answer}");
        let answer: Value =
            serde_json::from_slice(&guard.refusal(message.as_bytes()).await.unwrap()).unwrap();
        assert_eq!(answer["error"]["details"]["reason"], json!(reason), "{answer}");
        assert_eq!(answer["error"]["message"], json!(copy), "{answer}");
        assert_eq!(answer["error"]["retryable"], json!(false), "{answer}");
        assert_eq!(guard.refusal(list.as_bytes()).await, None);
    }
    assert_eq!(LaneGuard::default().refusal(start.as_bytes()).await, None);
}

/// An app's acpmux whose `_acpmux/pair_list` says phone `ab-12` is paired with Full access on.
fn store_with_the_phone_on(dir: &tempfile::TempDir) -> PathBuf {
    let path = dir.path().join("acpmux.sock");
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    tokio::spawn(async move {
        while let Ok((socket, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (read, mut write) = socket.into_split();
                let mut lines = BufReader::new(read).lines();
                while let Ok(Some(_)) = lines.next_line().await {
                    let devices = [json!({"name": "phone-ab-12", "role": "phone", "revoked_at": null,
                        "full_access": true})];
                    let answer =
                        json!({"jsonrpc": "2.0", "id": 1, "result": {"tickets": [], "devices": devices}});
                    let _ = write.write_all(format!("{answer}\n").as_bytes()).await;
                }
            });
        }
    });
    path
}

/// T45: a Drive grant lets its guest prompt with no owner approval on the owner's own links. On a
/// Chief lane hostd could not mark, the owner sees the person's own connection and records no
/// granting phone, so the guest would keep Drive after the phone's Full access goes off. hostd
/// refuses the Drive grant there as the daemon refuses one a lane it does not serve as the Mac
/// (`share.not_trusted`), with the phone's Full access on too; a Talk or View invite, and the
/// lane's other agent verbs while the store says on, go to the owner.
#[tokio::test]
async fn an_unmarked_chief_lane_never_grants_drive_even_with_full_access_on() {
    let dir = tempfile::tempdir().unwrap();
    let store = store_with_the_phone_on(&dir);
    let drive = json!({"id": "s1", "cmd": "agent-session-share-invite", "surface": 3, "role": "drive",
        "account": "guest@example.com"})
    .to_string();
    let talk = json!({"id": "s2", "cmd": "agent-session-share-invite", "surface": 3, "role": "talk",
        "account": "guest@example.com"})
    .to_string();
    let start = json!({"id": "a1", "cmd": "agent-session-start", "surface": 3}).to_string();
    for unmarked in [Unmarked::SeparateAgentService, Unmarked::OwnerOutdated] {
        let mut guard =
            LaneGuard::new(Marked::Unmarked(unmarked), "AB-12", &Lane::Chief(Some(store.clone())));
        let answer = guard.refusal(drive.as_bytes()).await.expect("the Drive grant is refused");
        let answer: Value = serde_json::from_slice(&answer).unwrap();
        assert_eq!(answer["id"], json!("s1"), "{answer}");
        assert_eq!(answer["ok"], json!(false), "{answer}");
        assert_eq!(answer["error_code"], json!("share.not_trusted"), "{answer}");
        assert_eq!(guard.refusal(talk.as_bytes()).await, None);
        assert_eq!(guard.refusal(start.as_bytes()).await, None);
    }
    // A marked lane's Drive grant is the owner's to judge: it records the granting phone.
    assert_eq!(
        LaneGuard::new(Marked::Served, "AB-12", &Lane::Chief(Some(store))).refusal(drive.as_bytes()).await,
        None
    );
}
