//! An attachment verb's refusal as its reply ([`Refused::send`]): acpmux's reason in `data`, as
//! [`agent_session_link::reason_data`] builds it, and named in the text only when it is not a
//! phone's.

use super::*;
use crate::server::{BoundedOutbound, QueuedSink};
use std::sync::Arc;

/// The reply `refused` sends.
fn reply(refused: Refused) -> Value {
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    assert!(refused.send(&writer, Some(json!(7))));
    serde_json::from_str(&outbound.try_pop().expect("a reply")).unwrap()
}

fn from_acpmux(reason: &str) -> Refused {
    Refused::of_link(LinkError::Rpc("refused".into(), json!({"reason": reason})))
}

/// T45: a phone's reason (`device.*`, or the refusal's own, such as `acpmux.outdated`) is one the
/// phone says in its own words, so the reply's text never carries it as a code: a removed phone's
/// says it was removed, plainly. Its `data` is the reason's own, `retryable` where it clears by
/// itself. Any other reason of acpmux's is still named in the text, as before.
#[test]
fn a_phone_reason_is_said_plainly_and_its_data_says_whether_it_clears() {
    let refusals = [
        (from_acpmux("device.revoked"), "device.revoked", "agent_session.not_trusted"),
        (
            from_acpmux("device.full_access_changed"),
            "device.full_access_changed",
            "agent_session.refused",
        ),
        (
            Refused { refusal: Refusal::PhoneLanePending, reason: Some("device.pending".into()) },
            "device.pending",
            "agent_session.unavailable",
        ),
        (
            Refused { refusal: Refusal::PhoneLaneOutdated, reason: Some("acpmux.outdated".into()) },
            "acpmux.outdated",
            "agent_session.not_trusted",
        ),
    ];
    for (refused, reason, code) in refusals {
        let message = refused.refusal.message();
        let reply = reply(refused);
        assert_eq!(reply["ok"], json!(false), "{reason}: {reply}");
        assert_eq!(reply["error_code"], json!(code), "{reason}: {reply}");
        assert_eq!(reply["error"], json!(message), "{reason}: {reply}");
        assert!(!reply["error"].as_str().unwrap().contains("(device."), "{reason}: {reply}");
        assert_eq!(reply["data"], agent_session_link::reason_data(reason), "{reason}: {reply}");
    }
    let removed = reply(from_acpmux("device.revoked"));
    assert_eq!(removed["error"], json!("this phone was removed from this Mac"), "{removed}");
    let pending = reply(Refused {
        refusal: Refusal::PhoneLanePending,
        reason: Some("device.pending".into()),
    });
    assert_eq!(
        pending["data"],
        json!({"reason": "device.pending", "retryable": true}),
        "{pending}"
    );

    let other = reply(from_acpmux("remote.mode_not_asking"));
    assert_eq!(
        other["error"],
        json!("acpmux refused the request (remote.mode_not_asking)"),
        "{other}"
    );
    assert_eq!(other["data"], json!({"reason": "remote.mode_not_asking"}), "{other}");
}
