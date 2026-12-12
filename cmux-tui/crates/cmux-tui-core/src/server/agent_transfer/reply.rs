//! An `agent-transfer-*` verb's one reply: its answer, or why it failed (`error_code`, with
//! `error_details` for a chat already in a move and `data.reason` for a phone's lane acpmux does
//! not serve as the Mac app).

use serde_json::{Value, json};

use super::{Failure, Refusal};
use crate::server::agent_session_attach::agent_session_link::NotMac;
use crate::server::responses::send_response_with_details;
use crate::server::{MessageWriter, Response};

pub(super) fn reply(
    writer: &MessageWriter,
    id: Option<Value>,
    result: Result<Value, Failure>,
) -> bool {
    let mut details = None;
    let (data, error, code) = match result {
        Ok(data) => (Some(data), None, None),
        Err(Failure::Refusal(refusal)) => {
            (None, Some(refusal.message().to_string()), Some(refusal.code()))
        }
        Err(Failure::Lane(not_mac)) => lane(not_mac),
        Err(Failure::Acpmux(message)) => (
            None,
            Some(format!("{}: {message}", Refusal::Refused.message())),
            Some(Refusal::Refused.code()),
        ),
        Err(Failure::StartFailed(error)) => (
            None,
            Some(format!("{}: acpmux did not start: {error}", Refusal::Unavailable.message())),
            Some(Refusal::Unavailable.code()),
        ),
        Err(Failure::Moving(message, transfer_id, token)) => {
            let mut moving = serde_json::Map::new();
            moving.insert("transfer_id".into(), json!(transfer_id));
            if let Some(token) = token {
                moving.insert("begin_token".into(), json!(token));
            }
            details = Some(Value::Object(moving));
            (
                None,
                Some(format!("{}: {message}", Refusal::Refused.message())),
                Some(Refusal::Refused.code()),
            )
        }
    };
    send_response_with_details(
        writer,
        Response {
            id,
            // A lane's refusal carries `data` (its reason) too: ok is no error.
            ok: error.is_none(),
            data,
            error,
            error_code: code.map(str::to_owned),
            error_delivery: None,
        },
        None,
        None,
        details,
    )
}

/// A phone's lane acpmux does not serve as the Mac app: refused (`not_trusted`) while it is held to
/// the Web's rules or removed, else unavailable with its reason (`acpmux.outdated`, or
/// `device.pending` with `retryable`).
fn lane(not_mac: NotMac) -> (Option<Value>, Option<String>, Option<&'static str>) {
    let refusal = if not_mac.refused() { Refusal::NotTrusted } else { Refusal::Unavailable };
    let message = if not_mac.refused() { refusal.message() } else { not_mac.message() };
    (not_mac.data(), Some(message.to_string()), Some(refusal.code()))
}
