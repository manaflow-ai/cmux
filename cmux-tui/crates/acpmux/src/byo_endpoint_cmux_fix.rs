//! The fix a failed cmux models turn names (split from `byo_endpoint.rs`, which is past its
//! line budget).

use super::{Problem, has_code};

/// The fix for a failed cmux models turn: what the router's refusal means to the person.
/// `detail` is the turn's (masked) error text, which names the router's own reason.
pub fn cmux_models_fix(problem: Problem, detail: &str) -> String {
    let t = detail.to_ascii_lowercase();
    if t.contains("cannot use the model router") {
        return "cmux models are not open to this team yet: ask cmux to turn them on for it"
            .to_owned();
    }
    if has_code(&t, "429") || t.contains("rate limit") || t.contains("rate_limited") {
        // Claude Code retries a 429 with its own backoff before the turn ends, so this is after them.
        return "cmux models are busy or this team reached its limit: the router still refused after Claude Code's own retries"
            .to_owned();
    }
    if has_code(&t, "503") || has_code(&t, "502") || t.contains("unavailable") {
        return "cmux models are not answering right now: they still failed after Claude Code's own retries"
            .to_owned();
    }
    match problem {
        Problem::Key => "sign in to cmux in the cmux app (Sign In to cmux)".to_owned(),
        Problem::Model => {
            "this model is no longer served: fetch the cmux models again and pick one".to_owned()
        }
        Problem::BaseUrl => {
            "cmux was not reached, even after Claude Code's own retries: check your connection"
                .to_owned()
        }
        Problem::UpdateOpenCode => "Update OpenCode to use this connection.".to_owned(),
        Problem::Credit | Problem::Other => "check your cmux sign-in and the model".to_owned(),
    }
}
