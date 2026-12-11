//! A share verb's refusal: its code and the words for it (`agent_session_shares.rs`).

use serde_json::Value;

use super::super::super::{MessageWriter, Response, send_response};

/// Answers `id` with the refusal `code` and its words.
pub(super) fn fail(writer: &MessageWriter, id: Option<Value>, code: &str) -> bool {
    let message = match code {
        "share.unknown" => "no such share or guest",
        "share.secret" => "the link's secret does not match",
        "share.revoked" => "the owner ended this share",
        "share.expired" => "the share expired",
        "share.provisioning" | "share.closed" => "the share is not open",
        "share.used" => "the link was already used",
        "share.not_invited" => "this account is not invited to the share",
        "share.invited" => "the account is already invited with another role; uninvite it first",
        "share.kicked" => "the owner removed this guest",
        "share.left" => "this guest left the share",
        "share.name" => "a name is 1 to 64 characters on one line",
        "share.limit" => "too many shares on this machine",
        "share.not_a_chat" => "not an agent chat with a session",
        "share.chat_moved" => "the surface shows another chat now; name the chat again",
        "share.not_trusted" => "only the owner's own local connection manages shares",
        "share.moving" => {
            "the chat is moving; sharing changes wait for the move to finish or be cancelled"
        }
        "share.unsaved" => "the share could not be saved",
        "share.needs_sign_in" => "sharing a link needs the owner's cmux sign-in (owner_token)",
        "share.room_unreachable" => "the share room did not answer; the share was not opened",
        "share.room_refused" => "the share room refused this share (or sharing is off there)",
        "share.not_a_link" => "not a chat share link of a known share room",
        _ => "bad request",
    };
    send_response(
        writer,
        Response {
            id,
            ok: false,
            data: None,
            error: Some(message.to_owned()),
            error_code: Some(code.to_owned()),
            error_delivery: None,
        },
    )
}
