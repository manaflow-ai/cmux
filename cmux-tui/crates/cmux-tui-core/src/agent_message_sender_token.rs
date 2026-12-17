//! The host sender token a local sender presented with a named agent message
//! (`agent.message.send`'s `sender_token`), kept in memory until the pump hands the message to
//! acpmux, which checks it and labels the named sender verified by it (acpmux `sender_token.rs`).
//!
//! `cmux agents chat send` from a Chief turn's shell named its sender, but the message reached the
//! chat through this daemon, which presented nothing: the chat drew it as "Unverified sender"
//! (2026-12-16). acpmux's own CLI presents the token by itself; this is the same proof on the
//! route through the cmux daemon. The token is never stored with the message, in its
//! idempotency fingerprint, a log line or a reply: only here, and only until its hand-over.

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;

/// Messages whose tokens wait at most; the oldest goes first. A message past it still goes,
/// with no token, as it would have before.
const MAX_KEPT: usize = 4096;
/// Longest token kept, in bytes (the catalog's limit).
const MAX_TOKEN_BYTES: usize = 256;

#[derive(Default)]
struct Kept {
    tokens: HashMap<String, String>,
    order: VecDeque<String>,
}

static KEPT: Mutex<Option<Kept>> = Mutex::new(None);

fn with<R>(f: impl FnOnce(&mut Kept) -> R) -> R {
    let mut kept = KEPT.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    f(kept.get_or_insert_with(Kept::default))
}

/// Keeps `token` for message `id` until its hand-over ([`presented`], [`forget`]).
pub(crate) fn keep(id: &str, token: &str) {
    let token = token.trim();
    if id.is_empty() || token.is_empty() || token.len() > MAX_TOKEN_BYTES {
        return;
    }
    with(|kept| {
        if kept.tokens.insert(id.to_owned(), token.to_owned()).is_none() {
            kept.order.push_back(id.to_owned());
        }
        while kept.order.len() > MAX_KEPT {
            if let Some(oldest) = kept.order.pop_front() {
                kept.tokens.remove(&oldest);
            }
        }
    });
}

/// The token kept for message `id`.
pub(crate) fn presented(id: &str) -> Option<String> {
    with(|kept| kept.tokens.get(id).cloned())
}

/// Drops the token of message `id`: it was handed over, or will never be.
pub(crate) fn forget(id: &str) {
    // Its place in `order` stays until the cap reaches it: a constant-time forget.
    with(|kept| kept.tokens.remove(id));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_token_waits_for_its_hand_over_and_the_oldest_goes_past_the_cap() {
        keep("m-cap-0", "t0");
        assert_eq!(presented("m-cap-0").as_deref(), Some("t0"));
        forget("m-cap-0");
        assert_eq!(presented("m-cap-0"), None);
        keep("m-cap-empty", " ");
        assert_eq!(presented("m-cap-empty"), None);
        keep("m-cap-long", &"x".repeat(MAX_TOKEN_BYTES + 1));
        assert_eq!(presented("m-cap-long"), None);
        keep("m-cap-first", "t");
        for i in 0..MAX_KEPT {
            keep(&format!("m-cap-fill-{i}"), "t");
        }
        assert_eq!(presented("m-cap-first"), None, "the oldest went first");
        assert!(presented(&format!("m-cap-fill-{}", MAX_KEPT - 1)).is_some());
        for i in 0..MAX_KEPT {
            forget(&format!("m-cap-fill-{i}"));
        }
    }
}
