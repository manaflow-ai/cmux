//! What a person does next after the host refused this device (split from `crypto.rs`).

/// What a person does next after the host refused this device, from the host's words.
pub(super) fn unauthorized_next_step(message: &str) -> Option<&'static str> {
    if message.contains("revoked") {
        Some(
            "the host's owner removed this device; ask for a new invitation (on the host: `cmux remote enroll create`), then join with `cmux remote connect --invite-file PATH`",
        )
    } else if message.contains("expired") || message.contains("already claimed") {
        Some(
            "ask for a new invitation (on the host: `cmux remote enroll create`), then join with `cmux remote connect --invite-file PATH`",
        )
    } else {
        None
    }
}
