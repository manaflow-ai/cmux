//! Why a `chat.mark_read` or `chat.pin` did not happen. The connection layer's acpmux calls
//! (`server/chat_marks.rs`) return it and the resource router (`resource_router/chats.rs`) answers
//! with it, so it lives outside the connection layer (RFD 0174 slice 5 step 4).

/// Why a chat mark did not happen.
#[derive(Debug)]
pub(crate) enum ChatMarkError {
    /// No acpmux socket, or acpmux did not answer.
    Unavailable(String),
    /// acpmux (or the chat's peer) answered with an error.
    Refused(String),
}
