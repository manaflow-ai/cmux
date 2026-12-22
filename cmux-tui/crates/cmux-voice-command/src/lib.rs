//! Spoken commands: what a finished transcript asks the app to do.
//!
//! The app describes what it can do right now as a [`Catalog`]: its actions, each with the phrases
//! that ask for it, and the things those phrases can name (workspaces, tabs, settings). [`resolve`]
//! answers with the one action to run, a short list to choose from, or that nothing matched. It
//! never guesses between two equal answers and never runs anything: the app runs the action.
//!
//! Voice only moves around: an action exists only when the app lists it, and a request to close,
//! delete, send, stop, approve or change something is [`Outcome::Refused`] before any matching.
//!
//! Pure on purpose: no clock, network, model or audio, so every client can share the rules and the
//! tests need no phone.

#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo
    )
)]

mod catalog;
mod entity;
mod lexicon;
mod pattern;
mod refusal;
mod resolve;

pub use catalog::{Action, Argument, Candidate, Catalog, Entity, Match, Outcome};
pub use resolve::resolve;

/// [`resolve`] over JSON, for the app bindings: a [`Catalog`] in, an [`Outcome`] out. A catalog that
/// does not parse is an `invalid` outcome, never a panic across the binding.
#[must_use]
pub fn resolve_json(transcript: &str, catalog: &str) -> String {
    let outcome = match serde_json::from_str::<Catalog>(catalog) {
        Ok(catalog) => resolve(transcript, &catalog),
        Err(error) => Outcome::Invalid { reason: error.to_string() },
    };
    serde_json::to_string(&outcome)
        .unwrap_or_else(|_| r#"{"kind":"invalid","reason":"encode"}"#.to_owned())
}
