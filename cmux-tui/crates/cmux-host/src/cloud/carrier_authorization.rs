//! The session host asks its machine agent to refresh authorization for signed carrier grants.
use cmux_link::carrier_grant::{MAX_INSTALL_AUTHORIZATIONS, valid_install_authorization};
use serde_json::{Value, json};

pub const REQUEST_KEY: &str = "carrier_authorization";

pub(super) fn check_ask(value: &Value) -> Result<Vec<String>, String> {
    let invalid =
        || "carrier_authorization takes a bounded list of authorization handles".to_owned();
    let object = value.as_object().ok_or_else(invalid)?;
    if object.len() != 1 {
        return Err(invalid());
    }
    let handles = object
        .get("authorizations")
        .and_then(Value::as_array)
        .filter(|handles| (1..=MAX_INSTALL_AUTHORIZATIONS).contains(&handles.len()))
        .ok_or_else(invalid)?;
    handles
        .iter()
        .map(|handle| {
            handle
                .as_str()
                .filter(|handle| valid_install_authorization(handle))
                .map(str::to_owned)
                .ok_or_else(invalid)
        })
        .collect()
}

pub fn active_of(reply: &Value, expected: usize) -> Option<Vec<bool>> {
    if !reply.get("ok")?.as_bool()? {
        return None;
    }
    let active = reply.get("value")?.get("active")?.as_array()?;
    if active.len() != expected {
        return None;
    }
    active.iter().map(Value::as_bool).collect()
}

pub(super) fn reply_for(answer: &super::sender::Answer, count: usize) -> Value {
    if let super::sender::Answer::Http { status: 200, body } = answer
        && let Some(active) = active_of(body, count)
    {
        return json!({ "ok": true, "value": { "active": active } });
    }
    super::github::transient_refusal(
        "carrier.unavailable",
        "Could not check Cloud carrier authorization.",
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_only_bounded_handle_lists() {
        assert_eq!(
            check_ask(&json!({ "authorizations": ["typ.payload.signature"] })).unwrap(),
            ["typ.payload.signature"],
        );
        for invalid in [
            json!({ "authorizations": [] }),
            json!({ "authorizations": ["good", "invalid handle"] }),
            json!({ "authorizations": ["valid".repeat(1024)] }),
            json!({ "authorizations": vec!["valid"; MAX_INSTALL_AUTHORIZATIONS + 1] }),
            json!({ "authorizations": ["valid"], "machine": "vm" }),
        ] {
            assert!(check_ask(&invalid).is_err());
        }
    }

    #[test]
    fn only_a_complete_status_answer_can_report_revocation() {
        let answer = json!({ "ok": true, "value": { "active": [true, false] } });
        assert_eq!(active_of(&answer, 2), Some(vec![true, false]));
        assert_eq!(active_of(&answer, 1), None);
        assert_eq!(active_of(&json!({ "ok": false }), 2), None);
        assert_eq!(active_of(&json!({ "ok": true, "value": { "active": [true, null] } }), 2), None,);
    }
}
