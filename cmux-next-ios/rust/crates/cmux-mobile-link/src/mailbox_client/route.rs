//! Which path one send takes (PROTOCOL.md "Store and forward", Phone): the link when it is up and
//! the Mac is present; the mailbox when the link is down or the Mac offline and the mailbox can
//! carry the item; else it fails as before. The same id rides either path, so a send that went
//! the link and then the mailbox (or the reverse, after a link drop) runs once on the Mac.
//!
//! A chat a Cloud machine holds (its Auto record's holder is `vm:`) takes the chat's Cloud inbox
//! instead, whatever the Mac's state (cmux#52931 `POST /v1/auto-sessions/:id/inbox`): the store
//! holds it while the machine resumes, and the machine runs it once with the id as its promptId.

/// Whether the Mac's signaling presence says it is reachable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Presence {
    Online,
    Offline,
    /// Not known yet: the link, if up, decides.
    Unknown,
}

/// Why a send went nowhere.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FailReason {
    /// The link is out and the mailbox can't carry this item (an older Mac, or no trusted box key).
    NoRoute,
    /// The chat's Cloud inbox would mint another id for this one ([`inbox_id_ok`]), so a resend
    /// could run twice.
    BadInboxId,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Route {
    Link,
    Mailbox,
    /// Post `{id, text}` to the chat's Cloud inbox ([`inbox_post`]).
    CloudInbox,
    Fail(FailReason),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RouteInput {
    pub link_up: bool,
    pub presence: Presence,
    /// [`super::mailbox_available`] for this item.
    pub mailbox_available: bool,
    /// The chat is held by a Cloud machine: its Auto record's holder is `vm:<machine>`.
    pub cloud_holder: bool,
}

pub fn route(input: RouteInput) -> Route {
    if input.cloud_holder {
        Route::CloudInbox
    } else if input.link_up && input.presence != Presence::Offline {
        Route::Link
    } else if input.mailbox_available {
        Route::Mailbox
    } else {
        Route::Fail(FailReason::NoRoute)
    }
}

/// A decision with the id both paths share.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decision {
    pub id: String,
    pub route: Route,
}

/// Decides one send; the id is the item's (the composer's client message id).
pub fn decide(id: &str, input: RouteInput) -> Decision {
    let id = id.to_lowercase();
    let route = match route(input) {
        Route::CloudInbox if !inbox_id_ok(&id) => Route::Fail(FailReason::BadInboxId),
        r => r,
    };
    Decision { id, route }
}

/// The longest id the Cloud inbox and acpmux keep as is (cmux#52931 `MESSAGE_ID`, acpmux
/// `switch::message_id`).
pub const INBOX_ID_MAX: usize = 128;

/// Whether the Cloud inbox keeps `id` as the message's id and acpmux as its promptId: 1 to 128 of
/// `[A-Za-z0-9_.:-]`. Any other id gets a new one minted, and exactly once then breaks without
/// any error.
pub fn inbox_id_ok(id: &str) -> bool {
    (1..=INBOX_ID_MAX).contains(&id.len())
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
}

/// The request for a [`Route::CloudInbox`] send: the path under the Cloud API and its JSON body.
/// The same id posted again answers the same message, so the caller retries it freely.
pub fn inbox_post(chat_id: &str, id: &str, text: &str) -> Option<(String, String)> {
    if !inbox_id_ok(id)
        || text.is_empty()
        || chat_id.is_empty()
        || !chat_id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
    {
        return None;
    }
    let body = serde_json::json!({"id": id, "text": text}).to_string();
    Some((format!("/v1/auto-sessions/{chat_id}/inbox"), body))
}

/// The link attempt of `id` failed (the link dropped after the send): decide again as if it were
/// down, so the same id goes to the mailbox when it can.
pub fn link_failed(id: &str, mut input: RouteInput) -> Decision {
    input.link_up = false;
    decide(id, input)
}

#[cfg(test)]
#[path = "route_tests.rs"]
mod tests;
