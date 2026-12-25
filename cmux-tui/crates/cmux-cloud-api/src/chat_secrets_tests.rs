use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::{refusal, run, sent_values, without_values};
use crate::{Auth, Failure, Request};

const VALUE: &str = "test-chat-secret-value-91c2";

fn body() -> Vec<u8> {
    json!({ "secrets": [{ "name": "STRIPE_SECRET_KEY", "value": VALUE }] }).to_string().into_bytes()
}

fn request(args: Value) -> Request {
    let Value::Object(args) = args else { unreachable!() };
    Request {
        call: super::CALL.into(),
        api: "https://cloud-api.cmux.dev".into(),
        auth: Auth::Worker,
        credential: "credential".into(),
        refresh: None,
        team: None,
        app_version: None,
        local_only: false,
        cloud_backend: None,
        args,
    }
}

fn values() -> Vec<String> {
    vec![VALUE.to_owned()]
}

#[test]
fn reads_the_values_sent_and_refuses_another_shape() {
    assert_eq!(*sent_values(&body()).unwrap(), values());
    for bad in [b"{}".to_vec(), b"not json".to_vec(), br#"{"secrets":[{"name":"A"}]}"#.to_vec()] {
        assert!(matches!(sent_values(&bad), Err(Failure::Transport(_))));
    }
}

#[test]
fn a_refusal_keeps_its_code_and_drops_text_that_carries_a_value() {
    let clean = json!({ "_tag": "MachineBadRequest", "code": "vault.secret_without_host", "message": "DB has no host" });
    match refusal(400, Some(&clean), &values()) {
        Failure::Http { status, code, message, .. } => {
            assert_eq!(status, 400);
            assert_eq!(code.as_deref(), Some("vault.secret_without_host"));
            assert_eq!(message.as_deref(), Some("DB has no host"));
        }
        other => panic!("{other:?}"),
    }
    let echoed =
        json!({ "error": { "code": "proxy.bad", "message": format!("body was {VALUE}") } });
    match refusal(502, Some(&echoed), &values()) {
        Failure::Http { code, message, .. } => {
            assert_eq!(code.as_deref(), Some("proxy.bad"));
            assert_eq!(message, None);
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn an_answer_that_carries_a_value_comes_back_empty() {
    let fine =
        json!({ "env": { "STRIPE_SECRET_KEY": "cmux-secret://STRIPE_SECRET_KEY" }, "routes": {} });
    assert_eq!(without_values(fine.clone(), &values()), fine);
    let leaked = json!({ "env": { "STRIPE_SECRET_KEY": VALUE }, "routes": {} });
    assert!(!without_values(leaked, &values()).to_string().contains(VALUE));
}

#[tokio::test]
async fn refuses_before_any_request_when_the_body_or_machine_is_wrong() {
    let cases = [
        (json!({ "machine": "../x", "body_length": body().len() }), body()),
        (json!({ "machine": "m_1", "body_length": 3 }), body()),
        (json!({ "machine": "m_1" }), body()),
        (json!({ "machine": "m_1", "body_length": 0 }), Vec::new()),
    ];
    for (args, tail) in cases {
        let request = request(args);
        let answer = run(&request, &request.args, Zeroizing::new(tail)).await;
        match answer {
            Err(Failure::Transport(message)) => assert!(!message.contains(VALUE)),
            other => panic!("{other:?}"),
        }
    }
}
