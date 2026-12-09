//! `diff.comments.send` against a real session ledger, with the acpmux
//! hand-over replaced: a key is bound to its first request before the
//! prompt leaves, and the prompt id is the caller's idempotency key.

use std::cell::RefCell;
use std::path::PathBuf;
use std::sync::Arc;

use serde_json::{Value, json};

use super::send::{prompt_id, reservation_path, reserve, send_with, sweep_reservations};
use super::{File, Store, fingerprint};
use crate::mux::agent_message_pump::{Handover, PhoneWait};
use crate::resource_router::{ParsedResourceRequest, parse_resource_request};
use crate::{Mux, SurfaceOptions};

const ROOT: &str = "/work/app";
const KEY: &str = "send-key";

struct Session {
    mux: Arc<Mux>,
    store: Store,
    directory: PathBuf,
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.directory);
    }
}

fn session(name: &str) -> Session {
    let stamp = super::now_ms();
    let directory = std::env::temp_dir().join(format!("dcs-{name}-{}-{stamp}", std::process::id()));
    let mux =
        Mux::open_persistent(format!("dcs-{name}"), SurfaceOptions::default(), &directory).unwrap();
    let store = Store::open(&mux, "diff.comments.send").unwrap();
    let comments = ["a", "b"]
        .iter()
        .map(|id| json!({"id": id, "message": id}).as_object().unwrap().clone())
        .collect();
    store.write(ROOT, &File { root: ROOT.into(), comments, review: None }).unwrap();
    Session { mux, store, directory }
}

fn request(text: &str, key: &str) -> ParsedResourceRequest {
    let envelope = json!({
        "protocol": "cmux.protocol/2",
        "type": "request",
        "id": "send",
        "operation": "diff.comments.send",
        "params": {
            "machine": "current",
            "session": "current",
            "root": ROOT,
            "acp_session": "fake-session-1",
            "text": text,
            "ids": ["a", "b"],
            "versions": {},
        },
        "idempotency_key": key,
    });
    parse_resource_request(&envelope.to_string()).unwrap()
}

/// One send whose hand-over answers `answer`, recording the prompt ids it was given.
fn send(
    session: &Session,
    request: &ParsedResourceRequest,
    answer: Handover,
    handed: &RefCell<Vec<(String, String)>>,
) -> Result<Value, crate::resource::ResourceError> {
    send_with(&session.mux, &session.store, request, ROOT, |_, _, prompt_id, text, meta| {
        assert_eq!(meta["promptId"], prompt_id);
        handed.borrow_mut().push((prompt_id.to_owned(), text));
        answer
    })
}

fn left(session: &Session) -> usize {
    session.store.read(ROOT).unwrap().comments.len()
}

#[test]
fn a_send_whose_acknowledgement_is_lost_retries_only_as_itself() {
    let session = session("lost");
    let handed = RefCell::new(Vec::new());
    let review_a = request("Review A", KEY);

    // acpmux takes review A, but its acknowledgement never comes back.
    let lost = send(&session, &review_a, Handover::Unsettled("lost".into()), &handed).unwrap_err();
    assert_eq!(lost.details["reason"], "send_unsettled", "{lost:?}");
    assert_eq!(left(&session), 2, "nothing is cleared without an acknowledgement");

    // The same key with edited text is refused before anything is handed
    // over, though acpmux would acknowledge the prompt id as a duplicate.
    let edited = request("Review B, edited", KEY);
    let refused = send(&session, &edited, Handover::Delivered, &handed).unwrap_err();
    assert_eq!(refused.code, "idempotency.conflict", "{refused:?}");
    assert_eq!(handed.borrow().len(), 1, "the edited review never reaches acpmux");
    assert_eq!(left(&session), 2, "the comments acpmux never got stay");

    // Review A itself retries under the same prompt id and clears.
    let sent = send(&session, &review_a, Handover::Delivered, &handed).unwrap();
    assert_eq!(sent["value"], json!({"sent": 2, "cleared": ["a", "b"]}), "{sent}");
    let prompts = handed.borrow().clone();
    assert_eq!(prompts.len(), 2);
    assert_eq!(prompts[0], prompts[1], "the retry is the same prompt under the same id");
    assert_eq!(left(&session), 0);

    // Once committed the ledger answers: a replay sends nothing, other input conflicts.
    let replayed = send(&session, &review_a, Handover::Delivered, &handed).unwrap();
    assert_eq!(replayed["replayed"], true, "{replayed}");
    let refused = send(&session, &edited, Handover::Delivered, &handed).unwrap_err();
    assert_eq!(refused.code, "idempotency.conflict", "{refused:?}");
    assert_eq!(handed.borrow().len(), 2);
}

#[test]
fn a_refused_send_frees_its_key() {
    let session = session("refused");
    let handed = RefCell::new(Vec::new());
    let gone = send(&session, &request("Review A", KEY), Handover::Unreachable, &handed);
    assert_eq!(gone.unwrap_err().details["reason"], "no_session");
    // acpmux took nothing, so the key may carry a corrected review.
    let sent = send(&session, &request("Review B", KEY), Handover::Delivered, &handed).unwrap();
    assert_eq!(sent["value"]["cleared"], json!(["a", "b"]), "{sent}");
}

/// T45: a review a paired phone's daemon lane sends is handed over as that phone (acpmux then
/// applies the phone's own Full access to it); anyone else's names no phone.
#[test]
fn a_phones_review_is_handed_over_as_the_phone() {
    let session = session("phone");
    for (phone, key) in [(None, "mac-key"), (Some("phone-1"), "phone-key")] {
        let mut request = request("Review", key);
        request.phone_lane = phone.map(str::to_owned);
        let named = RefCell::new(None);
        let sent = send_with(&session.mux, &session.store, &request, ROOT, |lane, _, _, _, _| {
            *named.borrow_mut() = Some(lane.map(str::to_owned));
            Handover::Unreachable
        });
        assert!(sent.is_err(), "{sent:?}");
        assert_eq!(named.into_inner(), Some(phone.map(str::to_owned)));
    }
}

/// T45: a phone's review acpmux holds back for now says why, in the phone's words, never naming
/// acpmux: the phone is still being set up on this Mac, or its access changed on the way. Nothing
/// went out, so the key is free for the next try.
#[test]
fn a_phones_held_back_review_says_why() {
    let session = session("held");
    let handed = RefCell::new(Vec::new());
    for (wait, copy) in [
        (
            PhoneWait::Pending,
            "nothing was sent: this Mac is still setting up this phone's access; try again in a \
             moment",
        ),
        (
            PhoneWait::AccessChanged,
            "nothing was sent: this phone's access to this Mac changed while the review was on \
             its way; send it again",
        ),
    ] {
        let held = send(&session, &request("Review", KEY), Handover::PhoneWaits(wait), &handed);
        let held = held.unwrap_err();
        assert_eq!(held.details["reason"], "no_session", "{held:?}");
        assert_eq!(held.details["extra"]["message"], copy, "{wait:?}: {held:?}");
    }
    let sent = send(&session, &request("Review", KEY), Handover::Delivered, &handed).unwrap();
    assert_eq!(sent["value"]["cleared"], json!(["a", "b"]), "{sent}");
}

/// T45: a review from a phone the person removed from this Mac says so in the phone's words,
/// never naming acpmux or its reason code. Nothing went out, so the key is free for the next try.
#[test]
fn a_removed_phones_review_says_the_phone_was_removed() {
    let session = session("removed");
    let handed = RefCell::new(Vec::new());
    let refused = send(&session, &request("Review", KEY), Handover::PhoneRemoved, &handed);
    let refused = refused.unwrap_err();
    assert_eq!(refused.details["reason"], "send_failed", "{refused:?}");
    let copy = "nothing was sent: this phone was removed from this Mac";
    assert_eq!(refused.details["extra"]["message"], copy, "{refused:?}");
    let sent = send(&session, &request("Review", KEY), Handover::Delivered, &handed).unwrap();
    assert_eq!(sent["value"]["cleared"], json!(["a", "b"]), "{sent}");
}

#[test]
fn prompt_ids_are_raw_and_stable_across_sessions() {
    let first = session("first");
    let second = session("second");
    let id = prompt_id(KEY);
    assert_eq!(id, KEY);
    assert_eq!(prompt_id(KEY), id);
    assert_ne!(prompt_id("other-key"), id);
    assert_eq!(prompt_id(KEY), prompt_id(KEY), "the same key across daemon sessions");
    drop((first, second));
}

#[test]
fn reservation_sweep_removes_committed_and_keeps_unsettled_files() {
    let session = session("sweep");
    let handed = RefCell::new(Vec::new());
    let first_request = request("Review A", KEY);
    send(&session, &first_request, Handover::Delivered, &handed).unwrap();

    let committed_path = reservation_path(&session.store, KEY);
    reserve(&committed_path, KEY, &fingerprint(&first_request)).unwrap();
    let unsettled_key = "unsettled-key";
    let unsettled_request = request("Review B", unsettled_key);
    let unsettled_path = reservation_path(&session.store, unsettled_key);
    reserve(&unsettled_path, unsettled_key, &fingerprint(&unsettled_request)).unwrap();
    let malformed_path = session.store.directory.join("sends/malformed.json");
    std::fs::write(&malformed_path, b"not json").unwrap();

    sweep_reservations(&session.mux, &session.store);

    assert!(!committed_path.exists(), "a committed reservation is stale");
    assert!(unsettled_path.exists(), "an unsettled send stays bound");
    assert!(malformed_path.exists(), "malformed state is left for diagnosis");
}
