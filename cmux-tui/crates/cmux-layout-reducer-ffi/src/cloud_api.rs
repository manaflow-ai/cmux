//! `cmux cloud api` requests as daemon operations over the JSON channel (`cloud_api_*`), so the
//! app sends its Cloud calls on the control connection it already holds instead of starting a
//! `cmux` child (and a temp file) per call. The translation is `cmux_cloud_api::daemon_wire`,
//! the same one the CLI uses; the app only moves the bytes.
//!
//! - `cloud_api_envelope`: the request bytes (`cmux cloud api`'s stdin, raw) to
//!   `{"operation","params","idempotencyKey"}` (the key only for a mutation), or `{"line"}`: the
//!   answer line that refuses a request that is not one.
//! - `cloud_api_answer`: `{"request": <the request object>, "result": v}` or `{…, "error": v}`
//!   (the daemon reply's `result` or `error`) to `{"line"}`: the answer line `cmux cloud api`
//!   prints for it, credentials scrubbed.

use cmux_cloud_api::daemon_wire;
use serde_json::{Value, json};

use crate::ERR_INVALID;

/// Whether `operation` is one of this module's.
pub(crate) fn handles(operation: &[u8]) -> bool {
    operation.starts_with(b"cloud_api_")
}

pub(crate) fn respond(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    let answer = match operation {
        b"cloud_api_envelope" => match daemon_wire::envelope(request) {
            Ok(sent) => json!({
                "operation": sent.operation,
                "params": sent.params,
                "idempotencyKey": sent.idempotency_key,
            }),
            Err(line) => json!({"line": line}),
        },
        b"cloud_api_answer" => {
            let mut body: serde_json::Map<String, Value> =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            let call = body.remove("request").ok_or(ERR_INVALID)?;
            let reply = match (body.remove("result"), body.remove("error")) {
                (_, Some(error)) => Err(error),
                (Some(result), None) => Ok(result),
                (None, None) => Ok(Value::Null),
            };
            let input = serde_json::to_vec(&call).map_err(|_| ERR_INVALID)?;
            json!({"line": daemon_wire::answer(&input, reply)})
        }
        _ => return Err(ERR_INVALID),
    };
    serde_json::to_vec(&answer).map_err(|_| ERR_INVALID)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(operation: &str, request: &Value) -> Value {
        let bytes = respond(operation.as_bytes(), request.to_string().as_bytes()).expect("answer");
        serde_json::from_slice(&bytes).expect("json")
    }

    fn request(call: &str) -> Value {
        json!({"call": call, "api": "https://cmux.com", "auth": "owner", "credential": "tok",
            "args": {"id": "m1"}})
    }

    #[test]
    fn a_mutation_goes_as_its_operation_with_a_key() {
        let sent = call("cloud_api_envelope", &request("machine.io"));
        assert_eq!(sent["operation"], "cloud.machine.io");
        assert_eq!(sent["params"]["access_token"], "tok");
        assert!(sent["idempotencyKey"].as_str().is_some_and(|k| k.starts_with("mutation-")));
        let read = call("cloud_api_envelope", &request("vm.domains"));
        assert_eq!(read["idempotencyKey"], Value::Null);
    }

    #[test]
    fn a_request_that_is_not_one_answers_its_refusal_line() {
        let sent = call("cloud_api_envelope", &json!({"call": "nope"}));
        assert!(sent["line"].as_str().is_some_and(|line| line.contains("\"ok\":false")));
    }

    #[test]
    fn the_reply_becomes_the_clis_answer_line() {
        let ok = call(
            "cloud_api_answer",
            &json!({"request": request("machine.io"), "result": {"value": {"exit": 0}}}),
        );
        let line: Value = serde_json::from_str(ok["line"].as_str().expect("line")).expect("json");
        assert_eq!(line, json!({"ok": true, "body": {"exit": 0}}));
        let refused = call(
            "cloud_api_answer",
            &json!({"request": request("vm.domains"), "error": {"message": "bad tok"}}),
        );
        let line = refused["line"].as_str().expect("line");
        assert!(line.contains("\"ok\":false") && !line.contains("tok\""), "{line}");
    }
}
